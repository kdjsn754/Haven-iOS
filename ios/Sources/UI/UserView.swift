import SwiftUI

/// 作者主页各排序的独立状态容器：切「最新 / 浏览 / 收藏」再切回时保留原列表。
@MainActor
private final class UserFeedsStore: ObservableObject {
    private var stores: [Sorting: FeedStore] = [:]

    func store(for sorting: Sorting) -> FeedStore {
        if let existing = stores[sorting] { return existing }
        let created = FeedStore()
        stores[sorting] = created
        return created
    }
}

/// 上传者主页：在 App 内直接看他上传的全部作品，不再跳去浏览器。
///
/// 数据侧用的是 Wallhaven 搜索的高级语法 `q=@用户名`——官方 API 没有公开的
/// 「按用户列作品」端点，`@user` 就是它自己的写法，首页/搜索页走的是同一个 `/search`。
struct UserView: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme

    let username: String
    /// 从详情页点击上传者带入的当前壁纸 id：自动翻页并居中定位到这张图。
    var anchorWallpaperId: String? = nil
    let onOpenDetail: (String) -> Void

    @StateObject private var feeds = UserFeedsStore()
    @State private var sorting: Sorting = .dateAdded
    @State private var mountedSortings: Set<Sorting> = [.dateAdded]
    @State private var quick: Wallpaper?

    private var palette: Palette { Palette(dark: scheme == .dark) }
    /// 这里的排序只保留对「某人的作品」有意义的几种。
    private var sortOptions: [Sorting] { [.dateAdded, .views, .favorites] }

    var body: some View {
        ZStack {
            ForEach(sortOptions) { option in
                if mountedSortings.contains(option) || option == sorting {
                    let isActive = option == sorting
                    UserFeedPage(
                        username: username,
                        sorting: option,
                        sortOptions: sortOptions,
                        anchorWallpaperId: option == .dateAdded ? anchorWallpaperId : nil,
                        feed: feeds.store(for: option),
                        isActive: isActive,
                        onSelectSorting: { next in
                            mountedSortings.insert(next)
                            sorting = next
                        },
                        onOpenDetail: onOpenDetail,
                        onLongPress: { quick = $0 }
                    )
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .zIndex(isActive ? 1 : 0)
                }
            }
        }
        .background(palette.background)
        // 系统导航栏交给系统管，侧滑返回照旧有；这里只是多一层保险。
        .background(SwipeBackEnabler())
        .navigationTitle(username)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .sheet(item: $quick) { item in
            QuickActionSheet(wallpaper: item) {
                onOpenDetail(item.id)
            }
        }
    }
}

// MARK: - 作者页单个排序视图（独立保活 + 自动定位）

private struct UserFeedPage: View {
    private enum LocateState: Equatable {
        case idle
        case searching(String)
        case notFound(String)
    }

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme

    let username: String
    let sorting: Sorting
    let sortOptions: [Sorting]
    let anchorWallpaperId: String?
    @ObservedObject var feed: FeedStore
    let isActive: Bool
    let onSelectSorting: (Sorting) -> Void
    let onOpenDetail: (String) -> Void
    let onLongPress: (Wallpaper) -> Void

    @State private var locateState: LocateState = .idle
    @State private var highlightedId: String?
    @State private var hasHandledAnchor = false
    @State private var scrollResetToken = 0
    @State private var scrollCommand: ScrollCommand?
    @State private var commandSeq = 0
    @State private var headerHeight: CGFloat = 120
    @State private var locateTask: Task<Void, Never>?

    private var palette: Palette { Palette(dark: scheme == .dark) }
    private var apiKey: String { settings.trimmedKey }
    private var scrollKey: String { "user.\(username.lowercased()).\(sorting.rawValue)" }

