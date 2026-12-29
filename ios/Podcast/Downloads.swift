import AVFoundation
import Combine
import Network

struct Download: Codable, Identifiable {
    var episode: Episode
    let token: UUID
    let created: Date
    var bytes: Int64 = 0
    var error: String?
    var failedHTTPStatus: Int?
    // 旧版任务缺少来源标记，自动恢复时按最保守的网络策略处理。
    var automatic: Bool?
    var pinned: Bool?
    var attempt: Int?
    var retryAt: Date?
    var serverRetryAt: Date?
    // 后台任务仍在使用旧地址时，保留订阅刚提供的新地址，跨进程重启也能在失败后恢复。
    private(set) var pendingSource: Episode?
    // 仅在等待重试时保留 URLSession 的断点描述。音频片段本身由系统管理。
    var resumeData: Data?
    private static let maxResumeDataBytes = 256 * 1024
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

    var request: URLRequest {
        var request = URLRequest(url: episode.remote(pinned: pinned ?? false),
                                 cachePolicy: .reloadIgnoringLocalCacheData)
        request.allowsCellularAccess = automatic == false
        request.allowsExpensiveNetworkAccess = automatic == false
        request.allowsConstrainedNetworkAccess = automatic == false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    // 续传任务使用系统保存的旧请求，不能改写它的网络限制。地址或限制变化就重新请求。
    func acceptsResumeRequest(_ original: URLRequest?) -> Bool {
        guard let original, original.httpMethod == "GET" else { return false }
        let current = request
        return original.url == current.url
            && original.allowsCellularAccess == current.allowsCellularAccess
            && original.allowsExpensiveNetworkAccess == current.allowsExpensiveNetworkAccess
            && original.allowsConstrainedNetworkAccess == current.allowsConstrainedNetworkAccess
    }

    func task(in session: URLSession, resuming data: Data?) -> URLSessionDownloadTask {
        if let data, (1...Self.maxResumeDataBytes).contains(data.count) {
            let task = session.downloadTask(withResumeData: data)
            if acceptsResumeRequest(task.originalRequest) { return task }
            task.cancel()
        }
        return session.downloadTask(with: request)
    }

    var quickRetryDelay: TimeInterval? {
        switch attempt ?? 0 {
        case 0: return 3
        case 1: return 15
        case 2: return 60
        default: return nil
        }
    }

    mutating func clearFailure() {
        error = nil
        failedHTTPStatus = nil
        retryAt = nil
        serverRetryAt = nil
        resumeData = nil
        pendingSource = nil
    }

    mutating func recordFailure(_ reason: String, transient: Bool, status: Int? = nil,
                                retryAfter: Date? = nil, resumeData: Data? = nil, now: Date = Date()) {
        let replacement = pendingSource
        clearFailure()
        bytes = 0
        error = reason
        failedHTTPStatus = status
        serverRetryAt = retryAfter
        if transient {
            retryAt = max(now.addingTimeInterval(quickRetryDelay ?? 300), retryAfter ?? .distantPast)
            if let resumeData, (1...Self.maxResumeDataBytes).contains(resumeData.count) { self.resumeData = resumeData }
        }
        if let replacement { _ = refreshSource(replacement) }
    }

    // 签名地址过期后不反复请求旧链接。订阅给出新地址时才允许这些失败任务恢复。
    mutating func refreshSource(_ replacement: Episode) -> Bool {
        guard !ready, replacement.id == id, replacement.isPlayable else { return false }
        let addressChanged = replacement.url != episode.url
        if addressChanged, error == nil, !waitingToRetry {
            guard replacement != pendingSource else { return false }
            pendingSource = replacement
            return true
        }
        guard replacement != episode || pendingSource != nil else { return false }
        if !waitingToRetry, error != nil {
            let addressErrors = [401, 403, 404, 410]
            // 旧版没有单独保存 HTTP 状态码。
            let status = failedHTTPStatus ?? addressErrors.first { error == "下载失败（HTTP \($0)）" }
            guard addressChanged, let status, addressErrors.contains(status) else { return false }
            retryAt = serverRetryAt ?? .distantPast
        }
        // 同地址的时长修正也要用于音频校验，不影响原有断点和退避时间。
        episode = replacement
        pendingSource = nil
        if addressChanged { resumeData = nil }
        return true
    }

    func canRetry(immediately: Bool, now: Date = Date()) -> Bool {
        guard !ready, let retryAt, (serverRetryAt ?? .distantPast) <= now else { return false }
        return immediately || retryAt <= now
    }

    func retryRestriction(for replacement: Download, now: Date = Date()) -> Date? {
        guard let serverRetryAt, serverRetryAt > now, request.url == replacement.request.url else { return nil }
        return serverRetryAt
    }

    func save() throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("info.json"), options: .atomic)
    }
}

