import SwiftUI
import UIKit

/// 目标壁纸居中定位指令（作者页定位使用）。
struct ItemScrollCommand: Equatable {
    let itemId: String
    let animated: Bool
    let token: Int
}

/// 工业级原生 UIKit `UICollectionView` 瀑布流：
/// - 自定义 `WaterfallLayout`：全局连续排布（0 大空），按每张卡片真实 `frame.intersects(rect)` 决定显隐（0 顶部空白、0 右列空白）；
/// - 原生 `UICollectionView` 本尊就是 `UIScrollView`：首帧 `contentSize` 100% 精确，冷启动一帧直达上次位置（0 全白、0 漂移）；
/// - 纯纵向滚动，物理杜绝定位左偏；
/// - 原生 `UIRefreshControl` 下拉刷新 + `scrollViewDidScroll` 距底部 700pt 自动翻页 + Footer 失败重试；
/// - Cell 复用池严格取消旧图加载，零串图、低内存、120Hz 丝滑滚动。
struct WaterfallCollectionView: UIViewRepresentable {
    let items: [Wallpaper]
    let columns: Int
    let showMeta: Bool
    let downloadedIds: Set<String>
    var highlightedId: String? = nil
    var isActive: Bool = true
    var dark: Bool = false

    var scrollMemoryKey: String? = nil
    var persistScroll: Bool = true
    var resetScrollToken: Int = 0
    var scrollToTopToken: Int = 0
    var scrollToItem: ItemScrollCommand? = nil

    var loadingMore: Bool = false
    var endReached: Bool = false
    var loadMoreError: String? = nil
    var endText: String = "到底啦"
    var bottomInset: CGFloat = 14

    var onRefresh: (() async -> Void)? = nil
    var onReachEnd: (() -> Void)? = nil
    let onOpen: (Wallpaper) -> Void
    let onLongPress: (Wallpaper) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WaterfallHostView {
        let host = WaterfallHostView()
        context.coordinator.setup(in: host)
        context.coordinator.apply(self)
        return host
    }

    func updateUIView(_ uiView: WaterfallHostView, context: Context) {
        context.coordinator.apply(self)
    }
}

// MARK: - 宿主视图（在 layoutSubviews 拿到真实尺寸后触发首帧位置恢复）

@MainActor
final class WaterfallHostView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

// MARK: - Coordinator

extension WaterfallCollectionView {
    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        private var parent: WaterfallCollectionView
        private weak var hostView: WaterfallHostView?
        private let layout = WaterfallLayout()
        private lazy var collectionView: UICollectionView = {
            let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
            cv.backgroundColor = .clear
            cv.alwaysBounceVertical = true
            cv.alwaysBounceHorizontal = false
            cv.showsVerticalScrollIndicator = false
            cv.showsHorizontalScrollIndicator = false
            cv.dataSource = self
            cv.delegate = self
            cv.register(WallpaperCollectionCell.self, forCellWithReuseIdentifier: WallpaperCollectionCell.reuseId)
            cv.register(
                WaterfallFooterView.self,
                forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
                withReuseIdentifier: WaterfallFooterView.reuseId
            )
            return cv
        }()

        private var refreshControl: UIRefreshControl?
        private var items: [Wallpaper] = []
        private var itemIds: [String] = []
        private var lastColumns = 0
        private var lastShowMeta = true
        private var lastDark = false
        private var lastDownloadedIds: Set<String> = []
        private var lastHighlightedId: String?

        private var lastMemoryKey: String?
        private var lastResetToken = 0
        private var lastScrollToTopToken = 0
        private var lastItemCommandToken: Int?
        private var pendingItemCommand: ItemScrollCommand?

        private var hasRestored = false
        private var isProgrammaticScroll = false
        private var lastNearBottomTrigger = Date.distantPast
        private var isRefreshing = false

        init(_ parent: WaterfallCollectionView) {
            self.parent = parent
            self.lastMemoryKey = parent.scrollMemoryKey
            self.lastResetToken = parent.resetScrollToken
            self.lastScrollToTopToken = parent.scrollToTopToken
            self.lastItemCommandToken = parent.scrollToItem?.token
            super.init()
        }

