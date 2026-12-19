import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var homeFeeds: HomeFeedsStore
    @EnvironmentObject private var favorites: FavoritesStore
    @EnvironmentObject private var scrollTop: ScrollTopCenter

    @Environment(\.colorScheme) private var scheme

    let onOpenSearch: () -> Void
    let onOpenDetail: (String) -> Void

    @State private var showFilter = false
    @State private var quick: Wallpaper?
    /// 懒挂载 + 保活：只实例化用户访问过的榜单，切换榜单时原列表与滚动位置原样留在内存里。
    @State private var mountedTabs: Set<Sorting> = []

    private var palette: Palette { Palette(dark: scheme == .dark) }
    private var sortOptions: [Sorting] { HomeFeedsStore.homeTabs }
    private var apiKey: String { settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 确保当前选中的榜单属于首页四个选项之一，异常旧值回退到「最新」。
    private var activeSorting: Sorting {
        sortOptions.contains(settings.filters.sorting) ? settings.filters.sorting : .dateAdded
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            feedStack
        }
        .background(palette.background)
        .onAppear {
            mountedTabs.insert(activeSorting)
        }
        .onChange(of: settings.filters.sorting) { _, _ in
            mountedTabs.insert(activeSorting)
        }
        .sheet(isPresented: $showFilter) {
            FilterSheet(filters: settings.filters) { updated in
                settings.filters = updated
            }
        }
        .sheet(item: $quick) { item in
            QuickActionSheet(wallpaper: item) {
                onOpenDetail(item.id)
            }
        }
    }

    // MARK: 顶部一行

    private var topBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(sortOptions) { option in
                        PillChip(title: option.label, selected: activeSorting == option) {
                            select(option)
                        }
                    }
                }
                .padding(.leading, 4)
                .padding(.vertical, 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            CircleIconButton(systemImage: "magnifyingglass", action: onOpenSearch)
            CircleIconButton(systemImage: "line.3.horizontal.decrease", action: { showFilter = true })
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    // MARK: 多榜单独立保活容器

    private var feedStack: some View {
        ZStack {
            ForEach(sortOptions) { option in
                if mountedTabs.contains(option) || option == activeSorting {
                    let isActive = option == activeSorting
                    HomeFeedPage(
                        sorting: option,
                        feed: homeFeeds.store(for: option),
                        scrollKey: homeFeeds.scrollKey(for: option),
                        resetToken: homeFeeds.resetToken(for: option),
                        isActive: isActive,
                        onOpenDetail: onOpenDetail,
                        onLongPress: { quick = $0 },
                        onResetScroll: { homeFeeds.markReset(for: option) }
                    )
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .zIndex(isActive ? 1 : 0)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func select(_ option: Sorting) {
        if activeSorting == option {
            if option == .random {
                homeFeeds.store(for: .random).reload(apiKey: apiKey)
            }
            return
        }
        mountedTabs.insert(option)
        settings.filters.sorting = option
    }
}

// MARK: - 单个榜单页面（独立 FeedStore + 独立 ScrollView + 滚动位置持久化）

private struct HomeFeedPage: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var scrollTop: ScrollTopCenter
    @Environment(\.colorScheme) private var scheme

    let sorting: Sorting
    @ObservedObject var feed: FeedStore
    let scrollKey: String
    let resetToken: Int
    let isActive: Bool
    let onOpenDetail: (String) -> Void
    let onLongPress: (Wallpaper) -> Void
    let onResetScroll: () -> Void

    private var palette: Palette { Palette(dark: scheme == .dark) }
    private var apiKey: String { settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        GeometryReader { geo in
            let gridWidth = max(1, geo.size.width - M.gridInset * 2)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        ScrollPositionBridge(
                            key: scrollKey,
                            isActive: isActive,
                            hasContent: !feed.items.isEmpty,
                            persist: true,
                            resetToken: resetToken,
                            resolveTargetY: { store in
                                if let anchor = store.anchor(for: scrollKey),
                                   let place = MasonryLayout.placement(
                                       for: anchor.id,
                                       items: feed.items,
                                       columns: settings.columns,
                                       width: gridWidth
                                   ) {
                                    return max(0, place.minY + CGFloat(anchor.deltaY))
                                }
                                return store.offset(for: scrollKey)
                            },
                            resolveAnchor: { y in
                                MasonryLayout.anchor(
                                    at: y,
                                    items: feed.items,
                                    columns: settings.columns,
                                    width: gridWidth
                                )
                            },
                            onNearBottom: {
                                feed.loadMore(apiKey: apiKey)
                            }
                        )
                        .frame(height: 0)
                        .id("top")

                        if feed.items.isEmpty {
                            stateArea
                                .frame(minHeight: max(geo.size.height * 0.72, 260))
                        } else {
                            MasonryColumns(
                                items: feed.items,
                                columns: settings.columns,
                                width: gridWidth,
                                showMeta: settings.showMeta,
                                downloadedIds: settings.downloadedIds,
                                enableLoadMore: true,
                                onOpen: { onOpenDetail($0.id) },
                                onLongPress: onLongPress,
                                onReachEnd: { feed.loadMore(apiKey: apiKey) }
                            )
                            .padding(.horizontal, M.gridInset)

                            footer
                        }
                    }
                    .padding(.bottom, 14)
                }
                .refreshable {
                    await feed.refresh(apiKey: apiKey)
                }
                .onChange(of: scrollTop.homeTick) { _, _ in
                    guard isActive else { return }
                    onResetScroll()
                    withAnimation(.easeOut(duration: 0.28)) {
                        proxy.scrollTo("top", anchor: .top)
                    }
                }
            }
        }
        .onAppear {
            if isActive { submit() }
        }
        .onChange(of: isActive) { _, nowActive in
            if nowActive { submit() }
        }
        .onChange(of: settings.filters) { _, _ in
            if isActive { submit() }
        }
        .onChange(of: settings.apiKey) { _, _ in
            if isActive { submit() }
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
                onRetry: { feed.reload(apiKey: apiKey) }
            )
        } else {
            EmptyStateView(
                systemImage: "sparkles",
                title: "这里还很安静",
                subtitle: "换个筛选条件试试"
            )
        }
    }

    @ViewBuilder
    private var footer: some View {
        if feed.loadingMore {
            ProgressView()
                .frame(width: 22, height: 22)
                .tint(palette.textTertiary)
                .padding(.vertical, 14)
        } else if feed.endReached {
            Text("到底啦")
                .font(F.bodySmall())
                .foregroundStyle(palette.textTertiary)
                .padding(.vertical, 14)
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
        } else {
            Color.clear.frame(height: 14)
        }
    }

    private func submit() {
        var params = settings.params(query: "")
        params.sorting = sorting
        feed.submit(params, apiKey: apiKey)
    }
}
