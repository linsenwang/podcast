import AVFoundation
import Combine
import Network

struct Download: Codable, Identifiable {
    var episode: Episode
    let token: UUID
    let created: Date
    var bytes: Int64 = 0
    var error: String?
    // 旧版任务缺少来源标记，自动恢复时按最保守的网络策略处理。
    var automatic: Bool?
    var pinned: Bool?
    var attempt: Int?
    var retryAt: Date?
    var waitingToRetry: Bool { !ready && retryAt != nil }
    var taskID: String { token.uuidString + (attempt.map { "-\($0)" } ?? "") }
    var id: String { episode.id }
    var ready: Bool { bytes > 0 }
    var folder: URL { Downloads.root.appendingPathComponent(token.uuidString, isDirectory: true) }
    var file: URL {
        let ext = episode.url.pathExtension.lowercased()
        return folder.appendingPathComponent("audio").appendingPathExtension(
            ["mp3", "mp4", "m4a", "aac", "wav", "aiff", "caf"].contains(ext) ? ext : "mp3")
    }
    func save() throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("info.json"), options: .atomic)
    }
}

// 传输百分比只通知正在显示进度的控件。
@MainActor
final class DownloadProgress: ObservableObject {
    @Published fileprivate(set) var values: [String: Double] = [:]
}