        func setup(in host: WaterfallHostView) {
            hostView = host
            host.backgroundColor = .clear
            collectionView.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(collectionView)
            NSLayoutConstraint.activate([
                collectionView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                collectionView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                collectionView.topAnchor.constraint(equalTo: host.topAnchor),
                collectionView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            ])

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.35
            collectionView.addGestureRecognizer(longPress)

            host.onLayout = { [weak self] in
                self?.handleHostLayout()
            }
        }

        func apply(_ newParent: WaterfallCollectionView) {
            let oldParent = parent
            parent = newParent

            // 1. 下拉刷新控件按需挂接
            if newParent.onRefresh != nil && refreshControl == nil {
                let rc = UIRefreshControl()
                rc.addTarget(self, action: #selector(handleRefresh), for: .valueChanged)
                collectionView.refreshControl = rc
                refreshControl = rc
            } else if newParent.onRefresh == nil && refreshControl != nil {
                collectionView.refreshControl = nil
                refreshControl = nil
            }
            refreshControl?.tintColor = newParent.dark
                ? UIColor(hex: 0x9B9BA5)
                : UIColor(hex: 0x6B6B77)

            // 2. Key / Reset / ScrollToTop / ScrollToItem 状态检测
            if newParent.scrollMemoryKey != lastMemoryKey {
                lastMemoryKey = newParent.scrollMemoryKey
                hasRestored = false
            }

            let resetChanged = newParent.resetScrollToken != lastResetToken
            if resetChanged {
                lastResetToken = newParent.resetScrollToken
                hasRestored = true
                pendingItemCommand = nil
                scrollToTop(animated: false)
            }

            if newParent.scrollToTopToken != lastScrollToTopToken {
                lastScrollToTopToken = newParent.scrollToTopToken
                pendingItemCommand = nil
                scrollToTop(animated: true)
            }

            if let cmd = newParent.scrollToItem, cmd.token != lastItemCommandToken {
                lastItemCommandToken = cmd.token
                pendingItemCommand = cmd
                hasRestored = true
            }

            // 3. 布局参数同步
            let needsFooter = newParent.loadingMore || newParent.endReached || (newParent.loadMoreError != nil)
            let newFooterHeight: CGFloat = needsFooter ? 52 : 14
            let layoutChanged = layout.columns != max(1, newParent.columns)
                || abs(layout.footerHeight - newFooterHeight) > 0.5
                || abs(layout.bottomPadding - newParent.bottomInset) > 0.5

            layout.columns = max(1, newParent.columns)
            layout.footerHeight = newFooterHeight
            layout.bottomPadding = newParent.bottomInset

            // 4. 列表数据增量更新（末尾追加用 insertItems，零闪烁零跳动）
            let newIds = newParent.items.map { $0.id }
            let isSameList = (newIds == itemIds)
            let isPureAppend = !itemIds.isEmpty
                && newIds.count > itemIds.count
                && Array(newIds.prefix(itemIds.count)) == itemIds

            let oldCount = items.count
            items = newParent.items
            itemIds = newIds
            layout.items = items

            let visualsChanged = lastColumns != newParent.columns
                || lastShowMeta != newParent.showMeta
                || lastDark != newParent.dark
                || lastDownloadedIds != newParent.downloadedIds
                || lastHighlightedId != newParent.highlightedId

            lastColumns = newParent.columns
            lastShowMeta = newParent.showMeta
            lastDark = newParent.dark
            lastDownloadedIds = newParent.downloadedIds
            lastHighlightedId = newParent.highlightedId

            if !isSameList {
                if isPureAppend
                    && !layoutChanged
                    && collectionView.window != nil
                    && collectionView.numberOfItems(inSection: 0) == oldCount
                {
                    let inserted = (oldCount..<items.count).map { IndexPath(item: $0, section: 0) }
                    UIView.performWithoutAnimation {
                        collectionView.performBatchUpdates({
                            collectionView.insertItems(at: inserted)
                        }, completion: nil)
                    }
                } else {
                    collectionView.reloadData()
                }
            } else if layoutChanged {
                layout.invalidateLayout()
            }

            // 仅状态改变时原地更新可见 Cell，绝不重建也不跳动
            if isSameList && visualsChanged {
                updateVisibleCells()
            }

            // 更新 Footer 文案与状态
            let footerChanged = oldParent.loadingMore != newParent.loadingMore
                || oldParent.endReached != newParent.endReached
                || oldParent.loadMoreError != newParent.loadMoreError
                || oldParent.dark != newParent.dark
                || oldParent.endText != newParent.endText
            if footerChanged || !isSameList {
                updateVisibleFooter()
            }

            // 5. 若尺寸已就绪，立刻执行首帧恢复或定位命令
            executePendingScrollIfReady()
        }

        private func handleHostLayout() {
            guard collectionView.bounds.width > 1, collectionView.bounds.height > 1 else { return }
            if layout.needsPrepareForWidth(collectionView.bounds.width) {
                layout.invalidateLayout()
            }
            executePendingScrollIfReady()
        }

        private func executePendingScrollIfReady() {
            guard collectionView.bounds.width > 1, collectionView.bounds.height > 1 else { return }
            guard !items.isEmpty else { return }

            // 优先执行命令式壁纸居中定位（如作者页定位）
            if let cmd = pendingItemCommand {
                collectionView.layoutIfNeeded()
                if let frame = layout.frame(for: cmd.itemId) {
                    pendingItemCommand = nil
                    let viewportH = collectionView.bounds.height
                    let minY = -collectionView.adjustedContentInset.top
                    let maxY = max(minY, collectionView.contentSize.height - viewportH + collectionView.adjustedContentInset.bottom)
                    let desired = min(max(minY, frame.midY - viewportH * 0.5), maxY)
                    isProgrammaticScroll = true
                    collectionView.setContentOffset(CGPoint(x: 0, y: desired), animated: cmd.animated)
                    isProgrammaticScroll = false
                    if !cmd.animated {
                        collectionView.layoutIfNeeded()
                    }
                }
                return
            }

            // 首帧恢复上次保存的滚动位置
            guard !hasRestored, parent.isActive else { return }
            guard let key = parent.scrollMemoryKey else {
                hasRestored = true
                return
            }
            collectionView.layoutIfNeeded()

            let store = ScrollMemoryStore.shared
            var targetY = store.offset(for: key)
            if let anchor = store.anchor(for: key),
               let frame = layout.frame(for: anchor.id) {
                targetY = max(0, frame.minY + CGFloat(anchor.deltaY))
            }

            hasRestored = true
            guard targetY > 1 else { return }

            let viewportH = collectionView.bounds.height
            let maxY = max(0, collectionView.contentSize.height - viewportH + collectionView.adjustedContentInset.bottom)
            let clampedY = min(targetY, maxY)

            isProgrammaticScroll = true
            collectionView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
            collectionView.layoutIfNeeded()
            isProgrammaticScroll = false

            checkNearBottom()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                persistCurrentPositionNow(scrollView)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            persistCurrentPositionNow(scrollView)
        }

        private func persistCurrentPositionNow(_ scrollView: UIScrollView) {
            guard parent.isActive, parent.persistScroll, !items.isEmpty, hasRestored,
                  let key = parent.scrollMemoryKey else { return }
            let y = max(0, scrollView.contentOffset.y)
            if let anchor = layout.anchor(at: y) {
                ScrollMemoryStore.shared.record(
                    y,
                    anchorId: anchor.id,
                    anchorDeltaY: anchor.deltaY,
                    for: key,
                    persist: true
                )
            } else {
                ScrollMemoryStore.shared.record(y, for: key, persist: true)
            }
            ScrollMemoryStore.shared.flush()
        }

        private func scrollToTop(animated: Bool) {
            let topY = -collectionView.adjustedContentInset.top
            isProgrammaticScroll = true
            collectionView.setContentOffset(CGPoint(x: 0, y: topY), animated: animated)
            isProgrammaticScroll = false
            if let key = parent.scrollMemoryKey {
                ScrollMemoryStore.shared.reset(for: key, persist: parent.persistScroll)
            }
        }

        private func updateVisibleCells() {
            for cell in collectionView.visibleCells {
                guard let photoCell = cell as? WallpaperCollectionCell,
                      let indexPath = collectionView.indexPath(for: cell),
                      indexPath.item < items.count
                else { continue }
                let item = items[indexPath.item]
                photoCell.configure(
                    item: item,
                    showMeta: parent.showMeta,
                    downloaded: parent.downloadedIds.contains(item.id),
                    highlighted: parent.highlightedId == item.id,
                    dark: parent.dark
                )
            }
        }

        private func updateVisibleFooter() {
            for view in collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
                if let footer = view as? WaterfallFooterView {
                    configureFooter(footer)
                }
            }
        }

