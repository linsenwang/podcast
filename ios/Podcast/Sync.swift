import Foundation

// 网页端用 JavaScript Number 保存逻辑时钟和时间，越界值无法可靠地递增或转换为秒数。
private let largestSharedInteger = 9_007_199_254_740_991

private func syncVersion(_ value: Int?) -> Int {
    guard let value else { return 0 }
    return (0..<largestSharedInteger).contains(value) ? value : -1
}

private func validTime(_ value: Double?) -> Bool {
    guard let value else { return true }
    return (0...Double(largestSharedInteger)).contains(value)
}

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

    var finished: Bool {
        if f == 1 { return true }
        guard let d, d > 0, let p else { return false }
        return p / d >= 0.98
    }
    var rank: (Int, String) { (syncVersion(v), dv ?? "") }
    var valid: Bool {
        rank.0 >= 0 && (f == nil || f == 0 || f == 1) && (on == nil || on == 0 || on == 1)
            && validTime(p) && validTime(d) && validTime(c) && validTime(u)
    }
    var validProgress: Bool { valid && (p != nil || f != nil) }
    var validPin: Bool { valid && on != nil }
}

struct Speeds: Codable {
    var speed: Double
    var speeds: [Double]?
    var speedsRev: Int?
    static let standard = Speeds(speed: 2, speeds: [1.25, 1.5, 2, 3], speedsRev: 2)

    var validPresets: Bool {
        guard let speeds else { return true } // 旧设备只记录当前倍速
        return (1...12).contains(speeds.count) && speeds.allSatisfy { (0.5...4).contains($0) }
    }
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
    private var settingsRank: (Int, Double) { (syncVersion(settingsV), settingsAt ?? 0) }
    private var tag: String { String((device ?? "").suffix(3)) }
    private var now: Double { (Date().timeIntervalSince1970 * 1000).rounded() }

    var maxVersion: Int {
        max(0, syncVersion(settingsV), progress.values.lazy.map { syncVersion($0.v) }.max() ?? 0,
            pins?.values.lazy.map { syncVersion($0.v) }.max() ?? 0)
    }

    // 只用于本机存储损坏时的第二次解码。某一条字段类型错误仍可恢复其他离线操作。
    private struct Salvaged<Value: Decodable>: Decodable {
        let value: Value?
        var damaged: Bool { value == nil }
        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }
    private struct PartialHistory: Decodable {
        let progress, pins: Salvaged<[String: Salvaged<ListeningRecord>]>?
        let settings: Salvaged<Speeds>?
        let settingsAt: Salvaged<Double>?
        let settingsV: Salvaged<Int>?
    }

