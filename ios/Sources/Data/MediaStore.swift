import Foundation
import Photos
import UIKit

// MARK: - 图片缓存（内存 + 磁盘 LRU 自动清理）

final class ImageCache {
    static let shared = ImageCache()

    private let memory = NSCache<NSString, UIImage>()
    private let dir: URL
    private let ioQueue = DispatchQueue(label: "com.haven.image-cache.io", qos: .utility)
    private let session: URLSession
    private let inflightLock = NSLock()
    private var inflight: [String: Task<UIImage?, Never>] = [:]

    /// 磁盘缓存上限（MB），默认 300 MB；超出时按最久未访问（LRU）只清理旧文件，降到 80% 即停。
    private var maxDiskBytes: Int64 = 300 * 1024 * 1024
    /// 超过 14 天未访问的旧缓存文件也会在自动维护时优先清理。
    private let maxAgeSeconds: TimeInterval = 14 * 24 * 3600
    /// 累计写入一定次数后触发一次后台巡检，避免长时间刷图把磁盘撑大。
    private var writesSinceTrim = 0
    private var isTrimming = false

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("HavenImages", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        memory.countLimit = 240

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 40
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = true
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg)
    }

    /// 更新磁盘缓存上限（MB），并按需在后台清理超出上限的最旧文件。
    func setLimitMB(_ mb: Int, trimNow: Bool = false) {
        let clamped = max(100, mb)
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.maxDiskBytes = Int64(clamped) * 1024 * 1024
            if trimNow {
                self.performTrimLocked()
            }
        }
    }

    /// 触发一次后台 LRU 清理（只清旧文件，绝不全清；不影响下载记录与收藏）。
    func trimInBackground(completion: (() -> Void)? = nil) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.performTrimLocked()
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    private func fileURL(_ key: String) -> URL {
        var hash: UInt64 = 1469598103934665603
        for byte in key.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1099511628211
        }
        return dir.appendingPathComponent(String(hash, radix: 16))
    }

    func cached(_ url: String) -> UIImage? {
        if let image = memory.object(forKey: url as NSString) { return image }
        let file = fileURL(url)
        guard let data = try? Data(contentsOf: file), let image = UIImage(data: data) else { return nil }
        memory.setObject(image, forKey: url as NSString)
        touchAccessDate(file)
        return image
    }

    func load(_ url: String, fallback: String? = nil) async -> UIImage? {
        if let primary = await loadSingle(url) { return primary }
        if let fallback, !fallback.isEmpty, fallback != url {
            return await loadSingle(fallback)
        }
        return nil
    }

    private func loadSingle(_ url: String) async -> UIImage? {
        if let cached = cached(url) { return cached }
        guard !url.isEmpty, URL(string: url) != nil else { return nil }

        // 请求去重：同一张图已在下载时直接复用进行中的 Task
        let task: Task<UIImage?, Never> = {
            inflightLock.lock()
            defer { inflightLock.unlock() }
            if let existing = inflight[url] {
                return existing
            }
            let created = Task<UIImage?, Never> { [weak self] in
                guard let self else { return nil }
                defer {
                    self.inflightLock.lock()
                    self.inflight.removeValue(forKey: url)
                    self.inflightLock.unlock()
                }
                return await self.fetchWithRetry(url)
            }
            inflight[url] = created
            return created
        }()

        return await task.value
    }

    private func fetchWithRetry(_ url: String) async -> UIImage? {
        guard let link = URL(string: url) else { return nil }
        let delays: [UInt64] = [0, 600_000_000, 1_500_000_000]

        for (attempt, delay) in delays.enumerated() {
            if Task.isCancelled { return nil }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
                if Task.isCancelled { return nil }
            }

            var request = URLRequest(url: link)
            request.setValue("Haven/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 15

            do {
                let (data, response) = try await session.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 200
                if code == 404 || code == 410 {
                    // 资源明确不存在，不必重试
                    return nil
                }
                guard (200..<300).contains(code), !data.isEmpty, let image = UIImage(data: data) else {
                    continue
                }
                memory.setObject(image, forKey: url as NSString)
                let file = fileURL(url)
                ioQueue.async { [weak self] in
                    guard let self else { return }
                    try? data.write(to: file, options: .atomic)
                    self.writesSinceTrim += 1
                    if self.writesSinceTrim >= 40 {
                        self.writesSinceTrim = 0
                        self.performTrimLocked()
                    }
                }
                return image
            } catch {
                if attempt == delays.count - 1 { return nil }
            }
        }
        return nil
    }

    func clear() {
        memory.removeAllObjects()
        ioQueue.sync {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            writesSinceTrim = 0
        }
    }

    /// 缓存占用的粗略大小（MB），只用于设置页展示。
    func diskSizeMB() -> Double {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = files.reduce(Int64(0)) { partial, item in
            let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return partial + Int64(size)
        }
        return Double(total) / 1024.0 / 1024.0
    }

    // MARK: - 内部 LRU 维护

    /// 轻量刷新文件修改时间作为最近访问时间（距上次超过 1 小时才写，避免高频 IO）。
    private func touchAccessDate(_ file: URL) {
        ioQueue.async {
            let now = Date()
            if let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
               let modified = values.contentModificationDate,
               now.timeIntervalSince(modified) < 3600 {
                return
            }
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
    }

    /// 仅在 `ioQueue` 上执行：
    /// 1. 先清理超过 14 天未访问的极旧缓存；
    /// 2. 若总占用仍高于上限，按最旧优先逐个删除，直到降至上限的 80% 即停手。
    private func performTrimLocked() {
        guard !isTrimming else { return }
        isTrimming = true
        defer { isTrimming = false }

        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)) else { return }

        struct Entry {
            let url: URL
            let size: Int64
            let date: Date
        }

        let now = Date()
        let cutoff = now.addingTimeInterval(-maxAgeSeconds)
        var entries: [Entry] = []
        entries.reserveCapacity(urls.count)
        var totalBytes: Int64 = 0

        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { continue }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? .distantPast

            if date < cutoff {
                try? fm.removeItem(at: url)
                continue
            }
            entries.append(Entry(url: url, size: size, date: date))
            totalBytes += size
        }

        let limit = maxDiskBytes
        guard totalBytes > limit else { return }

        // 降到上限的 80% 即停止，保留近期热图且留出 20% 缓冲带
        let targetBytes = Int64(Double(limit) * 0.8)
        entries.sort { $0.date < $1.date }

        for entry in entries {
            guard totalBytes > targetBytes else { break }
            try? fm.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }
}