        private func configureFooter(_ footer: WaterfallFooterView) {
            footer.configure(
                loadingMore: parent.loadingMore,
                endReached: parent.endReached,
                errorMessage: parent.loadMoreError,
                endText: parent.endText,
                dark: parent.dark,
                onRetry: { [weak self] in
                    self?.parent.onReachEnd?()
                }
            )
        }

        // MARK: - 交互事件

        @objc private func handleRefresh() {
            guard !isRefreshing, let onRefresh = parent.onRefresh else {
                refreshControl?.endRefreshing()
                return
            }
            isRefreshing = true
            Task { @MainActor [weak self] in
                await onRefresh()
                guard let self else { return }
                self.isRefreshing = false
                self.refreshControl?.endRefreshing()
            }
        }

        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            let point = gesture.location(in: collectionView)
            guard let indexPath = collectionView.indexPathForItem(at: point),
                  indexPath.item < items.count
            else { return }
            let item = items[indexPath.item]
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            parent.onLongPress(item)
        }

        // MARK: - UICollectionViewDataSource

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            items.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: WallpaperCollectionCell.reuseId,
                for: indexPath
            ) as! WallpaperCollectionCell
            let item = items[indexPath.item]
            cell.configure(
                item: item,
                showMeta: parent.showMeta,
                downloaded: parent.downloadedIds.contains(item.id),
                highlighted: parent.highlightedId == item.id,
                dark: parent.dark
            )
            return cell
        }

        func collectionView(
            _ collectionView: UICollectionView,
            viewForSupplementaryElementOfKind kind: String,
            at indexPath: IndexPath
        ) -> UICollectionReusableView {
            let footer = collectionView.dequeueReusableSupplementaryView(
                ofKind: kind,
                withReuseIdentifier: WaterfallFooterView.reuseId,
                for: indexPath
            ) as! WaterfallFooterView
            configureFooter(footer)
            return footer
        }

        // MARK: - UICollectionViewDelegate & UIScrollViewDelegate

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            guard indexPath.item < items.count else { return }
            let item = items[indexPath.item]
            WallpaperCache.shared.put(item)
            parent.onOpen(item)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if isProgrammaticScroll { return }
            guard parent.isActive, !items.isEmpty, hasRestored else { return }

            let y = max(0, scrollView.contentOffset.y)
            if let key = parent.scrollMemoryKey {
                if let anchor = layout.anchor(at: y) {
                    ScrollMemoryStore.shared.record(
                        y,
                        anchorId: anchor.id,
                        anchorDeltaY: anchor.deltaY,
                        for: key,
                        persist: parent.persistScroll
                    )
                } else {
                    ScrollMemoryStore.shared.record(y, for: key, persist: parent.persistScroll)
                }
            }

            checkNearBottom()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                persistCurrentPositionNow(scrollView)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            persistCurrentPositionNow(scrollView)
        }

        private func persistCurrentPositionNow(_ scrollView: UIScrollView) {
            guard parent.isActive, parent.persistScroll, !items.isEmpty, hasRestored,
                  let key = parent.scrollMemoryKey else { return }
            let y = max(0, scrollView.contentOffset.y)
            if let anchor = layout.anchor(at: y) {
                ScrollMemoryStore.shared.record(
                    y,
                    anchorId: anchor.id,
                    anchorDeltaY: anchor.deltaY,
                    for: key,
                    persist: true
                )
            } else {
                ScrollMemoryStore.shared.record(y, for: key, persist: true)
            }
            ScrollMemoryStore.shared.flush()
        }

        private func checkNearBottom() {
            guard parent.isActive, !items.isEmpty, !parent.loadingMore, !parent.endReached else { return }
            guard let onReachEnd = parent.onReachEnd else { return }
            let viewportH = collectionView.bounds.height
            guard viewportH > 0, collectionView.contentSize.height > viewportH * 0.35 else { return }

            let remaining = collectionView.contentSize.height - (collectionView.contentOffset.y + viewportH)
            guard remaining < 700 else { return }

            let now = Date()
            guard now.timeIntervalSince(lastNearBottomTrigger) >= 0.45 else { return }
            lastNearBottomTrigger = now
            onReachEnd()
        }
    }
}