    var body: some View {
        GeometryReader { geo in
            let gridWidth = max(1, geo.size.width - M.gridInset * 2)
            let viewportHeight = max(1, geo.size.height)
            ZStack(alignment: .top) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        ScrollPositionBridge(
                            key: scrollKey,
                            isActive: isActive && locateState == .idle,
                            hasContent: !feed.items.isEmpty,
                            persist: false,
                            resetToken: scrollResetToken,
                            scrollCommand: scrollCommand,
                            onNearBottom: {
                                feed.loadMore(apiKey: apiKey)
                            }
                        )
                        .frame(height: 0)

                        VStack(spacing: 0) {
                            header
                            sortRow

                            if feed.hasPreviousPage {
                                pageJumpBar
                            }
                        }
                        .background(
                            GeometryReader { hGeo in
                                Color.clear
                                    .onAppear { headerHeight = hGeo.size.height }
                                    .onChange(of: hGeo.size.height) { _, h in headerHeight = h }
                            }
                        )

                        if feed.items.isEmpty {
                            stateArea
                                .frame(minHeight: max(geo.size.height * 0.5, 220))
                        } else {
                            MasonryColumns(
                                items: feed.items,
                                columns: settings.columns,
                                width: gridWidth,
                                showMeta: settings.showMeta,
                                downloadedIds: settings.downloadedIds,
                                enableLoadMore: true,
                                highlightedId: highlightedId,
                                onOpen: { onOpenDetail($0.id) },
                                onLongPress: onLongPress,
                                onReachEnd: { feed.loadMore(apiKey: apiKey) }
                            )
                            .padding(.horizontal, M.gridInset)

                            footer
                        }
                    }
                    .padding(.bottom, 40)
                }
                .refreshable {
                    cancelLocate()
                    highlightedId = nil
                    await feed.refresh(apiKey: apiKey)
                }

