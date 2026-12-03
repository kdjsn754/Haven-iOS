import Foundation
import Combine

// MARK: - 下载记录

/// 一条下载记录：存整张壁纸的快照 + 保存时间。
///
/// 存快照而不是只存 id，是为了让「下载记录」在离线、或者接口 404（壁纸被作者删除）
/// 的情况下也能显示缩略图与信息；点开详情再由详情页去拉最新数据。
struct DownloadRecord: Identifiable, Hashable {
    let wallpaper: Wallpaper
    let savedAt: TimeInterval

    var id: String { wallpaper.id }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    var dateLabel: String {
        Self.formatter.string(from: Date(timeIntervalSince1970: savedAt))
    }
}

/// 下载记录仓库：最新的排在最前面，同 id 重复下载只更新时间并置顶。
final class DownloadHistoryStore: ObservableObject {
    @Published private(set) var items: [DownloadRecord] = []

    private let key = "download_history"
    private let defaults = UserDefaults.standard
    /// 上限：再老的记录意义不大，也能挡住 UserDefaults 无限膨胀。
    private let limit = 300

    init() {
        load()
    }

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }

    /// 下载成功后调用。
    func record(_ wallpaper: Wallpaper) {
        items.removeAll { $0.id == wallpaper.id }
        items.insert(
            DownloadRecord(wallpaper: wallpaper, savedAt: Date().timeIntervalSince1970),
            at: 0
        )
        if items.count > limit {
            items.removeLast(items.count - limit)
        }
        persist()
    }

    func remove(_ id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    func clear() {
        items = []
        persist()
    }

    // MARK: 持久化

    private func load() {
        guard let raw = defaults.string(forKey: key),
              let data = raw.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else { return }
        items = array.compactMap { Self.record(from: $0) }
    }

    private static func record(from json: [String: Any]) -> DownloadRecord? {
        guard let wallpaper = Wallpaper(json: json) else { return nil }
        let stamp: TimeInterval
        if let value = json["saved_at"] as? Double {
            stamp = value
        } else if let value = json["saved_at"] as? NSNumber {
            stamp = value.doubleValue
        } else {
            stamp = 0
        }
        return DownloadRecord(wallpaper: wallpaper, savedAt: stamp)
    }

    private func persist() {
        let array: [[String: Any]] = items.map { record in
            var dict = record.wallpaper.jsonObject
            dict["saved_at"] = record.savedAt
            return dict
        }
        guard let data = try? JSONSerialization.data(withJSONObject: array),
              let text = String(data: data, encoding: .utf8)
        else { return }
        defaults.set(text, forKey: key)
    }
}