// MARK: - 自定义全局无缝瀑布流布局（UICollectionViewLayout）

private final class WaterfallLayout: UICollectionViewLayout {
    var items: [Wallpaper] = []
    var columns: Int = 2
    var footerHeight: CGFloat = 14
    var bottomPadding: CGFloat = 14

    private var itemAttributes: [UICollectionViewLayoutAttributes] = []
    private var footerAttributes: UICollectionViewLayoutAttributes?
    private var framesById: [String: CGRect] = [:]
    private var contentHeight: CGFloat = 0
    private var preparedWidth: CGFloat = 0

    func needsPrepareForWidth(_ width: CGFloat) -> Bool {
        abs(width - preparedWidth) > 0.5
    }

    override var collectionViewContentSize: CGSize {
        let width = collectionView?.bounds.width ?? preparedWidth
        return CGSize(width: max(0, width), height: max(0, contentHeight))
    }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        let totalWidth = cv.bounds.width
        guard totalWidth > 1 else { return }
        preparedWidth = totalWidth

        itemAttributes.removeAll(keepingCapacity: true)
        framesById.removeAll(keepingCapacity: true)
        footerAttributes = nil

        let count = max(1, columns)
        let inset = M.gridInset
        let spacing = M.gridSpacing
        let innerWidth = max(1, totalWidth - inset * 2)
        let colWidth = max(1, (innerWidth - spacing * CGFloat(count - 1)) / CGFloat(count))

