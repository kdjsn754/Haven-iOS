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
        case searching(page: Int)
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
    @State private var locateTask: Task<Void, Never>?

    private let maxAutoLocatePages = 20

    private var palette: Palette { Palette(dark: scheme == .dark) }
    private var apiKey: String { settings.trimmedKey }
    private var scrollKey: String { "user.\(username.lowercased()).\(sorting.rawValue)" }

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ZStack(alignment: .top) {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 0) {
                            ScrollPositionBridge(
                                key: scrollKey,
                                isActive: isActive && locateState == .idle,
                                hasContent: !feed.items.isEmpty,
                                persist: false,
                                resetToken: scrollResetToken
                            )
                            .frame(height: 0)

                            header
                            sortRow

                            if feed.items.isEmpty {
                                stateArea
                                    .frame(minHeight: max(geo.size.height * 0.5, 220))
                            } else {
                                MasonryColumns(
                                    items: feed.items,
                                    columns: settings.columns,
                                    width: geo.size.width - M.gridInset * 2,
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
                        startLocateIfNeeded(proxy: proxy)
                    }
                }
                .onChange(of: isActive) { _, nowActive in
                    if nowActive {
                        submit()
                        startLocateIfNeeded(proxy: proxy)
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
    }

    // MARK: 自动定位进度条

    @ViewBuilder
    private var locateBanner: some View {
        switch locateState {
        case .idle:
            EmptyView()
        case .searching(let page):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(palette.onInk)
                Text(page > 1 ? "正在定位当前壁纸 · 第 \(page) 页" : "正在定位当前壁纸…")
                    .font(.system(size: 12, weight: .medium))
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

    // MARK: 定位逻辑

    private func startLocateIfNeeded(proxy: ScrollViewProxy) {
        guard !hasHandledAnchor, let targetId = anchorWallpaperId, !targetId.isEmpty else { return }
        hasHandledAnchor = true
        // 清空同作者旧会话滚动位置，避免和本次定位冲突
        ScrollMemoryStore.shared.reset(for: scrollKey, persist: false)
        scrollResetToken += 1

        locateTask?.cancel()
        locateTask = Task { @MainActor in
            withAnimation(.easeOut(duration: 0.2)) {
                locateState = .searching(page: max(1, feed.loadedPages))
            }

            // 等待首屏请求完成
            await feed.waitForCurrentTask()
            if Task.isCancelled { return }

            // 逐页查找目标壁纸，直到找到 / 到底 / 达到自动查找上限
            while !Task.isCancelled {
                if feed.items.contains(where: { $0.id == targetId }) {
                    locateState = .idle
                    scrollToTarget(targetId, proxy: proxy)
                    return
                }
                if feed.endReached || feed.error != nil || feed.loadedPages >= maxAutoLocatePages {
                    break
                }
                let nextPage = feed.loadedPages + 1
                locateState = .searching(page: nextPage)
                // 轻量节流，避免连续翻页触发 Wallhaven 接口频率限制
                try? await Task.sleep(nanoseconds: 160_000_000)
                if Task.isCancelled { return }
                await feed.loadMoreAndWait(apiKey: apiKey)
            }

            guard !Task.isCancelled else { return }

            if feed.items.contains(where: { $0.id == targetId }) {
                locateState = .idle
                scrollToTarget(targetId, proxy: proxy)
                return
            }

            let tip: String
            if let cached = WallpaperCache.shared.get(targetId),
               !settings.filters.purities.contains(cached.purity) {
                tip = "当前分级筛选隐藏了这张壁纸"
            } else if !feed.endReached {
                tip = "该作品较早，暂未在最近 \(feed.items.count) 张中找到"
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
    }

    private func scrollToTarget(_ targetId: String, proxy: ScrollViewProxy) {
        highlightedId = targetId
        // 先立即跳过去让 LazyVStack 展开目标附近区域，再微调居中对齐
        proxy.scrollTo(targetId, anchor: .center)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo(targetId, anchor: .center)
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
