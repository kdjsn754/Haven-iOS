import SwiftUI

/// 上传者主页：在 App 内直接看他上传的全部作品，不再跳去浏览器。
///
/// 数据侧用的是 Wallhaven 搜索的高级语法 `q=@用户名`——官方 API 没有公开的
/// 「按用户列作品」端点，`@user` 就是它自己的写法，首页/搜索页走的是同一个 `/search`。
struct UserView: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.colorScheme) private var scheme

    let username: String
    let onOpenDetail: (String) -> Void

    @StateObject private var feed = FeedStore()
    @State private var sorting: Sorting = .dateAdded
    @State private var quick: Wallpaper?

    private var palette: Palette { Palette(dark: scheme == .dark) }
    private var apiKey: String { settings.trimmedKey }
    /// 这里的排序只保留对「某人的作品」有意义的几种。
    private var sortOptions: [Sorting] { [.dateAdded, .views, .favorites] }

    var body: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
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
                            onOpen: { onOpenDetail($0.id) },
                            onLongPress: { quick = $0 },
                            onReachEnd: { feed.loadMore(apiKey: apiKey) }
                        )
                        .padding(.horizontal, M.gridInset)

                        footer
                    }
                }
                .padding(.bottom, 40)
            }
            .refreshable { await feed.refresh(apiKey: apiKey) }
        }
        .background(palette.background)
        // 系统导航栏交给系统管，侧滑返回照旧有；这里只是多一层保险。
        .background(SwipeBackEnabler())
        .navigationTitle(username)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .onAppear { submit() }
        .onChange(of: settings.filters.purities) { _, _ in submit() }
        .onChange(of: settings.apiKey) { _, _ in submit() }
        .sheet(item: $quick) { item in
            QuickActionSheet(wallpaper: item) {
                onOpenDetail(item.id)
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
                        sorting = option
                        submit()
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
