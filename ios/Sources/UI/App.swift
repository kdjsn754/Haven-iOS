import SwiftUI

@main
struct HavenApp: App {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var settings = AppSettings()
    @StateObject private var favorites = FavoritesStore()
    @StateObject private var history = DownloadHistoryStore()
    @StateObject private var homeFeeds = HomeFeedsStore()
    @StateObject private var toasts = ToastCenter()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(favorites)
                .environmentObject(history)
                .environmentObject(homeFeeds)
                .environmentObject(toasts)
                .preferredColorScheme(settings.theme.colorScheme)
                .task {
                    // 启动 3 秒后静默巡检一次磁盘缓存，避开首屏加载高峰
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    ImageCache.shared.trimInBackground()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .inactive || phase == .background {
                homeFeeds.flush()
                ScrollMemoryStore.shared.flush()
            }
            if phase == .background {
                ImageCache.shared.trimInBackground()
            }
        }
    }
}

enum Tab: Hashable {
    case home
    case settings
}

enum Route: Hashable {
    case search
    case favorites
    case downloads
    case detail(String)
    /// 上传者主页（app 内查看他上传的全部作品；附带从详情页带入的壁纸 id 以便自动定位）
    case user(String, String?)
    // 设置二级页
    case settingsAccount
    case settingsBrowse
    case settingsStorage
    case settingsAbout
}

struct RootView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var favorites: FavoritesStore
    @EnvironmentObject private var homeFeeds: HomeFeedsStore
    @EnvironmentObject private var toasts: ToastCenter
    @Environment(\.colorScheme) private var scheme

    @State private var tab: Tab = .home
    @State private var homePath: [Route] = []
    @State private var settingsPath: [Route] = []
    @StateObject private var scrollTop = ScrollTopCenter()

    private var palette: Palette { Palette(dark: scheme == .dark) }

    var body: some View {
        ZStack(alignment: .bottom) {
            palette.background.ignoresSafeArea()

            // 原生 TabView：iOS 26 起底部栏是系统的液态玻璃胶囊（Liquid Glass），
            // 自带浮动、折射、滚动收起等系统行为，不再自己画胶囊。
            TabView(selection: selection) {
                NavigationStack(path: $homePath) {
                    HomeView(
                        onOpenSearch: { homePath.append(.search) },
                        onOpenDetail: { homePath.append(.detail($0)) }
                    )
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationBarBackButtonHidden(true)
                    .navigationDestination(for: Route.self) { route in
                        destination(route, path: $homePath)
                    }
                }
                .tabItem { Label("首页", systemImage: "house.fill") }
                .tag(Tab.home)

                NavigationStack(path: $settingsPath) {
                    SettingsView(onOpen: { settingsPath.append($0) })
                        .toolbar(.hidden, for: .navigationBar)
                        .navigationBarBackButtonHidden(true)
                        .navigationDestination(for: Route.self) { route in
                            destination(route, path: $settingsPath)
                        }
                }
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(Tab.settings)
            }
            .tint(palette.textPrimary)
            .background {
                // 兜底：直接听底栏的点击，判断是不是"再点一次当前项"。
                TabBarTapObserver { index in
                    let target: Tab = index == 0 ? .home : .settings
                    if target == tab {
                        scrollTop.reselect(target)
                    } else {
                        tab = target
                    }
                }
            }

            if let message = toasts.message {
                ToastView(text: message)
                    .animation(.easeInOut(duration: 0.18), value: toasts.message)
            }
        }
        .environmentObject(scrollTop)
        .onOpenURL { url in
            if let id = RootView.wallpaperId(from: url) {
                tab = .home
                homePath.append(.detail(id))
            }
        }
    }

    private var selection: Binding<Tab> {
        Binding(
            get: { tab },
            set: { next in
                if next == tab {
                    // 再点一次当前项：把这张列表滚回顶部。
                    scrollTop.reselect(next)
                } else {
                    tab = next
                }
            }
        )
    }

    @ViewBuilder
    private func destination(_ route: Route, path: Binding<[Route]>) -> some View {
        switch route {
        case .search:
            // 搜索页交回系统导航栏：返回按钮就是原生的液态玻璃圆钮，
            // 右侧筛选也走原生 toolbar item，侧滑返回随系统一起生效。
            SearchView(onOpenDetail: { path.wrappedValue.append(.detail($0)) })
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar(.hidden, for: .tabBar)

        case .favorites:
            FavoritesView(onOpenDetail: { path.wrappedValue.append(.detail($0)) })
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar(.hidden, for: .tabBar)

        case .downloads:
            DownloadsPage(onOpenDetail: { path.wrappedValue.append(.detail($0)) })
                .toolbar(.visible, for: .navigationBar)

        case .settingsAccount:
            // 设置二级页保留系统导航栏（原生返回 + 侧滑），底栏继续显示。
            AccountPage()

        case .settingsBrowse:
            BrowsePage(onOpen: { path.wrappedValue.append($0) })

        case .settingsStorage:
            StoragePage(onOpen: { path.wrappedValue.append($0) })

        case .settingsAbout:
            AboutPage()

        case .detail(let id):
            DetailView(
                id: id,
                onBack: { pop(path) },
                onOpenDetail: { path.wrappedValue.append(.detail($0)) },
                onOpenUser: { name, anchorId in
                    path.wrappedValue.append(.user(name, anchorId))
                }
            )
            // 详情页留系统导航栏：返回按钮就是系统玻璃圆钮，页面上不再叠第二套按钮。
            .toolbar(.visible, for: .navigationBar)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)

        case .user(let name, let anchorId):
            UserView(
                username: name,
                anchorWallpaperId: anchorId,
                onOpenDetail: { path.wrappedValue.append(.detail($0)) }
            )
                // 原生导航栏 + 标题 = 用户名，返回与侧滑都交给系统。
                .toolbar(.visible, for: .navigationBar)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .tabBar)
        }
    }

    private func pop(_ path: Binding<[Route]>) {
        guard !path.wrappedValue.isEmpty else { return }
        path.wrappedValue.removeLast()
    }

    /// haven://w/{id}
    static func wallpaperId(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "haven" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if parts.count >= 2, parts[0].lowercased() == "w" { return parts[1] }
        return parts.last
    }
}
