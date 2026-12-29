import UIKit
import ImageIO
import CryptoKit

// 阅读与播客共用磁盘预算。调用方只写入已验证的图片，键中的订阅地址不落盘。
actor CoverDiskCache {
    static let shared = CoverDiskCache()
    static let maxFileSize = 8 * 1024 * 1024
    private let directory: URL
    private let maxAge: TimeInterval
    private let capacity: Int
    private var writeBudget = 0

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CoverImages", isDirectory: true),
         maxAge: TimeInterval = 7 * 24 * 3600, capacity: Int = 128 * 1024 * 1024) {
        self.directory = directory
        self.maxAge = maxAge
        self.capacity = capacity
    }

    private func file(for key: String) -> URL {
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    func data(for key: String) -> Data? {
        guard !Task.isCancelled else { return nil }
        let url = file(for: key)
        guard let attributes = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
        guard let date = attributes.contentModificationDate, date.timeIntervalSinceNow > -maxAge,
              let size = attributes.fileSize, (1...Self.maxFileSize).contains(size) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return try? Data(contentsOf: url)
    }

    func store(_ data: Data, for key: String) {
        guard !Task.isCancelled, (1...Self.maxFileSize).contains(data.count) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if writeBudget < data.count { try trim() }
            guard writeBudget >= data.count else { return }
            try data.write(to: file(for: key), options: .atomic)
            writeBudget -= data.count
        } catch {
            // 缓存不可用时仍允许正常显示本次解码结果。
        }
    }

    // 首次写入或预算耗尽时才扫描。清到容量的 7/8，预留下一批写入空间。
    private func trim() throws {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let cutoff = Date().addingTimeInterval(-maxAge)
        var used = 0
        var entries: [(url: URL, date: Date, size: Int)] = []
        for url in files {
            guard let info = try? url.resourceValues(forKeys: keys), let date = info.contentModificationDate,
                  let size = info.fileSize, (1...Self.maxFileSize).contains(size), date > cutoff else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            used += size
            entries.append((url, date, size))
        }
        let target = capacity * 7 / 8
        if used > target {
            for entry in entries.sorted(by: { $0.date < $1.date }) {
                try FileManager.default.removeItem(at: entry.url)
                used -= entry.size
                if used <= target { break }
            }
        }
        writeBudget = capacity - used
    }
}

// 同一封面只执行一次下载与解码。失去最后一个可见行时才取消，快速切页可复用在途任务。
@MainActor
final class CoverRequests<Key: Hashable & Sendable, Value: Sendable> {
    private struct Request {
        let task: Task<Value?, Never>
        var subscribers = 0
    }
    private var requests: [Key: Request] = [:]
    private let grace: UInt64

    init(graceMilliseconds: UInt64 = 0) {
        grace = graceMilliseconds * 1_000_000
    }

    func load(_ key: Key, operation: @escaping @Sendable () async -> Value?) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let task = requests[key]?.task ?? Task.detached(priority: .utility, operation: operation)
        requests[key, default: Request(task: task)].subscribers += 1
        return await withTaskCancellationHandler {
            let result = await task.value
            if requests[key]?.task == task { requests[key] = nil }
            return Task.isCancelled ? nil : result
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, requests[key]?.task == task else { return }
                requests[key]?.subscribers -= 1
                guard requests[key]?.subscribers == 0 else { return }
                if grace > 0 { try? await Task.sleep(nanoseconds: grace) }
                guard requests[key]?.task == task, requests[key]?.subscribers == 0 else { return }
                requests[key] = nil
                task.cancel()
            }
        }
    }
}

enum CoverResponse {
    // 与单文件磁盘缓存上限相同，分块或解压后过大的正文也及时停止下载。
    static func fetch(_ request: URLRequest, session: URLSession) async -> (data: Data, cacheable: Bool)? {
        let limit = CoverDiskCache.maxFileSize
        guard !Task.isCancelled, let (bytes, response) = try? await session.bytes(for: request) else { return nil }
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.isCompleteDocument,
              http.expectedContentLength <= limit,
              let data = try? await bytes.read(upTo: limit), !data.isEmpty, !Task.isCancelled else { return nil }
        return (data, http.allowsCaching)
    }
}

// 列表、播放器前景与背景、锁屏共同订阅同一张解码后的封面。
// 主线程只管理订阅和同步内存命中，下载与 ImageIO 解码均在后台执行。
@MainActor
enum PodcastArtwork {
    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    private struct Artwork: Sendable {
        let image: UIImage
        let cacheable: Bool
    }
    private static let requests = CoverRequests<URL, Artwork>()