    static func restoreLocal(_ data: Data?) -> (history: Self, intact: Bool) {
        guard let data else { return (Self(), false) }
        let decoder = JSONDecoder()
        var local: Self
        var intact = true
        if let history = try? decoder.decode(Self.self, from: data) {
            local = history
        } else if let saved = try? decoder.decode(PartialHistory.self, from: data) {
            // 时钟两项共同决定优先级。缺字段兼容旧版，类型损坏时保留可用的倍速但允许备份覆盖。
            let badClock = saved.settingsV?.damaged == true || saved.settingsAt?.damaged == true
            local = Self(settingsAt: badClock ? nil : saved.settingsAt?.value,
                         settingsV: badClock ? nil : saved.settingsV?.value,
                         settings: saved.settings?.value,
                         progress: saved.progress?.value?.compactMapValues(\.value) ?? [:],
                         pins: saved.pins?.value?.compactMapValues(\.value) ?? [:])
            intact = false
        } else {
            return (Self(), false)
        }
        for (id, record) in local.progress where !record.validProgress {
            local.progress[id] = nil
            intact = false
        }
        for (id, record) in local.pins ?? [:] where !record.validPin {
            local.pins?[id] = nil
            intact = false
        }
        let speeds = local.playback
        if !(0.5...4).contains(speeds.speed) || !speeds.validPresets || syncVersion(speeds.speedsRev ?? 1) < 1
            || syncVersion(local.settingsV) < 0 || !validTime(local.settingsAt)
            || (local.settings == nil && local.settingsRank > (0, 0)) {
            local.settings = .standard
            local.settingsV = nil
            local.settingsAt = nil
            intact = false
        }
        if local.device?.range(of: #"^dev-[a-z0-9]+\z"#, options: .regularExpression) == nil { intact = false }
        if !intact {
            // 旧设备文件留作恢复来源。即使离线时先有了新操作，也不会覆盖尚未读过的备份。
            local.device = Self().device
        }
        return (local, intact)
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

    static func nextVersion(after clock: Int) -> Int {
        clock >= largestSharedInteger - 1 ? largestSharedInteger - 1 : max(0, clock) + 1
    }

    @discardableResult
    mutating func merge(_ remote: SyncDocument) -> Changes {
        merge(remote, fallbackPresets: playback.speeds)
    }

    @discardableResult
    mutating func merge(_ remote: SyncDocument, fallbackPresets: [Double]?) -> Changes {
        var changes = Changes()
        for (id, item) in remote.progress {
            let old = progress[id]
            guard item.rank > (old?.rank ?? (-1, "")), item.validProgress else { continue }
            if (old?.finished ?? false) != item.finished || old?.c != item.c { changes.completion = true }
            changes.progress = true
            progress[id] = item
        }
        if pins == nil { pins = [:] }
        for (id, pin) in remote.pins ?? [:] {
            guard pin.rank > (pins?[id]?.rank ?? (-1, "")), pin.validPin else { continue }
            changes.pins = true
            pins?[id] = pin
        }
        if remote.settingsRank.0 >= 0, remote.settingsRank > settingsRank, validTime(remote.settingsAt),
           let value = remote.settings, (0.5...4).contains(value.speed) {
            var presets = fallbackPresets
            if syncVersion(value.speedsRev) >= 2, let list = value.speeds, value.validPresets {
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

// 高频播放书签的完整历史编码移出主线程。只有最新快照落盘后才能清掉播放器的恢复记录。
@MainActor
final class HistoryWriter {
    private let persist: (Data, Int?) -> Void
    private var pending: Task<Void, Never>?
    private(set) var pendingRevision: Int?

    init(persist: @escaping (Data, Int?) -> Void) {
        self.persist = persist
    }

    func save(_ history: SyncDocument, through revision: Int? = nil, deferred: Bool = false) {
        pending?.cancel()
        pending = nil
        if let revision { pendingRevision = revision }
        guard deferred else {
            if let data = try? JSONEncoder().encode(history) { finish(data) }
            return
        }
        pending = Task { [weak self] in
            guard let data = try? await Self.encode(history), !Task.isCancelled else { return }
            self?.finish(data)
        }
    }

    private nonisolated static func encode(_ history: SyncDocument) async throws -> Data {
        try Task.checkCancellation()
        return try JSONEncoder().encode(history)
    }

    private func finish(_ data: Data) {
        pending = nil
        let revision = pendingRevision
        pendingRevision = nil
        persist(data, revision)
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
        try await response(path, body: body, method: method, timeout: timeout).0
    }

    private static func response(_ path: String, body: Data? = nil, method: String = "GET",
                                 timeout: Double = 15) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: path, relativeTo: base) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if method == "POST" { request.setValue("manage", forHTTPHeaderField: "X-Podcast-Action") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              !http.isPartialDocument else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    struct File: Decodable {
        let name: String
        let mtime: String
        let size: Int?
        let type: String?
        var stamp: String { "\(mtime)-\(size ?? -1)" }
    }

    // 每个客户端只写自己的文件。分批下载，先推进时钟，最终一次性交付所有成功文件。
    // 较早写入的设备也可能记录了更高版本的撤销。不能用中间结果切集或移除手排。
    static func pull(seen: [String: String], device: String,
                     fetch: @escaping @Sendable (String) async throws -> (Data, HTTPURLResponse) = {
                         try await response($0)
                     },
                     observeVersion: @MainActor @Sendable (Int) -> Void = { _ in },
                     apply: @MainActor @Sendable @escaping (SyncDocument, Int, [String: String]) -> Void) async throws {
        let (data, listing) = try await fetch("sync/")
        guard listing.isCompleteDocument else { throw URLError(.badServerResponse) }
        let list = try JSONDecoder().decode([File].self, from: data)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        var files: [(file: File, date: Date)] = []
        for file in list {
            guard file.type == nil || file.type == "file",
                  file.name != device + ".json", seen[file.name] != file.stamp,
                  file.name.range(of: #"^dev-[a-z0-9]+\.json\z"#, options: .regularExpression) != nil else { continue }
            files.append((file, formatter.date(from: file.mtime) ?? .distantPast))
        }
        files.sort {
            $0.date == $1.date ? $0.file.name < $1.file.name : $0.date > $1.date
        }
        // nginx 的 mtime 只有秒精度。同秒改写且字节数相同的文件需在下轮再读一次。
        let listedAt = listing.value(forHTTPHeaderField: "Date").flatMap(formatter.date)
            ?? files.first?.date ?? .distantPast
        var failed = false
        var merged = SyncDocument()
        var stamps: [String: String] = [:]
        for start in stride(from: 0, to: files.count, by: 6) {
            try Task.checkCancellation()
            let batch = files[start...].prefix(6)
            // 并行取回，按目录顺序合并。相同版本、相同时间的记录不再取决于网络返回顺序。
            var documents = [String: SyncDocument]()
            await withTaskGroup(of: (String, SyncDocument?).self) { group in
                for (file, _) in batch {
                    group.addTask {
                        guard let (data, response) = try? await fetch("sync/" + file.name),
                              response.isCompleteDocument else { return (file.name, nil) }
                        return (file.name, try? JSONDecoder().decode(SyncDocument.self, from: data))
                    }
                }
                for await (name, doc) in group { documents[name] = doc }
            }
            for (file, modified) in batch {
                guard let doc = documents.removeValue(forKey: file.name) else { failed = true; continue }
                merged.merge(doc, fallbackPresets: nil)
                let stable = modified != .distantPast && modified.addingTimeInterval(1) <= listedAt
                stamps[file.name] = stable && (file.size ?? -1) >= 0 ? file.stamp : ""
            }
            try Task.checkCancellation()
            if start + batch.count < files.count { await observeVersion(merged.maxVersion) }
        }
        if !stamps.isEmpty { await apply(merged, merged.maxVersion, stamps) }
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