// 旧版本或恢复备份后，同一单集可能留有多个下载目录。启动时只选取一个，不主动删除。
struct DuplicateDownloads {
    private var others = [String: Set<UUID>]()

    mutating func preferred(_ old: Download, _ candidate: Download) -> Download {
        let keepOld = old.ready != candidate.ready ? old.ready : old.created >= candidate.created
        let other = keepOld ? candidate : old
        others[other.id, default: []].insert(other.token)
        return keepOld ? old : candidate
    }

    mutating func removeCopies(of item: Download, in root: URL) throws {
        guard let tokens = others[item.id] else { return }
        let decoder = JSONDecoder()
        for token in tokens where token != item.token {
            let folder = root.appendingPathComponent(token.uuidString, isDirectory: true)
            let info = folder.appendingPathComponent("info.json")
            guard FileManager.default.fileExists(atPath: info.path) else { continue }
            // 删除前重新核对，跳过链接、损坏的记录和已不属于该单集的目录。
            let flags = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard flags.isDirectory == true, flags.isSymbolicLink == false,
                  let copy = try? decoder.decode(Download.self, from: Data(contentsOf: info)),
                  copy.id == item.id, copy.token == token else { continue }
            try FileManager.default.removeItem(at: folder)
        }
        others[item.id] = nil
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
    private var duplicates = DuplicateDownloads()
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
    private let monitor = NWPathMonitor()
    @Published private var path: NWPath?
    private var restored = false
    private var pendingEpisodes: [String: Episode] = [:]
    private var pendingImmediateRetry = false
    private var lastWarmup = Date.distantPast
    private var completion: (() -> Void)?
    private var delivered = false
    private let files = FileManager.default
    private nonisolated static let transientCodes: [URLError.Code] = [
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
            // 冷启动时先构建索引，再一次性发布，避免逐个修改 @Published 反复复制大字典。
            let folders = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [])
            var loaded = [String: Download](minimumCapacity: folders.count)
            let decoder = JSONDecoder()
            for folder in folders {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
                      var item = try? decoder.decode(Download.self, from: data),
                      folder.lastPathComponent == item.token.uuidString, item.bytes >= 0 else { continue }
                if item.ready {
                    item.clearFailure()
                    if fileSize(item.file) != item.bytes {
                        item.recordFailure("文件缺失，请重新下载", transient: false)
                    }
                } else if item.error == "下载失败（HTTP 206）", item.retryAt == nil {
                    // 旧版把后台续传当成永久失败，包括已滑出「最新 N 集」的任务。
                    item.retryAt = Date()
                    try? item.save()
                } else if item.automatic == nil, let reason = item.error, Self.legacyInterruption(reason) {
                    item.automatic = true
                    item.retryAt = Date()
                    try? item.save()
                }
                if let old = loaded[item.id] { item = duplicates.preferred(old, item) }
                loaded[item.id] = item
            }
            for item in loaded.values { index(item) }
            items = loaded
        } catch { message = "无法读取下载目录，\(error.localizedDescription)" }

        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { [weak self] in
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
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for case let task as URLSessionDownloadTask in existing {
                    // 列出任务到回到主线程之间，任务可能已完成或被取消，不能再占住下载记录。
                    guard task.state == .running || task.state == .suspended else { continue }
                    guard let item = self.match(task, active: true) else { task.cancel(); continue }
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
                self.retryPending(episodes: self.pendingEpisodes, immediately: self.pendingImmediateRetry)
                self.pendingEpisodes = [:]
                self.pendingImmediateRetry = false
            }
        }
    }

    private func index(_ item: Download) {
        total += item.bytes
        if item.ready { readyCount += 1 }
        else { episodeByTask[item.taskID] = item.id }
    }

    private func unindex(_ item: Download) {
        total -= item.bytes
        if item.ready { readyCount -= 1 }
        else { episodeByTask[item.taskID] = nil }
    }

    private func store(_ item: Download) {
        if let old = items[item.id] { unindex(old) }
        index(item)
        cachedSections = nil
        items[item.id] = item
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
            if let deadline = item.serverRetryAt, deadline > Date() { return "服务器繁忙，稍后重试" }
            return item.quickRetryDelay != nil ? "下载中断，将自动重试" : "下载中断，联网或刷新后重试"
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
        let item = Download(episode: episode, token: UUID(), created: Date(), automatic: automatic, pinned: pinned)
        var resumeData: Data?
        if let old = items[episode.id] {
            guard old.error != nil, !automatic, !validating.contains(old.token) else { return }
            if let deadline = old.retryRestriction(for: item) {
                if message == nil {
                    message = "服务器繁忙，请在\(deadline.formatted(date: .abbreviated, time: .standard))后重试"
                }
                return
            }
            if old.episode.url == episode.url { resumeData = old.resumeData }
            remove(old)
            guard items[episode.id] == nil else { return }
        }
        enqueue(item, resuming: resumeData)
    }

    private func enqueue(_ item: Download, resuming data: Data? = nil) {
        do {
            try files.createDirectory(at: item.folder, withIntermediateDirectories: true)
            try item.save()
        } catch {
            if items[item.id] == nil { try? files.removeItem(at: item.folder) }
            message = "无法保存下载任务，\(error.localizedDescription)"
            return
        }
        store(item)
        let task = item.task(in: session, resuming: data)
        task.taskDescription = item.taskID
        task.priority = item.automatic == false ? URLSessionTask.defaultPriority : URLSessionTask.lowPriority
        tasks[item.token] = task
        task.resume()
    }

    func remove(_ item: Download) {
        _ = remove([item])
    }

    // 菜单打开期间任务可能完成或被替换。批量操作只发布一次，返回实际删除的最新记录。
    func remove(_ snapshots: [Download]) -> [Download] {
        var remaining = items
        var transfers = progress.values
        var removed = [Download]()
        var failure: String?
        for snapshot in snapshots {
            guard let item = remaining[snapshot.id], item.token == snapshot.token else { continue }
            do {
                try duplicates.removeCopies(of: item, in: Self.root)
                if files.fileExists(atPath: item.folder.path) { try files.removeItem(at: item.folder) }
                retries.removeValue(forKey: item.token)?.cancel()
                tasks.removeValue(forKey: item.token)?.cancel()
                remaining[item.id] = nil
                transfers[item.id] = nil
                removed.append(item)
            } catch { failure = "无法删除下载，\(error.localizedDescription)" }
        }
        if !removed.isEmpty {
            for item in removed { unindex(item) }
            cachedSections = nil
            items = remaining
            if transfers.count != progress.values.count { progress.values = transfers }
        }
        if let failure { message = failure }
        return removed
    }

    private func fileSize(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let bytes = values.fileSize else { return 0 }
        return Int64(bytes)
    }

    // 目录在自动重试间保持不变，后台任务标识按尝试次数区分。
    private func match(_ task: URLSessionTask, active: Bool = false) -> Download? {
        guard let id = task.taskDescription, let key = episodeByTask[id],
              var item = items[key], item.taskID == id, !item.ready else { return nil }
        // 后台会话恢复时，系统仍在传输的任务优先于磁盘上的旧错误。
        if active && item.waitingToRetry {
            retries.removeValue(forKey: item.token)?.cancel()
            item.clearFailure()
            store(item)
            try? item.save()
        }
        return item.error == nil ? item : nil
    }

    private func fail(_ item: Download, _ reason: String, transient: Bool = false, status: Int? = nil,
                      retryAfter: Date? = nil, resumeData: Data? = nil) {
        guard var failed = items[item.id], failed.taskID == item.taskID else { return }
        failed.recordFailure(reason, transient: transient, status: status, retryAfter: retryAfter, resumeData: resumeData)
        try? files.removeItem(at: item.file)
        try? failed.save()
        store(failed)
        progress.values[item.id] = nil
        tasks[item.token] = nil
        if failed.canRetry(immediately: false) { retry(failed) }
        else if failed.waitingToRetry { scheduleRetry(failed) }
    }

    private func scheduleRetry(_ item: Download) {
        guard let date = item.retryAt, item.quickRetryDelay != nil else { return }
        retries[item.token]?.cancel()
        retries[item.token] = Task { [weak self] in
            // Retry-After 可长于本地退避时间，分段等待避免超大日期转换为纳秒时溢出。
            while date > Date() {
                let delay = min(86400, max(0, date.timeIntervalSinceNow))
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.retry(item)
        }
    }

    // 快速重试耗尽后只随网络恢复、前台唤醒或成功刷新再次尝试。
    func retryPending(episodes: [String: Episode] = [:], immediately: Bool = false) {
        guard restored else {
            // 冷启动时订阅刷新可能先于后台任务清单返回，保留最新的媒体地址。
            if !episodes.isEmpty { pendingEpisodes = episodes }
            pendingImmediateRetry = pendingImmediateRetry || immediately
            return
        }
        for var item in items.values where !item.ready {
            if validating.contains(item.token), item.waitingToRetry { continue }
            if let episode = episodes[item.id], item.refreshSource(episode) {
                store(item)
                try? item.save()
            }
            if item.canRetry(immediately: immediately) { retry(item) }
            else if item.waitingToRetry, retries[item.token] == nil { scheduleRetry(item) }
        }
    }

    private func retry(_ failed: Download) {
        guard restored, !validating.contains(failed.token),
              var item = items[failed.id], item.taskID == failed.taskID, item.waitingToRetry else { return }
        retries.removeValue(forKey: item.token)?.cancel()
        let resumeData = item.resumeData
        let attempt = item.attempt ?? 0
        item.attempt = (0..<Int.max).contains(attempt) ? attempt + 1 : 1
        item.clearFailure()
        let allowed = item.automatic == false || path.map {
            $0.status == .satisfied && !$0.isExpensive && !$0.isConstrained && !$0.usesInterfaceType(.cellular)
        } == true
        if allowed && Date().timeIntervalSince(lastWarmup) >= 3 {
            lastWarmup = Date()
            warmPodcastRoute()
        }
        enqueue(item, resuming: resumeData)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard expected > 0, let item = match(downloadTask, active: true) else { return }
        let value = min(1, Double(written) / Double(expected))
        if value - (progress.values[item.id] ?? -1) >= 0.01 { progress.values[item.id] = value }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset offset: Int64,
                    expectedTotalBytes expected: Int64) {
        guard let item = match(downloadTask, active: true) else { return }
        progress.values[item.id] = expected > 0 ? min(1, Double(max(0, offset)) / Double(expected)) : nil
    }

    // 后台续传的 Content-Length 可能只计最后一段，临时文件则应包含整份音频。
    private nonisolated static func completeRange(_ header: String?, fileSize: Int64) -> Bool {
        guard fileSize > 0, let header else { return false }
        let fields = header.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return false }
        func number(_ field: Substring) -> Int64? {
            guard field.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(field)
        }
        let parts = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, number(parts[1]) == fileSize else { return false }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = number(bounds[0]), let end = number(bounds[1]) else { return false }
        return start >= 0 && start <= end && end == fileSize - 1
    }

    private nonisolated static func retryDate(_ header: String?, now: Date) -> Date? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = Int64(value) {
            return min(.distantFuture, now.addingTimeInterval(TimeInterval(seconds)))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }

    nonisolated static func transferFailure(_ response: HTTPURLResponse?, expected: Int64, size: Int64,
                                            now: Date = Date()) -> (reason: String, transient: Bool, retryAfter: Date?)? {
        let status = response?.statusCode ?? 0
        let range = response?.value(forHTTPHeaderField: "Content-Range")
        switch status {
        case 200 where range == nil:
            guard size > 0, expected <= 0 || size == expected else {
                return ("服务器未返回完整音频", expected > size || size == 0, nil)
            }
        case 200, 206:
            // 反代可能把 206 改成 200，分段的 Content-Length 不能代表完整文件大小。
            guard Self.completeRange(range, fileSize: size) else {
                return ("服务器未返回完整音频", true, nil)
            }
        default:
            // 416 表示旧断点已失效。HTTP 失败不会留下续传数据，下一次会完整下载。
            let transient = [408, 416, 429].contains(status) || (500...599).contains(status)
            // 403 等地址失效错误收到新地址后才能重试，届时仍需遵守服务端等待时间。
            let date = retryDate(response?.value(forHTTPHeaderField: "Retry-After"), now: now)
            return ("下载失败（HTTP \(status)）", transient, date)
        }
        return nil
    }

    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let item = match(task, active: true), !validating.contains(item.token) else { return }
        let response = task.response as? HTTPURLResponse
        if let failure = Self.transferFailure(response, expected: task.countOfBytesExpectedToReceive,
                                              size: fileSize(location)) {
            fail(item, failure.reason, transient: failure.transient,
                 status: response?.statusCode, retryAfter: failure.retryAfter)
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
                guard var ready = items[item.id], ready.taskID == item.taskID else { return }
                guard !tracks.isEmpty, duration.isFinite, duration > 0,
                      duration >= ready.episode.duration * 0.9 else {
                    fail(item, "音频损坏或时长不完整")
                    return
                }
                ready.bytes = fileSize(item.file)
                guard ready.bytes > 0 else { fail(item, "文件缺失，请重新下载"); return }
                ready.clearFailure()
                // 保留已经验证的音频。旧任务记录仍在，下次启动会重新检查该文件。
                do { try ready.save() }
                catch { message = "无法保存下载记录，\(error.localizedDescription)" }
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

    nonisolated static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        if error.code == .cancelled,
           let reason = error.userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int {
            return reason == NSURLErrorCancelledReasonInsufficientSystemResources
                || reason == NSURLErrorCancelledReasonUserForceQuitApplication
        }
        return transientCodes.contains(error.code)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let item = match(task), !validating.contains(item.token) else { return }
        let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        fail(item, error.localizedDescription, transient: Self.isTransient(error), resumeData: resumeData)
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
