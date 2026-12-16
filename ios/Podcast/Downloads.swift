import AVFoundation
import Combine

struct Download: Codable, Identifiable {
    let episode: Episode
    let token: UUID
    let created: Date
    var bytes: Int64 = 0
    var error: String?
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

@MainActor
final class Downloads: NSObject, ObservableObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared = Downloads()
    nonisolated static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Offline", isDirectory: true)

    @Published private(set) var items: [String: Download] = [:]
    @Published private(set) var progress: [String: Double] = [:]
    @Published var message: String?
    var onReady: ((String) -> Void)?
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var validating: Set<UUID> = []
    private var completion: (() -> Void)?
    private var delivered = false
    private let files = FileManager.default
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
                }
                items[item.id] = item
            }
        } catch { message = "无法读取下载目录，\(error.localizedDescription)" }

        session.getAllTasks { [weak self] existing in
            DispatchQueue.main.async {
                guard let self else { return }
                for case let task as URLSessionDownloadTask in existing {
                    guard let item = self.match(task) else { task.cancel(); continue }
                    self.tasks[item.token] = task
                }
                for item in self.items.values where !item.ready && item.error == nil && self.tasks[item.token] == nil {
                    if self.files.fileExists(atPath: item.file.path) { self.validate(item) }
                    else { self.fail(item, "下载中断，请重试") }
                }
            }
        }
    }

    var ordered: [Download] { items.values.sorted { $0.created > $1.created } }
    var total: Int64 { items.values.reduce(0) { $0 + $1.bytes } }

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
        let item = Download(episode: episode, token: UUID(), created: Date())
        do {
            try files.createDirectory(at: item.folder, withIntermediateDirectories: true)
            try item.save()
        } catch {
            try? files.removeItem(at: item.folder)
            message = "无法保存下载任务，\(error.localizedDescription)"
            return
        }
        items[item.id] = item
        var request = URLRequest(url: episode.remote(pinned: pinned))
        request.allowsCellularAccess = !automatic
        request.allowsExpensiveNetworkAccess = !automatic
        request.allowsConstrainedNetworkAccess = !automatic
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.downloadTask(with: request)
        task.taskDescription = item.token.uuidString
        task.priority = automatic ? URLSessionTask.lowPriority : URLSessionTask.defaultPriority
        tasks[item.token] = task
        task.resume()
    }

    func remove(_ item: Download) {
        guard items[item.id]?.token == item.token else { return }
        tasks.removeValue(forKey: item.token)?.cancel()
        do {
            if files.fileExists(atPath: item.folder.path) { try files.removeItem(at: item.folder) }
            items[item.id] = nil
            progress[item.id] = nil
        } catch { message = "无法删除下载，\(error.localizedDescription)" }
    }

    private func fileSize(_ url: URL) -> Int64 {
        (try? files.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    // 重试会分配新 token，旧任务的延迟回调不能覆盖新下载。
    private func match(_ task: URLSessionTask) -> Download? {
        items.values.first { $0.token.uuidString == task.taskDescription && !$0.ready && $0.error == nil }
    }

    private func fail(_ item: Download, _ reason: String) {
        guard items[item.id]?.token == item.token else { return }
        var failed = item
        failed.bytes = 0
        failed.error = reason
        try? files.removeItem(at: item.file)
        try? failed.save()
        items[item.id] = failed
        progress[item.id] = nil
        tasks[item.token] = nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard expected > 0, let item = match(downloadTask) else { return }
        let value = min(1, Double(written) / Double(expected))
        if value - (progress[item.id] ?? -1) >= 0.01 { progress[item.id] = value }
    }

    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let item = match(task) else { return }
        let expected = task.countOfBytesExpectedToReceive
        let size = fileSize(location)
        guard let response = task.response as? HTTPURLResponse, response.statusCode == 200,
              size > 0, expected <= 0 || size == expected else {
            fail(item, "服务器未返回完整音频")
            return
        }
        do {
            try files.moveItem(at: location, to: item.file)
            validate(item)
        } catch { fail(item, error.localizedDescription) }
    }

    private func validate(_ item: Download) {
        guard validating.insert(item.token).inserted else { return }
        Task {
            defer {
                validating.remove(item.token)
                finishEvents()
            }
            let asset = AVURLAsset(url: item.file)
            do {
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                let duration = try await asset.load(.duration).seconds
                guard items[item.id]?.token == item.token else { return }
                guard !tracks.isEmpty, duration.isFinite, duration > 0,
                      duration >= item.episode.duration * 0.9 else {
                    fail(item, "音频损坏或时长不完整")
                    return
                }
                var ready = item
                ready.bytes = fileSize(item.file)
                try ready.save()
                items[item.id] = ready
                tasks[item.token] = nil
                progress[item.id] = nil
                onReady?(item.id)
            } catch {
                fail(item, (error as NSError).domain == AVFoundationErrorDomain
                     ? "无法读取音频，请重新下载" : error.localizedDescription)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, let item = match(task) { fail(item, error.localizedDescription) }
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