@MainActor
final class Downloads: NSObject, ObservableObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared = Downloads()
    nonisolated static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Offline", isDirectory: true)

    @Published private(set) var items: [String: Download] = [:]
    let progress = DownloadProgress()
    private var episodeByTask: [String: String] = [:]
    private(set) var total: Int64 = 0
    private(set) var readyCount = 0
    private var cachedSections: (ready: [Download], other: [Download])?
    @Published var message: String?
    var onReady: ((String) -> Void)?
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var validating: Set<UUID> = []
    private var retries: [UUID: Task<Void, Never>] = [:]
    private let delays: [TimeInterval] = [3, 15, 60]
    private let monitor = NWPathMonitor()
    @Published private var path: NWPath?
    private var restored = false
    private var lastWarmup = Date.distantPast
    private var completion: (() -> Void)?
    private var delivered = false
    private let files = FileManager.default
    private static let transientCodes: [URLError.Code] = [
        .notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotFindHost,
        .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
        .callIsActive, .backgroundSessionWasDisconnected
    ]

    // 旧版只保存了本地化的错误描述，URLSession 的文案和 URLError(code) 并不总是相同。
    private static func legacyInterruption(_ reason: String) -> Bool {
        if transientCodes.contains(where: { reason.contains("NSURLErrorDomain") && reason.contains(String($0.rawValue)) }) {
            return true
        }
        let messages = [
            "下载中断", "服务器未返回完整音频", "连接到服务器", "连接服务器", "网络连接", "互联网的连接", "连接失败",
            "主机名", "请求超时", "could not connect to the server", "network connection was lost",
            "appears to be offline", "request timed out", "specified hostname"
        ]
        return messages.contains { reason.localizedCaseInsensitiveContains($0) }
    }

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "com.yangqian.podcast.offline")
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForResource = 86400
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private override init() {
        super.init()
        var root = Self.root
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
            for folder in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
                      var item = try? JSONDecoder().decode(Download.self, from: data),
                      folder.lastPathComponent == item.token.uuidString else { continue }
                if item.ready, fileSize(item.file) != item.bytes {
                    item.bytes = 0
                    item.error = "文件缺失，请重新下载"
                } else if item.ready {
                    item.error = nil
                    item.retryAt = nil
                } else if item.error == "下载失败（HTTP 206）", item.retryAt == nil {
                    // 旧版把后台续传当成永久失败，包括已滑出「最新 N 集」的任务。
                    item.retryAt = Date()
                    try? item.save()
                } else if item.automatic == nil, let reason = item.error, Self.legacyInterruption(reason) {
                    item.automatic = true
                    item.retryAt = Date()
                    try? item.save()
                }
                store(item)
            }
        } catch { message = "无法读取下载目录，\(error.localizedDescription)" }

        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                let wasOffline = self.path.map { $0.status != .satisfied } ?? false
                let wasLimited = self.path.map { $0.isExpensive || $0.isConstrained } ?? false
                self.path = path
                if path.status == .satisfied && (wasOffline || (wasLimited && !path.isExpensive && !path.isConstrained)) {
                    self.retryPending(immediately: true)
                }
            }
        }
        monitor.start(queue: .global(qos: .utility))
        session.getAllTasks { [weak self] existing in
            DispatchQueue.main.async {
                guard let self else { return }
                for case let task as URLSessionDownloadTask in existing {
                    guard let item = self.match(task, active: task.state == .running || task.state == .suspended)
                    else { task.cancel(); continue }
                    self.tasks[item.token] = task
                    if task.state == .suspended { task.resume() }
                }
                self.restored = true
                for item in self.items.values where !item.ready && self.tasks[item.token] == nil {
                    guard item.error == nil || item.waitingToRetry else { continue }
                    if self.files.fileExists(atPath: item.file.path) { self.validate(item) }
                    else if item.waitingToRetry { self.scheduleRetry(item) }
                    else { self.fail(item, "下载中断", transient: true) }
                }
                self.retryPending()
            }
        }
    }

    private func store(_ item: Download?, removing id: String? = nil) {
        guard let key = item?.id ?? id else { return }
        if let old = items[key] {
            episodeByTask[old.taskID] = nil
            total -= old.bytes
            if old.ready { readyCount -= 1 }
        }
        if let item {
            total += item.bytes
            if item.ready { readyCount += 1 }
            else { episodeByTask[item.taskID] = key }
        }
        cachedSections = nil
        items[key] = item
    }

    var sections: (ready: [Download], other: [Download]) {
        if let cachedSections { return cachedSections }
        var ready = [Download](), other = [Download]()
        for item in items.values.sorted(by: { $0.created > $1.created }) {
            if item.ready { ready.append(item) } else { other.append(item) }
        }
        cachedSections = (ready, other)
        return (ready, other)
    }

    func statusText(_ item: Download) -> String {
        if item.ready { return "已下载" }
        if validating.contains(item.token) { return "正在检查音频…" }
        if item.waitingToRetry {
            if let path, path.status != .satisfied { return "等待网络恢复" }
            return (item.attempt ?? 0) < delays.count ? "下载中断，将自动重试" : "下载中断，联网或刷新后重试"
        }
        if let error = item.error { return error }
        if let fraction = progress.values[item.id] { return "正在下载 \(Int(fraction * 100))%" }
        if let path, path.status != .satisfied { return "等待网络恢复" }
        if let path, item.automatic != false && (path.isExpensive || path.isConstrained) {
            return "等待可用的无线局域网"
        }
        return "等待下载"
    }

    func localURL(_ id: String) -> URL? {
        guard let item = items[id], item.ready else { return nil }
        guard fileSize(item.file) == item.bytes else {
            fail(item, "文件缺失，请重新下载")
            return nil
        }
        return item.file
    }

    func start(_ episode: Episode, pinned: Bool, automatic: Bool = false) {
        guard episode.isPlayable else { return }
        if let old = items[episode.id] {
            guard old.error != nil, !automatic else { return }
            remove(old)
            guard items[episode.id] == nil else { return }
        }
        let item = Download(episode: episode, token: UUID(), created: Date(), automatic: automatic, pinned: pinned)
        enqueue(item)
    }

    private func enqueue(_ item: Download) {
        do {
            try files.createDirectory(at: item.folder, withIntermediateDirectories: true)
            try item.save()
        } catch {
            if items[item.id] == nil { try? files.removeItem(at: item.folder) }
            message = "无法保存下载任务，\(error.localizedDescription)"
            return
        }
        store(item)
        let automatic = item.automatic ?? true
        var request = URLRequest(url: item.episode.remote(pinned: item.pinned ?? false),
                                 cachePolicy: .reloadIgnoringLocalCacheData)
        request.allowsCellularAccess = !automatic
        request.allowsExpensiveNetworkAccess = !automatic
        request.allowsConstrainedNetworkAccess = !automatic
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.downloadTask(with: request)
        task.taskDescription = item.taskID
        task.priority = automatic ? URLSessionTask.lowPriority : URLSessionTask.defaultPriority
        tasks[item.token] = task
        task.resume()
    }

    func remove(_ item: Download) {
        guard items[item.id]?.token == item.token else { return }
        do {
            if files.fileExists(atPath: item.folder.path) { try files.removeItem(at: item.folder) }
            retries.removeValue(forKey: item.token)?.cancel()
            tasks.removeValue(forKey: item.token)?.cancel()
            store(nil, removing: item.id)
            progress.values[item.id] = nil
        } catch { message = "无法删除下载，\(error.localizedDescription)" }
    }

    private func fileSize(_ url: URL) -> Int64 {
        (try? files.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    // 目录在自动重试间保持不变，后台任务标识按尝试次数区分。
    private func match(_ task: URLSessionTask, active: Bool = false) -> Download? {
        guard let id = task.taskDescription, let key = episodeByTask[id],
              var item = items[key], item.taskID == id, !item.ready else { return nil }
        // 后台会话恢复时，系统仍在传输的任务优先于磁盘上的旧错误。
        if active && item.waitingToRetry {
            retries.removeValue(forKey: item.token)?.cancel()
            item.retryAt = nil
            item.error = nil
            store(item)
            try? item.save()
        }
        return item.error == nil ? item : nil
    }

    private func fail(_ item: Download, _ reason: String, transient: Bool = false) {
        guard items[item.id]?.taskID == item.taskID else { return }
        var failed = item
        failed.bytes = 0
        failed.error = reason
        let index = item.attempt ?? 0
        failed.retryAt = transient ? Date(timeIntervalSinceNow: index < delays.count ? delays[index] : 300) : nil
        try? files.removeItem(at: item.file)
        try? failed.save()
        store(failed)
        progress.values[item.id] = nil
        tasks[item.token] = nil
        if transient { scheduleRetry(failed) }
    }

    private func scheduleRetry(_ item: Download) {
        guard let date = item.retryAt, (item.attempt ?? 0) < delays.count else { return }
        retries[item.token]?.cancel()
        retries[item.token] = Task { [weak self] in
            let delay = min(60, max(0, date.timeIntervalSinceNow))
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            self?.retry(item)
        }
    }

    // 快速重试耗尽后只随网络恢复、前台唤醒或成功刷新再次尝试。
    func retryPending(episodes: [String: Episode] = [:], immediately: Bool = false) {
        guard restored else { return }
        for var item in items.values where item.waitingToRetry && !validating.contains(item.token) {
            if let episode = episodes[item.id],
               episode.url != item.episode.url {
                item.episode = episode
                store(item)
                try? item.save()
            }
            if let deadline = item.retryAt, immediately || deadline <= Date() { retry(item) }
        }
    }

    private func retry(_ failed: Download) {
        guard var item = items[failed.id], item.taskID == failed.taskID, item.waitingToRetry else { return }
        retries.removeValue(forKey: item.token)?.cancel()
        item.attempt = (item.attempt ?? 0) + 1
        item.retryAt = nil
        item.error = nil
        if Date().timeIntervalSince(lastWarmup) >= 3 {
            lastWarmup = Date()
            warmPodcastRoute()
        }
        enqueue(item)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard expected > 0, let item = match(downloadTask, active: true) else { return }
        let value = min(1, Double(written) / Double(expected))
        if value - (progress.values[item.id] ?? -1) >= 0.01 { progress.values[item.id] = value }
    }

    // 后台续传的 Content-Length 可能只计最后一段，临时文件则应包含整份音频。
    private static func completeRange(_ header: String?, fileSize: Int64) -> Bool {
        guard fileSize > 0, let header else { return false }
        let fields = header.split(separator: " ", maxSplits: 1)
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return false }
        let parts = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Int64(parts[1]) == fileSize else { return false }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else { return false }
        return start >= 0 && start <= end && end == fileSize - 1
    }

    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let item = match(task, active: true) else { return }
        let expected = task.countOfBytesExpectedToReceive
        let size = fileSize(location)
        let response = task.response as? HTTPURLResponse
        let status = response?.statusCode ?? 0
        switch status {
        case 200:
            guard size > 0, expected <= 0 || size == expected else {
                fail(item, "服务器未返回完整音频", transient: expected > size)
                return
            }
        case 206:
            guard Self.completeRange(response?.value(forHTTPHeaderField: "Content-Range"), fileSize: size) else {
                fail(item, "服务器未返回完整音频", transient: true)
                return
            }
        default:
            fail(item, "下载失败（HTTP \(status)）", transient: [408, 429].contains(status) || (500...599).contains(status))
            return
        }
        do {
            try files.moveItem(at: location, to: item.file)
            validate(item)
        } catch { fail(item, error.localizedDescription) }
    }

    private func validate(_ item: Download) {
        guard validating.insert(item.token).inserted else { return }
        progress.values[item.id] = nil
        Task {
            defer {
                validating.remove(item.token)
                finishEvents()
            }
            let asset = AVURLAsset(url: item.file)
            do {
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                let duration = try await asset.load(.duration).seconds
                guard items[item.id]?.taskID == item.taskID else { return }
                guard !tracks.isEmpty, duration.isFinite, duration > 0,
                      duration >= item.episode.duration * 0.9 else {
                    fail(item, "音频损坏或时长不完整")
                    return
                }
                var ready = item
                ready.bytes = fileSize(item.file)
                guard ready.bytes > 0 else { fail(item, "文件缺失，请重新下载"); return }
                ready.error = nil
                ready.retryAt = nil
                try ready.save()
                store(ready)
                tasks[item.token] = nil
                progress.values[item.id] = nil
                onReady?(item.id)
            } catch {
                fail(item, (error as NSError).domain == AVFoundationErrorDomain
                     ? "无法读取音频，请重新下载" : error.localizedDescription)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let item = match(task), !validating.contains(item.token) else { return }
        let transient = (error as? URLError).map { Self.transientCodes.contains($0.code) } ?? false
        fail(item, error.localizedDescription, transient: transient)
    }

    func handleEvents(_ handler: @escaping () -> Void) {
        completion = handler
        finishEvents()
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        delivered = true
        finishEvents()
    }

    private func finishEvents() {
        guard delivered, validating.isEmpty, let handler = completion else { return }
        completion = nil
        delivered = false
        handler()
    }
}