        var colHeights = Array(repeating: CGFloat(0), count: count)

        for (index, item) in items.enumerated() {
            var targetCol = 0
            if count > 1 {
                for c in 1..<count where colHeights[c] < colHeights[targetCol] {
                    targetCol = c
                }
            }

            let x = inset + CGFloat(targetCol) * (colWidth + spacing)
            let y = colHeights[targetCol]
            let h = max(48, colWidth / item.clampedAspect)
            let frame = CGRect(x: x, y: y, width: colWidth, height: h)

            let attr = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
            attr.frame = frame
            itemAttributes.append(attr)
            framesById[item.id] = frame

            colHeights[targetCol] = y + h + spacing
        }

        let rawMax = colHeights.max() ?? 0
        let gridBottom = rawMax > spacing ? rawMax - spacing : rawMax

        let footerAttr = UICollectionViewLayoutAttributes(
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
            with: IndexPath(item: 0, section: 0)
        )
        footerAttr.frame = CGRect(x: 0, y: gridBottom, width: totalWidth, height: footerHeight)
        footerAttributes = footerAttr

        contentHeight = gridBottom + footerHeight + bottomPadding
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var visible: [UICollectionViewLayoutAttributes] = []
        for attr in itemAttributes where attr.frame.intersects(rect) {
            visible.append(attr)
        }
        if let footer = footerAttributes, footer.frame.intersects(rect) {
            visible.append(footer)
        }
        return visible
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item >= 0, indexPath.item < itemAttributes.count else { return nil }
        return itemAttributes[indexPath.item]
    }

    override func layoutAttributesForSupplementaryView(
        ofKind elementKind: String,
        at indexPath: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        guard elementKind == UICollectionView.elementKindSectionFooter else { return nil }
        return footerAttributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        abs(newBounds.width - preparedWidth) > 0.5
    }

    func frame(for id: String) -> CGRect? {
        framesById[id]
    }

    func anchor(at y: CGFloat) -> (id: String, deltaY: CGFloat)? {
        guard !items.isEmpty, itemAttributes.count == items.count else { return nil }
        let clampedY = max(0, y)
        // 优先找跨过视口顶部线的卡片
        for (i, attr) in itemAttributes.enumerated() {
            if attr.frame.minY <= clampedY && attr.frame.maxY > clampedY {
                return (items[i].id, clampedY - attr.frame.minY)
            }
        }
        // 兜底找距 clampedY 最近的卡片
        var bestIdx = 0
        var bestDist = abs(itemAttributes[0].frame.minY - clampedY)
        for i in 1..<itemAttributes.count {
            let d = abs(itemAttributes[i].frame.minY - clampedY)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        return (items[bestIdx].id, clampedY - itemAttributes[bestIdx].frame.minY)
    }
}

