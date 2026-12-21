import Foundation
import CoreGraphics

// MARK: - 滚动位置持久化

/// 记住每个列表页面的纵向滚动偏移（`contentOffset.y`）及顶部锚点壁纸，
/// 支持内存即时读取与本地文件防抖持久化。
///
/// 适用范围：
/// - 首页四个榜单（`home.date_added` / `home.toplist` / `home.random` / `home.favorites`）
/// - 收藏页（`favorites`）
/// - 下载记录页（`downloads`）
/// - 其他临时页面可通过 `persist: false` 仅做会话级记忆
@MainActor
final class ScrollMemoryStore: ObservableObject {
    struct AnchorRecord {
        let id: String
        let deltaY: Double
    }

    static let shared = ScrollMemoryStore()

    private var offsets: [String: Double] = [:]
    private var anchors: [String: AnchorRecord] = [:]
    private var persistentKeys: Set<String> = []
    private var saveWorkItem: DispatchWorkItem?
    private let ioQueue = DispatchQueue(label: "com.haven.scroll-memory.io", qos: .utility)
    private let fileURL: URL

    init() {
        self.fileURL = Self.makeFileURL(name: "scroll_positions_v1.json")
        load()
    }

    func offset(for key: String) -> CGFloat {
        CGFloat(max(0, offsets[key] ?? 0))
    }

    func anchor(for key: String) -> AnchorRecord? {
        anchors[key]
    }

    func record(
        _ offset: CGFloat,
        anchorId: String? = nil,
        anchorDeltaY: CGFloat = 0,
        for key: String,
        persist: Bool = true
    ) {
        let clamped = max(0, Double(offset))
        if persist { persistentKeys.insert(key) }

        var changed = false
        if let existing = offsets[key] {
            if abs(existing - clamped) >= 1.0 {
                offsets[key] = clamped
                changed = true
            }
        } else {
            offsets[key] = clamped
            changed = true
        }

        if let anchorId, !anchorId.isEmpty {
            let delta = Double(anchorDeltaY)
            if let old = anchors[key] {
                if old.id != anchorId || abs(old.deltaY - delta) >= 1.0 {
                    anchors[key] = AnchorRecord(id: anchorId, deltaY: delta)
                    changed = true
                }
            } else {
                anchors[key] = AnchorRecord(id: anchorId, deltaY: delta)
                changed = true
            }
        }

        if changed && persist { scheduleSave() }
    }

    func reset(for key: String, persist: Bool = true) {
        if persist { persistentKeys.insert(key) }
        let hadOffset = (offsets[key] ?? 0) != 0
        let hadAnchor = anchors[key] != nil
        guard hadOffset || hadAnchor else { return }
        offsets[key] = 0
        anchors.removeValue(forKey: key)
        if persist { scheduleSave() }
    }

    /// 立即同步落盘（退后台 / 失活时调用，防止上滑杀掉 App 丢失最后一次滚动位置）。
    func flush() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        let snapshot = persistentSnapshot()
        let url = fileURL
        ioQueue.sync {
            Self.writeJSON(snapshot, to: url)
        }
    }

    private func persistentSnapshot() -> [String: Any] {
        var result: [String: Any] = [:]
        for k in persistentKeys {
            var entry: [String: Any] = ["y": offsets[k] ?? 0]
            if let a = anchors[k] {
                entry["anchor_id"] = a.id
                entry["anchor_delta"] = a.deltaY
            }
            result[k] = entry
        }
        return result
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let snapshot = self.persistentSnapshot()
            let url = self.fileURL
            self.ioQueue.async {
                Self.writeJSON(snapshot, to: url)
            }
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        for (k, v) in raw {
            if let num = v as? NSNumber {
                // 兼容旧版只存数字的格式
                offsets[k] = max(0, num.doubleValue)
                persistentKeys.insert(k)
            } else if let dict = v as? [String: Any] {
                if let y = dict["y"] as? NSNumber {
                    offsets[k] = max(0, y.doubleValue)
                }
                if let id = dict["anchor_id"] as? String, !id.isEmpty {
                    let delta = (dict["anchor_delta"] as? NSNumber)?.doubleValue ?? 0
                    anchors[k] = AnchorRecord(id: id, deltaY: delta)
                }
                persistentKeys.insert(k)
            }
        }
    }

    nonisolated static func makeFileURL(name: String) -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("Haven", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent(name)
    }

    nonisolated static func writeJSON(_ object: Any, to url: URL) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object)
        else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - 首页多榜单独立状态 + 本地快照持久化