    static func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    static func image(for url: URL) async -> UIImage? {
        guard !Task.isCancelled, url.hasWebAddress else { return nil }
        if let image = cached(url) { return image }
        guard let result = await requests.load(url, operation: { await download(url) }) else { return nil }
        if result.cacheable, let pixels = result.image.cgImage {
            cache.setObject(result.image, forKey: url as NSURL, cost: pixels.bytesPerRow * pixels.height)
        }
        return result.image
    }

    private nonisolated static func download(_ url: URL) async -> Artwork? {
        let key = "podcast:" + url.absoluteString
        if let data = await CoverDiskCache.shared.data(for: key), !Task.isCancelled, let image = decode(data) {
            return Artwork(image: image, cacheable: true)
        }
        guard !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.networkServiceType = .background
        guard let (data, cacheable) = await CoverResponse.fetch(request, session: .shared),
              let image = decode(data) else { return nil }
        if cacheable { await CoverDiskCache.shared.store(data, for: key) }
        return Artwork(image: image, cacheable: cacheable)
    }

    nonisolated static func decode(_ data: Data) -> UIImage? {
        CoverThumbnail.decode(data, maxEdge: 1024)
    }
}

private enum CoverThumbnail {
    // 先检查尺寸，避免异常大图的全尺寸解码。尺寸按原图判断，输出只保留所需分辨率。
    static func decode(_ data: Data, maxEdge: Int, accept: (Double, Double) -> Bool = { _, _ in true }) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 1, height > 1, width <= 32 * 1024 * 1024 / height,
              accept(Double(width), Double(height)) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: pixels)
    }
}

// 选图结果按文章保存，避免不同文章用同一张装饰图开头时串图。站点图标按 URL 共享。
struct ReaderImage: Hashable {
    let url: URL
    var articleID: String?
    var key: String { "reader:" + (articleID ?? "icon") + "\n" + url.absoluteString }
    @MainActor var cached: UIImage? { Self.images.object(forKey: key as NSString) }

    @MainActor private static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 240
        return cache
    }()
    @MainActor private static let misses: NSCache<NSString, NSDate> = {
        let cache = NSCache<NSString, NSDate>()
        cache.countLimit = 256
        return cache
    }()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
    @MainActor private static let loading = CoverRequests<String, UIImage>(graceMilliseconds: 250)

    @MainActor func load(html: String? = nil) async -> UIImage? {
        if let cached { return cached }
        let id = key
        if let retry = Self.misses.object(forKey: id as NSString), retry.timeIntervalSinceNow > 0 { return nil }
        return await Self.loading.load(id) { await fetch(html: html) }
    }

    private func fetch(html: String?) async -> UIImage? {
        let id = key
        if let data = await CoverDiskCache.shared.data(for: id),
           let image = CoverThumbnail.decode(data, maxEdge: 240) {
            await remember(image)
            return image
        }
        guard !Task.isCancelled else { return nil }
        let candidates = ReaderBody.coverCandidates(preferred: url, html: html)
        for candidate in candidates {
            guard !Task.isCancelled else { return nil }
            guard let (image, cacheable) = await download(candidate) else { continue }
            if cacheable {
                await remember(image)
                // 只存缩略图，不在沙盒里重复保存原始大图。
                if let data = image.pngData() { await CoverDiskCache.shared.store(data, for: id) }
            }
            return image
        }
        guard !Task.isCancelled else { return nil }
        await MainActor.run { Self.misses.setObject(NSDate(timeIntervalSinceNow: 60), forKey: id as NSString) }
        return nil
    }

    @MainActor private func remember(_ image: UIImage) {
        guard let pixels = image.cgImage else { return }
        Self.images.setObject(image, forKey: key as NSString, cost: pixels.bytesPerRow * pixels.height)
    }

    private func download(_ url: URL) async -> (UIImage, Bool)? {
        guard ReaderSource.webURL(url.absoluteString) != nil else { return nil }
        let request = URLRequest(url: url, timeoutInterval: 15)
        guard let (data, cacheable) = await CoverResponse.fetch(request, session: Self.session) else { return nil }
        let image = CoverThumbnail.decode(data, maxEdge: 240) { width, height in
            if articleID != nil { return ReaderBody.isCoverSize(width: width, height: height) }
            return min(width, height) >= 16 && max(width, height) <= 3 * min(width, height)
        }
        return image.map { ($0, cacheable) }
    }
}