// MARK: - 原生壁纸卡片 Cell

private final class WallpaperCollectionCell: UICollectionViewCell {
    static let reuseId = "WallpaperCollectionCell"

    private let cardView = UIView()
    private let imageView = UIImageView()
    private let sizeBadge = BadgePillView()
    private let viewsBadge = BadgePillView()
    private let favsBadge = BadgePillView()
    private let topRightStack = UIStackView()
    private let downloadedIcon = UIImageView()
    private let highlightBorder = UIView()
    private let currentPill = UILabel()

    private var representedId: String?
    private var representedUrl: String?
    private var loadTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        cardView.layer.cornerRadius = M.cardRadius
        cardView.layer.cornerCurve = .continuous
        cardView.clipsToBounds = true
        cardView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(cardView)

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(imageView)

        sizeBadge.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(sizeBadge)

        topRightStack.axis = .vertical
        topRightStack.alignment = .trailing
        topRightStack.spacing = 3
        topRightStack.translatesAutoresizingMaskIntoConstraints = false
        topRightStack.addArrangedSubview(viewsBadge)
        topRightStack.addArrangedSubview(favsBadge)
        cardView.addSubview(topRightStack)

        let dlConfig = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        downloadedIcon.image = UIImage(systemName: "arrow.down.circle.fill", withConfiguration: dlConfig)
        downloadedIcon.tintColor = UIColor(hex: 0x6FC24A)
        downloadedIcon.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(downloadedIcon)

        highlightBorder.backgroundColor = .clear
        highlightBorder.isUserInteractionEnabled = false
        highlightBorder.layer.cornerRadius = M.cardRadius
        highlightBorder.layer.cornerCurve = .continuous
        highlightBorder.layer.borderWidth = 3
        highlightBorder.isHidden = true
        highlightBorder.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(highlightBorder)

        currentPill.text = "当前"
        currentPill.font = .systemFont(ofSize: 11, weight: .semibold)
        currentPill.textColor = .white
        currentPill.textAlignment = .center
        currentPill.layer.cornerRadius = 10
        currentPill.clipsToBounds = true
        currentPill.isHidden = true
        currentPill.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(currentPill)

        NSLayoutConstraint.activate([
            cardView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            cardView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            cardView.topAnchor.constraint(equalTo: contentView.topAnchor),
            cardView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            imageView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: cardView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),

            sizeBadge.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 5),
            sizeBadge.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 5),

            topRightStack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -5),
            topRightStack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 5),

            downloadedIcon.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 6),
            downloadedIcon.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -6),

            highlightBorder.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            highlightBorder.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            highlightBorder.topAnchor.constraint(equalTo: contentView.topAnchor),
            highlightBorder.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            currentPill.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6),
            currentPill.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            currentPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 38),
            currentPill.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        representedId = nil
        representedUrl = nil
        imageView.image = nil
        highlightBorder.isHidden = true
        currentPill.isHidden = true
    }

    func configure(
        item: Wallpaper,
        showMeta: Bool,
        downloaded: Bool,
        highlighted: Bool,
        dark: Bool
    ) {
        cardView.backgroundColor = UIColor(hex: dark ? 0x17171C : 0xF3F3F6)

        // 角标
        if showMeta && !item.sizeKbLabel.isEmpty {
            sizeBadge.isHidden = false
            sizeBadge.set(text: item.sizeKbLabel, systemImage: nil)
        } else {
            sizeBadge.isHidden = true
        }

        topRightStack.isHidden = !showMeta
        if showMeta {
            viewsBadge.set(text: item.viewsLabel, systemImage: "eye")
            favsBadge.set(text: item.favoritesLabel, systemImage: "heart")
        }

        downloadedIcon.isHidden = !downloaded

        // 高亮框（作者页定位用）
        let accent = tintColor ?? UIColor.systemBlue
        highlightBorder.layer.borderColor = accent.cgColor
        highlightBorder.isHidden = !highlighted
        currentPill.backgroundColor = accent
        currentPill.isHidden = !highlighted

        // 图片加载（防重复加载与复用串图）
        let url = item.previewUrl
        if representedId == item.id && representedUrl == url && imageView.image != nil {
            return
        }
        representedId = item.id
        representedUrl = url
        loadTask?.cancel()
        loadTask = nil

        if let cached = ImageCache.shared.cached(url) {
            imageView.image = cached
            return
        }

        imageView.image = nil
        let targetId = item.id
        loadTask = Task { @MainActor [weak self] in
            let loaded = await ImageCache.shared.load(url)
            guard !Task.isCancelled, let self, self.representedId == targetId else { return }
            self.imageView.image = loaded
        }
    }
}