// MARK: - 下载 / 相册

enum MediaError: LocalizedError {
    case denied
    case download
    case save
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .denied: return "没有相册写入权限，请到 设置 › Haven 里打开"
        case .download: return "图片下载失败，请检查网络后重试"
        case .save: return "写入相册失败"
        case .invalidURL: return "图片地址无效"
        }
    }
}

final class MediaStore {
    static let shared = MediaStore()
    private let albumTitle = "Haven"

    /// 下载原图 → 写入「照片」的 Haven 相簿。
    func saveToAlbum(_ wallpaper: Wallpaper) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { throw MediaError.denied }
        guard let link = URL(string: wallpaper.path) else { throw MediaError.invalidURL }

        var request = URLRequest(url: link)
        request.setValue("Haven/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 45
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !data.isEmpty,
              ((response as? HTTPURLResponse)?.statusCode ?? 200) < 400
        else { throw MediaError.download }

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("haven_\(wallpaper.id).\(wallpaper.pathExtension)")
        do {
            try data.write(to: fileURL)
        } catch {
            throw MediaError.save
        }

        let album = try await ensureAlbum()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let creation = PHAssetCreationRequest.forAsset()
                creation.addResource(with: .photo, fileURL: fileURL, options: nil)
                if let album, let placeholder = creation.placeholderForCreatedAsset {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw MediaError.save
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func ensureAlbum() async throws -> PHAssetCollection? {
        if let existing = fetchAlbum() { return existing }
        var placeholder: PHObjectPlaceholder?
        try await PHPhotoLibrary.shared().performChanges {
            let creation = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: self.albumTitle)
            placeholder = creation.placeholderForCreatedAssetCollection
        }
        guard let localId = placeholder?.localIdentifier else { return nil }
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [localId], options: nil).firstObject
    }

    private func fetchAlbum() -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", albumTitle)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: options).firstObject
    }
}
