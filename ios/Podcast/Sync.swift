import Foundation

// 与网页端共用 WebDAV v2 格式。早期记录没有版本号，取消置顶和取消完播也必须同步。
struct ListeningRecord: Codable {
    var p: Double?
    var d: Double?
    var f: Int?
    var c: Double?
    var u: Double?
    var on: Int?
    var v: Int?
    var dv: String?

    var finished: Bool { f == 1 || ((d ?? 0) > 0 && (p ?? 0) >= (d ?? 0) * 0.98) }
    var rank: (Int, String) { (v ?? 0, dv ?? "") }
}

struct Speeds: Codable {
    var speed: Double
    var speeds: [Double]?
    var speedsRev: Int?
    static let standard = Speeds(speed: 2, speeds: [1.25, 1.5, 2, 3], speedsRev: 2)
}

struct SyncDocument: Codable {
    var v: Int? = 2
    var device: String? = "dev-" + UUID().uuidString.prefix(8).lowercased()
    var at: Double?
    var settingsAt: Double?
    var settingsV: Int?
    var settings: Speeds? = .standard
    var progress: [String: ListeningRecord] = [:]
    var pins: [String: ListeningRecord]? = [:]

    var playback: Speeds { settings ?? .standard }
    private var settingsRank: (Int, Double) { (settingsV ?? 0, settingsAt ?? 0) }
    private var tag: String { String((device ?? "").suffix(3)) }
    private var now: Double { (Date().timeIntervalSince1970 * 1000).rounded() }

    var maxVersion: Int {
        max(settingsV ?? 0, progress.values.lazy.compactMap(\.v).max() ?? 0,
            pins?.values.lazy.compactMap(\.v).max() ?? 0)
    }

    mutating func update(_ id: String, position: Double, duration: Double, finished: Bool, version: Int) {
        let completed = finished ? (progress[id]?.c ?? 0) : 0
        progress[id] = ListeningRecord(p: position, d: duration, f: finished ? 1 : 0,
                                       c: finished && completed == 0 ? now : completed,
                                       u: now, v: version, dv: tag)
    }

    mutating func pin(_ id: String, version: Int) {
        if pins == nil { pins = [:] }
        let value = ListeningRecord(u: now, on: pins?[id]?.on == 1 ? 0 : 1, v: version, dv: tag)
        pins?[id] = value
    }

    mutating func changeSpeed(_ speed: Double, presets: [Double]?, version: Int) {
        settings = Speeds(speed: speed, speeds: presets ?? playback.speeds, speedsRev: 2)
        settingsAt = now
        settingsV = version
    }

    struct Changes {
        var progress = false
        var completion = false
        var pins = false
        var settings = false
        var any: Bool { progress || pins || settings }
    }

    @discardableResult
    mutating func merge(_ remote: SyncDocument) -> Changes {
        var changes = Changes()
        for (id, item) in remote.progress where item.rank > (progress[id]?.rank ?? (-1, "")) {
            let old = progress[id]
            if (old?.finished ?? false) != item.finished || old?.c != item.c { changes.completion = true }
            changes.progress = true
            progress[id] = item
        }
        if pins == nil { pins = [:] }
        for (id, pin) in remote.pins ?? [:] where pin.rank > (pins?[id]?.rank ?? (-1, "")) {
            changes.pins = true
            pins?[id] = pin
        }
        if remote.settingsRank > settingsRank, let value = remote.settings, (0.5...4).contains(value.speed) {
            var presets = playback.speeds
            if (value.speedsRev ?? 1) >= 2, let list = value.speeds, !list.isEmpty,
               list.count <= 12, list.allSatisfy({ (0.5...4).contains($0) }) {
                presets = list
            }
            settings = Speeds(speed: value.speed, speeds: presets, speedsRev: 2)
            settingsAt = remote.settingsAt
            settingsV = remote.settingsV
            changes.settings = true
        }
        return changes
    }
}

enum Server {
    static let base: URL = {
        #if targetEnvironment(simulator)
        if let testURL = ProcessInfo.processInfo.environment["PODCAST_TEST_SERVER"] {
            return URL(string: testURL)!
        }
        #endif
        return URL(string: Bundle.main.object(forInfoDictionaryKey: "PodcastServerURL") as! String)!
    }()

    static func data(_ path: String, body: Data? = nil, method: String = "GET", timeout: Double = 15) async throws -> Data {
        guard let url = URL(string: path, relativeTo: base) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if method == "POST" { request.setValue("manage", forHTTPHeaderField: "X-Podcast-Action") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    struct File: Decodable {
        let name: String
        let mtime: String
        let size: Int
        var stamp: String { "\(mtime)-\(size)" }
    }

    // 每个客户端只写自己的文件。按批读取，先合并最新的设备，单个文件失败时下次再试。
    static func pull(seen: [String: String], device: String,
                     apply: @MainActor @escaping (SyncDocument, Int, [String: String]) -> Void) async throws {
        let list = try JSONDecoder().decode([File].self, from: await data("sync/"))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let files = list.filter {
            $0.name.range(of: #"^dev-[a-z0-9]+\.json$"#, options: .regularExpression) != nil &&
            $0.name != device + ".json" && seen[$0.name] != $0.stamp
        }.map { ($0, formatter.date(from: $0.mtime) ?? Date.distantPast) }.sorted { $0.1 > $1.1 }
        var failed = false
        for start in stride(from: 0, to: files.count, by: 6) {
            try Task.checkCancellation()
            var merged = SyncDocument()
            var stamps: [String: String] = [:]
            await withTaskGroup(of: (File, SyncDocument?).self) { group in
                for (file, _) in files[start...].prefix(6) {
                    group.addTask {
                        let doc = try? JSONDecoder().decode(SyncDocument.self, from: await data("sync/" + file.name))
                        return (file, doc)
                    }
                }
                for await (file, doc) in group {
                    guard let doc else { failed = true; continue }
                    merged.merge(doc)
                    stamps[file.name] = file.stamp
                }
            }
            if !stamps.isEmpty { await apply(merged, merged.maxVersion, stamps) }
        }
        if failed { throw URLError(.cannotParseResponse) }
    }

    static func push(_ document: SyncDocument) async throws {
        guard let device = document.device else { return }
        #if targetEnvironment(simulator)
        // 模拟器预览真实订阅时不写入个人进度。
        guard ProcessInfo.processInfo.environment["PODCAST_TEST_SERVER"] != nil else { return }
        #endif
        var copy = document
        copy.at = (Date().timeIntervalSince1970 * 1000).rounded()
        _ = try await data("sync/\(device).json", body: JSONEncoder().encode(copy), method: "PUT")
    }
}
