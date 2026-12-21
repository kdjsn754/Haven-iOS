import Foundation

/// 列表分页状态机：条件指纹去重 + 随机种子复用。
@MainActor
final class FeedStore: ObservableObject {
    @Published private(set) var items: [Wallpaper] = []
    @Published private(set) var loading = false
    @Published private(set) var loadingMore = false
    @Published private(set) var loadingPrevious = false
    @Published private(set) var endReached = false
    @Published private(set) var firstLoadedPage = 1
    @Published private(set) var totalPages = 1
    @Published var error: String?

    private var params = FeedParams()
    private var page = 1
    private var lastPage = 1
    private var submittedKey: String?
    private var task: Task<Void, Never>?
    private var previousTask: Task<Void, Never>?

    private var apiKey = ""

    /// 列表数据、页码或种子变化后回调（用于触发本地快照防抖落盘）。
    var onStateChanged: (() -> Void)?
    /// 当列表因筛选变化或主动刷新而清空重头加载时回调（用于把滚动位置归零）。
    var onReset: (() -> Void)?

    /// 提交一组条件。与上次完全相同且列表非空时直接返回——
    /// 这是「进详情再返回、切榜单回来、以及冷启动恢复后列表不跳回顶部」的关键。
    func submit(_ newParams: FeedParams, apiKey: String) {
        let key = newParams.key
        self.apiKey = apiKey
        if key == submittedKey && !items.isEmpty {
            // 同步除 seed 以外的参数，确保冷启动恢复快照后继续翻页时参数完整
            let preservedSeed = params.seed
            var merged = newParams
            merged.seed = preservedSeed
            params = merged
            return
        }
        submittedKey = key
        var fresh = newParams
        fresh.seed = nil
        params = fresh
        page = 1
        onReset?()
        start(reset: true)
    }

    /// 重新加载（随机模式下换一批）。
    func reload(apiKey: String) {
        self.apiKey = apiKey
        if params.sorting == .random { params.seed = nil }
        page = 1
        onReset?()
        start(reset: true)
    }

    func loadMore(apiKey: String) {
        self.apiKey = apiKey
        guard !loading, !loadingMore, !endReached else { return }
        start(reset: false)
    }

    /// 已成功加载的页数（供作者页自动定位进度展示）。
    var loadedPages: Int {
        if items.isEmpty { return 0 }
        return endReached ? max(1, page) : max(1, page - 1)
    }

    var hasPreviousPage: Bool {
        firstLoadedPage > 1
    }

    /// 等待当前正在进行的请求（首屏或翻页）完成。
    func waitForCurrentTask() async {
        await task?.value
    }

    /// 翻下一页并等待请求完成（供作者页小页数查找使用）。
    func loadMoreAndWait(apiKey: String) async {
        loadMore(apiKey: apiKey)
        await task?.value
    }

    /// 直接跳转到指定页（供作者页二分查找命中后秒切到目标页）。
    func jumpToPage(_ targetPage: Int, items newItems: [Wallpaper], lastPage newLastPage: Int) {
        task?.cancel()
        previousTask?.cancel()
        loading = false
        loadingMore = false
        loadingPrevious = false
        error = nil

        let clampedPage = max(1, targetPage)
        let clampedLast = max(newLastPage, clampedPage)
        items = newItems
        firstLoadedPage = clampedPage
        lastPage = clampedLast
        totalPages = clampedLast
        endReached = clampedPage >= clampedLast || newItems.isEmpty
        page = endReached ? clampedPage : clampedPage + 1
        onStateChanged?()
    }