// MARK: - 卡片小角标（白底黑字，与原版 WallpaperCard 视觉一致）

private final class BadgePillView: UIView {
    private let stack = UIStackView()
    private let iconView = UIImageView()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.white.withAlphaComponent(0.94)
        layer.cornerRadius = 3
        layer.cornerCurve = .continuous
        clipsToBounds = true

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        iconView.tintColor = UIColor(hex: 0x17171A)
        iconView.contentMode = .scaleAspectFit
        stack.addArrangedSubview(iconView)

        label.font = .systemFont(ofSize: 9, weight: .semibold)
        label.textColor = UIColor(hex: 0x17171A)
        stack.addArrangedSubview(label)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(text: String, systemImage: String?) {
        label.text = text
        if let systemImage {
            let cfg = UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            iconView.image = UIImage(systemName: systemImage, withConfiguration: cfg)
            iconView.isHidden = false
        } else {
            iconView.image = nil
            iconView.isHidden = true
        }
    }
}

// MARK: - 底部状态 Footer（加载中 / 到底啦 / 加载失败重试）

private final class WaterfallFooterView: UICollectionReusableView {
    static let reuseId = "WaterfallFooterView"

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let endLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private var onRetry: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)

        endLabel.font = .systemFont(ofSize: 12)
        endLabel.textAlignment = .center
        endLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(endLabel)

        retryButton.setTitle("加载更多失败，点此重试", for: .normal)
        retryButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        retryButton.layer.cornerRadius = 15
        retryButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        retryButton.addTarget(self, action: #selector(handleRetry), for: .touchUpInside)
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(retryButton)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),

            endLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            endLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            retryButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            retryButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        loadingMore: Bool,
        endReached: Bool,
        errorMessage: String?,
        endText: String,
        dark: Bool,
        onRetry: @escaping () -> Void
    ) {
        self.onRetry = onRetry
        let tertiary = UIColor(hex: dark ? 0x6A6A75 : 0x9C9CA8)
        let secondary = UIColor(hex: dark ? 0x9B9BA5 : 0x6B6B77)
        let surfaceAlt = UIColor(hex: dark ? 0x17171C : 0xF3F3F6)

        spinner.color = tertiary
        endLabel.textColor = tertiary
        endLabel.text = endText
        retryButton.setTitleColor(secondary, for: .normal)
        retryButton.backgroundColor = surfaceAlt
        if let errorMessage, !errorMessage.isEmpty {
            retryButton.setTitle("\(errorMessage)，点此重试", for: .normal)
        } else {
            retryButton.setTitle("加载更多失败，点此重试", for: .normal)
        }

        if loadingMore {
            spinner.startAnimating()
            endLabel.isHidden = true
            retryButton.isHidden = true
        } else if endReached {
            spinner.stopAnimating()
            endLabel.isHidden = false
            retryButton.isHidden = true
        } else if errorMessage != nil {
            spinner.stopAnimating()
            endLabel.isHidden = true
            retryButton.isHidden = false
        } else {
            spinner.stopAnimating()
            endLabel.isHidden = true
            retryButton.isHidden = true
        }
    }

    @objc private func handleRetry() {
        onRetry?()
    }
}

private extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }
}