                locateBanner
            }
            .onAppear {
                if isActive {
                    submit()
                    startLocateIfNeeded(gridWidth: gridWidth, viewportHeight: viewportHeight)
                }
            }
            .onChange(of: isActive) { _, nowActive in
                if nowActive {
                    submit()
                    startLocateIfNeeded(gridWidth: gridWidth, viewportHeight: viewportHeight)
                } else {
                    cancelLocate()
                }
            }
            .onChange(of: settings.filters.purities) { _, _ in
                if isActive { submit() }
            }
            .onChange(of: settings.apiKey) { _, _ in
                if isActive { submit() }
            }
            .onDisappear {
                cancelLocate()
            }
        }
    }

    // MARK: 中间页导航条（二分跳转后可随时向上翻页或回第 1 页）

    private var pageJumpBar: some View {
        HStack(spacing: 10) {
            Text("当前第 \(feed.firstLoadedPage) / \(feed.totalPages) 页")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(palette.textSecondary)

            Spacer(minLength: 0)

            Button {
                feed.loadPrevious(apiKey: apiKey)
            } label: {
                HStack(spacing: 4) {
                    if feed.loadingPrevious {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text("上一页")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(palette.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.surfaceAlt, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(feed.loadingPrevious)

            Button {
                highlightedId = nil
                feed.reload(apiKey: apiKey)
            } label: {
                Text("回第 1 页")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.surfaceAlt, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    // MARK: 自动定位进度条

    @ViewBuilder
    private var locateBanner: some View {
        switch locateState {
        case .idle:
            EmptyView()
        case .searching(let text):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(palette.onInk)
                Text(text)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.onInk)
                Button("取消") {
                    cancelLocate()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.onInk.opacity(0.85))
                .padding(.leading, 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(palette.ink.opacity(0.92), in: Capsule())
            .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        case .notFound(let message):
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.onInk)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(palette.ink.opacity(0.92), in: Capsule())
                .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    // MARK: 定位逻辑（按上传时间二分查找，几千页也能在 ~10 次请求内精准直达）

    private func startLocateIfNeeded(gridWidth: CGFloat, viewportHeight: CGFloat) {
        guard !hasHandledAnchor, let targetId = anchorWallpaperId, !targetId.isEmpty else { return }
        hasHandledAnchor = true
        // 清空同作者旧会话滚动位置，避免和本次定位冲突
        ScrollMemoryStore.shared.reset(for: scrollKey, persist: false)
        scrollResetToken += 1

        locateTask?.cancel()
        locateTask = Task { @MainActor in
            withAnimation(.easeOut(duration: 0.2)) {
                locateState = .searching("正在定位当前壁纸…")
            }

            // 1. 等待第 1 页加载完成
            await feed.waitForCurrentTask()
            if Task.isCancelled { return }

            if feed.items.contains(where: { $0.id == targetId }) {
                locateState = .idle
                scrollToTarget(targetId, gridWidth: gridWidth, viewportHeight: viewportHeight)
                return
            }

            let total = feed.totalPages
            if total <= 1 || feed.error != nil {
                await showNotFound(targetId: targetId)
                return
            }

            // 2. 总页数 ≤ 3 时直接顺序拉完，保留从第 1 页开始的完整上下文
            if total <= 3 {
                while !Task.isCancelled && !feed.endReached && feed.error == nil {
                    let next = feed.loadedPages + 1
                    locateState = .searching("正在定位 · 第 \(next) / \(total) 页")
                    await feed.loadMoreAndWait(apiKey: apiKey)
                    if feed.items.contains(where: { $0.id == targetId }) {
                        locateState = .idle
                        scrollToTarget(targetId, gridWidth: gridWidth, viewportHeight: viewportHeight)
                        return
                    }
                }
                await showNotFound(targetId: targetId)
                return
            }

            // 3. 拿到目标壁纸的上传时间（优先读详情页留下的缓存，没有再单独查一次详情）
            var targetTime = WallpaperCache.shared.get(targetId)?.createdAtKey ?? ""
            if targetTime.isEmpty {
                if let detail = try? await WallhavenAPI.shared.wallpaper(id: targetId, apiKey: apiKey) {
                    WallpaperCache.shared.put(detail)
                    targetTime = detail.createdAtKey
                }
            }
            if Task.isCancelled { return }

            guard !targetTime.isEmpty else {
                await showNotFound(targetId: targetId)
                return
            }

            // 4. 按上传时间倒序二分查找目标页
            let searchParams = params()
            let key = apiKey
            var low = 2
            var high = total
            var visited: Set<Int> = [1]
            var candidatePage: Int?
            var steps = 0
            let maxSteps = 18

            while low <= high && steps < maxSteps && !Task.isCancelled {
                steps += 1
                let mid = low + (high - low) / 2
                visited.insert(mid)
                locateState = .searching("二分定位中 · 第 \(mid) / \(total) 页")

                do {
                    let result = try await WallhavenAPI.shared.search(params: searchParams, page: mid, apiKey: key)
                    if Task.isCancelled { return }

                    if result.items.contains(where: { $0.id == targetId }) {
                        feed.jumpToPage(mid, items: result.items, lastPage: result.lastPage)
                        locateState = .idle
                        scrollToTarget(targetId, gridWidth: gridWidth, viewportHeight: viewportHeight)
                        return
                    }

                    let times = result.items.map(\.createdAtKey).filter { !$0.isEmpty }
                    guard let newest = times.max(), let oldest = times.min() else {
                        high = mid - 1
                        continue
                    }

                    if targetTime > newest {
                        // 目标上传时间更新 → 在更前面的页
                        high = mid - 1
                    } else if targetTime < oldest {
                        // 目标上传时间更早 → 在更后面的页
                        low = mid + 1
                    } else {
                        // 目标时间落在本页区间内（可能同秒上传跨到了相邻页），跳出后扫邻页
                        candidatePage = mid
                        break
                    }
                } catch {
                    if Task.isCancelled { return }
                    break
                }

                try? await Task.sleep(nanoseconds: 120_000_000)
            }

            if Task.isCancelled { return }

            // 5. 兜底扫描相邻页（应对同秒上传或边界时间跨页）
            let center = candidatePage ?? min(max(2, low), total)
            let neighbors = [center - 1, center + 1, center - 2, center + 2]
                .filter { $0 >= 2 && $0 <= total && !visited.contains($0) }

            for p in neighbors {
                if Task.isCancelled { return }
                locateState = .searching("正在微调 · 第 \(p) / \(total) 页")
                if let result = try? await WallhavenAPI.shared.search(params: searchParams, page: p, apiKey: key) {
                    if Task.isCancelled { return }
                    if result.items.contains(where: { $0.id == targetId }) {
                        feed.jumpToPage(p, items: result.items, lastPage: result.lastPage)
                        locateState = .idle
                        scrollToTarget(targetId, gridWidth: gridWidth, viewportHeight: viewportHeight)
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
            }

            await showNotFound(targetId: targetId)
        }
    }

    private func showNotFound(targetId: String) async {
        guard !Task.isCancelled else { return }
        let tip: String
        if let cached = WallpaperCache.shared.get(targetId),
           !settings.filters.purities.contains(cached.purity) {
            tip = "当前分级筛选隐藏了这张壁纸"
        } else {
            tip = "未在当前筛选下找到这张壁纸"
        }

        withAnimation(.easeOut(duration: 0.2)) {
            locateState = .notFound(tip)
        }
        try? await Task.sleep(nanoseconds: 2_800_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            locateState = .idle
        }
    }

    /// 用确定性数学布局算出目标卡片的精确垂直中心，通过 `ScrollPositionBridge` 强制 `x = 0` 居中滚动，
    /// 彻底避免 SwiftUI `ScrollViewReader.scrollTo(..., anchor: .center)` 把右列卡片横向拉偏。
    private func scrollToTarget(_ targetId: String, gridWidth: CGFloat, viewportHeight: CGFloat) {
        highlightedId = targetId
        Task { @MainActor in
            // 等一拍让 jumpToPage 的新布局和顶部 pageJumpBar 高度更新完成
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            if let place = MasonryLayout.placement(
                for: targetId,
                items: feed.items,
                columns: settings.columns,
                width: gridWidth
            ) {
                let targetY = max(0, headerHeight + place.midY - viewportHeight * 0.5)
                commandSeq += 1
                scrollCommand = ScrollCommand(targetY: targetY, animated: true, token: commandSeq)
            }
            // 高亮保留约 3.5 秒后柔和淡出
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, highlightedId == targetId else { return }
            withAnimation(.easeOut(duration: 0.35)) {
                highlightedId = nil
            }
        }
    }

    private func cancelLocate() {
        locateTask?.cancel()
        locateTask = nil
        if locateState != .idle {
            withAnimation(.easeOut(duration: 0.18)) {
                locateState = .idle
            }
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                LinearGradient(
                    colors: [Color(hex: 0x357EF6), Color(hex: 0x1BBEB7)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Text(initial)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: 56, height: 56)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(username)
                    .font(F.pageTitle())
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(F.bodySmall())
                    .foregroundStyle(palette.textTertiary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 14)
    }

    private var initial: String {
        username.first.map { String($0).uppercased() } ?? "?"
    }

    private var subtitle: String {
        if feed.items.isEmpty { return feed.loading ? "正在加载作品…" : "Wallhaven 创作者" }
        if feed.endReached { return "共 \(feed.items.count) 张作品" }
        return "已加载 \(feed.items.count) 张，继续下滑"
    }

    private var sortRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(sortOptions) { option in
                    PillChip(title: option.label, selected: sorting == option) {
                        guard sorting != option else { return }
                        onSelectSorting(option)
                    }
                }
            }
            .padding(.horizontal, 14)
        }
        .padding(.bottom, 12)
    }

    // MARK: 列表尾部

    @ViewBuilder
    private var footer: some View {
        if feed.loadingMore {
            ProgressView()
                .frame(width: 22, height: 22)
                .tint(palette.textTertiary)
                .padding(.vertical, 14)
        } else if feed.endReached {
            Text("已经到底啦")
                .font(F.bodySmall())
                .foregroundStyle(palette.textTertiary)
                .padding(.vertical, 16)
        } else if feed.error != nil {
            Button {
                feed.loadMore(apiKey: apiKey)
            } label: {
                Text("加载更多失败，点此重试")
                    .font(F.bodySmall())
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(palette.surfaceAlt, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var stateArea: some View {
        if feed.loading {
            ProgressView()
                .tint(palette.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = feed.error {
            EmptyStateView(
                systemImage: "wifi.exclamationmark",
                title: "加载失败",
                subtitle: error,
                retryTitle: "重试",
                onRetry: { submit() }
            )
        } else {
            EmptyStateView(
                systemImage: "person.crop.circle.badge.questionmark",
                title: "没有找到他的作品",
                subtitle: "可能被当前的分级或分类筛选挡住了，去设置里放宽试试"
            )
        }
    }

    // MARK: 请求

    /// `@用户名` 是 Wallhaven 自带的作者检索写法；分类固定全开（不然会漏作品），
    /// 分级跟随用户自己的三档选择。
    private func params() -> FeedParams {
        var p = FeedParams()
        p.query = "@" + username
        p.sorting = sorting
        p.order = "desc"
        p.categories = "111"
        p.purity = settings.filters.purityParam
        p.topRange = "1M"
        return p
    }

    private func submit() {
        feed.submit(params(), apiKey: apiKey)
    }
}