    /// 向上加载上一页（当从中间页开始浏览时，补全前面的作品）。
    func loadPrevious(apiKey: String) {
        self.apiKey = apiKey
        guard firstLoadedPage > 1, !loading, !loadingPrevious else { return }
        previousTask?.cancel()
        loadingPrevious = true

        let targetPage = firstLoadedPage - 1
        let requestParams = params
        let key = apiKey

        previousTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await WallhavenAPI.shared.search(params: requestParams, page: targetPage, apiKey: key)
                if Task.isCancelled { return }
                let known = Set(self.items.map { $0.id })
                let fresh = result.items.filter { !known.contains($0.id) }
                if !fresh.isEmpty {
                    self.items.insert(contentsOf: fresh, at: 0)
                }
                self.firstLoadedPage = targetPage
                self.lastPage = max(self.lastPage, result.lastPage)
                self.totalPages = self.lastPage
                self.onStateChanged?()
            } catch {
                // 上翻失败时不覆盖已有列表，静默结束即可
            }
            self.loadingPrevious = false
        }
    }

    func refresh(apiKey: String) async {
        reload(apiKey: apiKey)
        await task?.value
    }

    /// 供下拉刷新用：确保条件变化时也重新拉。
    func submitAndWait(_ newParams: FeedParams, apiKey: String) async {
        submit(newParams, apiKey: apiKey)
        await task?.value
    }

    // MARK: - 本地快照导入 / 导出

    /// 导出本地快照：当列表超过 `maxItems` 时，绝不再砍掉用户正在看的尾部，
    /// 而是以当前锚点（或尾部）为核心保留滑动窗口，确保无论刷到多少页都能精准回到当前位置。
    func exportSnapshot(maxItems: Int = 600, anchorId: String? = nil) -> [String: Any]? {
        guard let submittedKey, !items.isEmpty else { return nil }

        let slice: [Wallpaper]
        let savedFirstPage: Int
        if items.count <= maxItems {
            slice = items
            savedFirstPage = firstLoadedPage
        } else {
            // 默认保留最后 maxItems 张；如果当前锚点更靠前，则以锚点前留 120 张为起点截取窗口
            var startIndex = items.count - maxItems
            if let anchorId, let idx = items.firstIndex(where: { $0.id == anchorId }) {
                let desiredStart = max(0, idx - 120)
                startIndex = min(startIndex, desiredStart)
            }
            // 按 24 张/页估算丢弃的页数，保持页码语义连续
            let droppedPages = startIndex / 24
            slice = Array(items[startIndex..<min(startIndex + maxItems, items.count)])
            savedFirstPage = firstLoadedPage + droppedPages
        }

        var dict: [String: Any] = [
            "submitted_key": submittedKey,
            "first_loaded_page": savedFirstPage,
            "page": page,
            "last_page": lastPage,
            "end_reached": endReached,
            "query": params.query,
            "sorting": params.sorting.rawValue,
            "top_range": params.topRange,
            "categories": params.categories,
            "purity": params.purity,
            "resolution": params.resolution,
            "ratio": params.ratio,
            "color": params.color,
            "order": params.order,
            "items": slice.map { $0.jsonObject },
        ]
        if let seed = params.seed, !seed.isEmpty {
            dict["seed"] = seed
        }
        return dict
    }

    func restoreSnapshot(_ dict: [String: Any]) {
        guard let key = dict["submitted_key"] as? String, !key.isEmpty,
              let rawItems = dict["items"] as? [[String: Any]]
        else { return }
        let restored = rawItems.compactMap { Wallpaper(json: $0) }
        guard !restored.isEmpty else { return }

        submittedKey = key
        items = restored
        firstLoadedPage = max(1, (dict["first_loaded_page"] as? Int) ?? 1)
        page = max(1, (dict["page"] as? Int) ?? 2)
        lastPage = max(1, (dict["last_page"] as? Int) ?? page)
        totalPages = lastPage
        endReached = (dict["end_reached"] as? Bool) ?? false

        params.query = (dict["query"] as? String) ?? ""
        if let rawSort = dict["sorting"] as? String, let s = Sorting(rawValue: rawSort) {
            params.sorting = s
        }
        if let topRange = dict["top_range"] as? String, !topRange.isEmpty { params.topRange = topRange }
        if let categories = dict["categories"] as? String, !categories.isEmpty { params.categories = categories }
        if let purity = dict["purity"] as? String, !purity.isEmpty { params.purity = purity }
        if let resolution = dict["resolution"] as? String { params.resolution = resolution }
        if let ratio = dict["ratio"] as? String { params.ratio = ratio }
        if let color = dict["color"] as? String { params.color = color }
        if let order = dict["order"] as? String, !order.isEmpty { params.order = order }
        if let seed = dict["seed"] as? String, !seed.isEmpty {
            params.seed = seed
        }
    }

    private func start(reset: Bool) {
        task?.cancel()
        if reset {
            previousTask?.cancel()
            loadingPrevious = false
            loading = true
            error = nil
            items = []
            endReached = false
            firstLoadedPage = 1
        } else {
            loadingMore = true
        }

        let requestPage = reset ? 1 : page
        let requestParams = params
        let key = apiKey

        task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await WallhavenAPI.shared.search(params: requestParams, page: requestPage, apiKey: key)
                if Task.isCancelled { return }
                if requestParams.sorting == .random, self.params.seed == nil {
                    self.params.seed = result.seed
                }
                if reset {
                    self.items = result.items
                } else {
                    let known = Set(self.items.map { $0.id })
                    self.items.append(contentsOf: result.items.filter { !known.contains($0.id) })
                }
                self.lastPage = result.lastPage
                self.totalPages = result.lastPage
                self.endReached = requestPage >= result.lastPage || result.items.isEmpty
                if !self.endReached { self.page = requestPage + 1 } else { self.page = requestPage }
                self.error = nil
                self.onStateChanged?()
            } catch {
                if !Task.isCancelled {
                    self.error = (error as? APIError)?.message ?? error.localizedDescription
                }
            }
            self.loading = false
            self.loadingMore = false
        }
    }
}