/// 首页四个榜单（最新 / 热门 / 随机 / 收藏）各自持有独立的 `FeedStore`，
/// 切榜单时互不清空，并把已加载的列表、页码和随机种子持久化到磁盘，冷启动直接恢复。
@MainActor
final class HomeFeedsStore: ObservableObject {
    static let homeTabs: [Sorting] = [.dateAdded, .toplist, .random, .favorites]

    private var stores: [Sorting: FeedStore] = [:]
    /// 每个榜单的重置计数：当榜单因刷新或筛选变更重置时递增，通知对应滚动视图归零。
    @Published private(set) var resetTokens: [Sorting: Int] = [:]

    private var saveWorkItem: DispatchWorkItem?
    private let ioQueue = DispatchQueue(label: "com.haven.home-feeds.io", qos: .utility)
    private let fileURL: URL

    init() {
        self.fileURL = ScrollMemoryStore.makeFileURL(name: "home_feeds_v1.json")
        let saved = loadRawSnapshots()

        for tab in Self.homeTabs {
            let store = FeedStore()
            if let snap = saved[tab.rawValue] {
                store.restoreSnapshot(snap)
            }
            store.onStateChanged = { [weak self] in
                self?.scheduleSave()
            }
            store.onReset = { [weak self] in
                self?.markReset(for: tab)
            }
            stores[tab] = store
            resetTokens[tab] = 0
        }
    }

    func store(for sorting: Sorting) -> FeedStore {
        if let existing = stores[sorting] { return existing }
        let created = FeedStore()
        created.onStateChanged = { [weak self] in
            self?.scheduleSave()
        }
        created.onReset = { [weak self] in
            self?.markReset(for: sorting)
        }
        stores[sorting] = created
        resetTokens[sorting] = 0
        return created
    }

    func scrollKey(for sorting: Sorting) -> String {
        "home.\(sorting.rawValue)"
    }

    func resetToken(for sorting: Sorting) -> Int {
        resetTokens[sorting] ?? 0
    }

    /// 主动滚回顶部或刷新时调用，清零记录位置并通知桥接器停止恢复。
    func markReset(for sorting: Sorting) {
        resetTokens[sorting] = (resetTokens[sorting] ?? 0) + 1
        ScrollMemoryStore.shared.reset(for: scrollKey(for: sorting))
    }

    /// 退后台 / 失活时立即同步落盘。
    func flush() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        let payload = buildPayload()
        let url = fileURL
        ioQueue.sync {
            ScrollMemoryStore.writeJSON(payload, to: url)
        }
    }

    private func buildPayload() -> [String: Any] {
        var dict: [String: Any] = [:]
        for tab in Self.homeTabs {
            let anchorId = ScrollMemoryStore.shared.anchor(for: scrollKey(for: tab))?.id
            if let snap = stores[tab]?.exportSnapshot(maxItems: 600, anchorId: anchorId) {
                dict[tab.rawValue] = snap
            }
        }
        return dict
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let payload = self.buildPayload()
            let url = self.fileURL
            self.ioQueue.async {
                ScrollMemoryStore.writeJSON(payload, to: url)
            }
        }
        saveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func loadRawSnapshots() -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: fileURL),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        var out: [String: [String: Any]] = [:]
        for (k, v) in raw {
            if let snap = v as? [String: Any] {
                out[k] = snap
            }
        }
        return out
    }
}
