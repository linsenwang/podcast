import Foundation
import Combine
import Security

struct ReaderArticle: Codable, Identifiable, Equatable {
    let feedURL: URL
    let guid: String
    let title: String
    let text: String
    let link: URL?
    let date: Date?
    // nil 标记旧版纯文本缓存，下一次同步时补取富文本。
    var html: String?
    var thumbnail: URL?
    var hasVideo: Bool?
    // nil 表示旧缓存尚未读取作者，空数组表示来源未署名。
    var authors: [String]?
    var isRead = false
    var isStarred = false
    var received = Date()

    var id: String { feedURL.absoluteString + "\n" + guid }
    var sortDate: Date { date ?? received }
}

struct ReaderFeed: Codable, Identifiable, Equatable {
    let url: URL
    var title: String
    var articles: [ReaderArticle]
    var fileID = UUID()
    var remoteID: String?
    var folder: String?
    var sourceURL: URL?
    var iconURL: URL?
    var id: URL { url }
    var unreadCount: Int { articles.lazy.filter { !$0.isRead }.count }

    // 按平台域名或订阅路由识别，普通媒体的编辑署名不拆成单独的时间线。
    func timelineAuthor(for article: ReaderArticle) -> String? {
        guard let name = article.authors?.first, !name.isEmpty else { return nil }
        let address = sourceURL ?? url
        let domains = ["mp.weixin.qq.com", "bilibili.com", "b23.tv"]
        for host in [article.link?.host, address.host].compactMap({ $0?.lowercased() }) {
            if domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return name }
        }
        let routes: Set<String> = ["wechat", "weixin", "wewe-rss", "bilibili", "wechat2rss"]
        if address.pathComponents.contains(where: { routes.contains($0.lowercased()) }) { return name }
        return nil
    }

    func articles(by author: String?) -> [ReaderArticle] {
        guard let author else { return articles }
        return articles.filter { $0.authors?.contains(author) == true }
    }

    // 更新时只替换内容，保留阅读状态，也保留已从源中滚出的旧文章。
    mutating func merge(_ update: ReaderFeed) {
        title = update.title
        iconURL = update.iconURL ?? iconURL
        var previous = Dictionary(uniqueKeysWithValues: articles.map { ($0.guid, $0) })
        var items = update.articles
        for index in items.indices {
            guard let old = previous.removeValue(forKey: items[index].guid) else { continue }
            items[index].isRead = old.isRead
            items[index].isStarred = old.isStarred
            items[index].received = old.received
        }
        items.append(contentsOf: previous.values)
        items.sort { $0.sortDate > $1.sortDate }
        articles = Array(items.prefix(200)) + items.dropFirst(200).filter(\.isStarred)
    }
}

// 每个源单独写入。串行执行可以避免先前的刷新覆盖随后的星标或取消订阅。
private final class ReaderFiles {
    private let queue = DispatchQueue(label: "Podcast.ReaderFiles", qos: .utility)
    private let directory: URL
    var namespace: String { directory.lastPathComponent }

    init() {
        var folder = "Reader"
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["PODCAST_TEST_SERVER"] != nil {
            folder = "ReaderTest-\(Server.base.port ?? 0)"
        }
        #endif
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folder, isDirectory: true)
    }

    func load() async throws -> [ReaderFeed] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [directory] in
                continuation.resume(with: Result {
                    let files = FileManager.default
                    try files.createDirectory(at: directory, withIntermediateDirectories: true)
                    let urls = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    return try urls.filter { $0.pathExtension == "json" }.map {
                        try JSONDecoder().decode(ReaderFeed.self, from: Data(contentsOf: $0))
                    }
                })
            }
        }
    }

    // 在通知 iOS 后台任务结束之前，先等串行队列上的原子写入完成。
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    func save(_ feed: ReaderFeed, deleting: Bool = false, onError: @escaping () -> Void) {
        let url = directory.appendingPathComponent(feed.fileID.uuidString).appendingPathExtension("json")
        queue.async {
            do {
                if deleting { try FileManager.default.removeItem(at: url) }
                else { try JSONEncoder().encode(feed).write(to: url, options: .atomic) }
            } catch { DispatchQueue.main.async { onError() } }
        }
    }
}

struct FreshChange: Codable, Equatable {
    let guid: String
    var read: Bool?
    var starred: Bool?

    func apply(to item: inout ReaderArticle) {
        if let read { item.isRead = read }
        if let starred { item.isStarred = starred }
    }
}

// 只保存 FreshRSS 登录会话。API 密码不写入应用包、偏好设置或磁盘缓存。
private enum FreshSession {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.yangqian.podcast.FreshRSS",
        kSecAttrAccount as String: "yangqian@aliyun.taild6a905.ts.net"
    ]

    static func load() throws -> String? {
        #if DEBUG && !targetEnvironment(simulator)
        // 通过已配对的 Mac 首次配置，成功写入设备钥匙串后移除交接文件。
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreshRSS.session")
        if FileManager.default.fileExists(atPath: file.path) {
            let value = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("yangqian/"), !value.contains(where: \.isWhitespace) else {
                throw ReaderError.keychain
            }
            try save(value)
            try FileManager.default.removeItem(at: file)
            return value
        }
        #endif
        var request = query
        request[kSecReturnData as String] = true
        request[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item = result as? [String: Any],
              let data = item[kSecValueData as String] as? Data,
              let value = String(data: data, encoding: .utf8) else { throw ReaderError.keychain }
        // 只迁移本应用的会话令牌，重启后首次解锁才允许锁屏同步，且不跨设备迁移。
        if item[kSecAttrAccessible as String] as? String != kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String {
            try save(value)
        }
        return value
    }

    static func save(_ value: String?) throws {
        guard let value else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ReaderError.keychain }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ReaderError.keychain }
    }
}

private enum ReaderError: LocalizedError {
    case duplicate, unavailable, keychain
    var errorDescription: String? {
        switch self {
        case .duplicate: return "已经订阅过这个地址。"
        case .unavailable: return "暂时无法添加订阅，请稍后重试。"
        case .keychain: return "无法访问 FreshRSS 登录信息，请解锁设备后重试。"
        }
    }
}

@MainActor
final class ReaderStore: ObservableObject {
    @Published private(set) var feeds: [ReaderFeed] = []
    @Published private(set) var busy = false
    @Published private(set) var connected = false
    @Published var notice: String?
    @Published var showLocal = false {
        didSet {
            UserDefaults.standard.set(showLocal, forKey: files.namespace + ".showLocal")
            rebuild()
        }
    }
    let username = "yangqian"
    let endpoint = URL(string: "https://aliyun.taild6a905.ts.net:8443/api/greader.php")!
    private(set) var articles: [ReaderArticle] = []
    private var local: [ReaderFeed] = []
    private var remote: [ReaderFeed] = []
    private let files = ReaderFiles()
    private var loaded = false
    private var lastRefresh = Date.distantPast
    private var client: FreshRSS?
    private var sending: Task<Void, Never>?
    private var pending: [String: FreshChange] = [:]
    private var pendingKey: String { files.namespace + ".freshChanges" }

    nonisolated static var backgroundEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "Reader.backgroundRefresh") }
        set { UserDefaults.standard.set(newValue, forKey: "Reader.backgroundRefresh") }
    }

    func refreshInBackground() async -> Bool {
        guard !Task.isCancelled else { return false }
        await open(force: true)
        await files.flush()
        return loaded && !busy && notice == nil && !Task.isCancelled
    }

    func open(force: Bool = false) async {
        guard !busy else { return }
        if !loaded {
            busy = true
            defer { busy = false }
            do {
                let saved = try await files.load()
                local = saved.filter { $0.remoteID == nil }
                if files.namespace == "Reader", let auth = try FreshSession.load() {
                    client = FreshRSS(endpoint: endpoint, auth: auth)
                    connected = true
                    remote = saved.filter { $0.remoteID != nil }
                    if let data = UserDefaults.standard.data(forKey: pendingKey) {
                        pending = try JSONDecoder().decode([String: FreshChange].self, from: data)
                        applyPending()
                    }
                }
                showLocal = UserDefaults.standard.bool(forKey: files.namespace + ".showLocal")
                loaded = true
            } catch {
                notice = error.localizedDescription
                return
            }
        }
        if !Task.isCancelled && (force || Date().timeIntervalSince(lastRefresh) > 900 || !pending.isEmpty) { await refresh() }
    }

    private func rebuild() {
        if files.namespace == "Reader" {
            let enabled = connected || (showLocal && !local.isEmpty)
            if Self.backgroundEnabled != enabled { Self.backgroundEnabled = enabled }
        }
        feeds = (remote + (showLocal ? local : [])).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        articles = feeds.flatMap(\.articles).sorted {
            $0.sortDate == $1.sortDate ? $0.id < $1.id : $0.sortDate > $1.sortDate
        }
    }

    private func persist(_ feed: ReaderFeed, deleting: Bool = false) {
        files.save(feed, deleting: deleting) { [weak self] in
            self?.notice = "本机订阅保存失败，请检查可用空间。"
        }
    }

    func login(password: String) async throws {
        guard loaded, !busy else { throw ReaderError.unavailable }
        busy = true
        defer { busy = false }
        let auth = try await FreshRSS.login(endpoint: endpoint, username: username, password: password)
        try FreshSession.save(auth)
        client = FreshRSS(endpoint: endpoint, auth: auth)
        connected = true
        rebuild()
        Task { await self.refresh() }
    }

    func logout() {
        guard !busy else { return }
        do { try FreshSession.save(nil) }
        catch { notice = error.localizedDescription; return }
        client = nil
        connected = false
        sending?.cancel()
        sending = nil
        pending.removeAll()
        UserDefaults.standard.removeObject(forKey: pendingKey)
        for feed in remote { persist(feed, deleting: true) }
        remote = []
        rebuild()
        notice = nil
    }

    func add(_ input: String) async throws {
        let url = try ReaderSource.address(input)
        guard loaded, !busy else { throw ReaderError.unavailable }
        guard !local.contains(where: { $0.url == url }) else { throw ReaderError.duplicate }
        busy = true
        defer { busy = false }
        let result = try await ReaderSource.fetch(url, discover: true)
        guard !local.contains(where: { $0.url == result.url }) else { throw ReaderError.duplicate }
        var feed = ReaderFeed(url: result.url, title: result.title, articles: [])
        feed.merge(result)
        local.append(feed)
        persist(feed)
        showLocal = true
        notice = nil
    }

    func remove(_ feed: ReaderFeed) {
        guard !busy, feed.remoteID == nil else { return }
        local.removeAll { $0.url == feed.url }
        persist(feed, deleting: true)
        rebuild()
        notice = nil
    }

    func importOPML(_ file: URL) async {
        guard loaded, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let urls = try await ReaderSource.importOPML(file)
            showLocal = true
            let existing = Set(local.map(\.url))
            let added = urls.filter { !existing.contains($0) }
            guard !added.isEmpty else { notice = "文件里的订阅已全部添加。"; return }
            // 先保存地址，网络不可用时也能在下一次刷新时补齐。
            for url in added {
                let feed = ReaderFeed(url: url, title: url.host ?? url.absoluteString, articles: [])
                local.append(feed)
                persist(feed)
            }
            rebuild()
            let failed = await update(added)
            notice = "已导入 \(added.count) 个订阅，跳过 \(urls.count - added.count) 个重复订阅。"
                + (failed == 0 ? "" : "其中 \(failed) 个待刷新。")
        } catch { notice = error.localizedDescription }
    }

    func refresh() async {
        guard loaded, !busy, connected || (showLocal && !local.isEmpty) else { return }
        busy = true
        defer { busy = false }
        var messages: [String] = []
        if let client {
            await sending?.value
            do {
                try await push(client)
                let refreshed = try await client.sync(cached: remote)
                try Task.checkCancellation()
                let previous = Dictionary(uniqueKeysWithValues: remote.map { ($0.fileID, $0) })
                let retained = Set(refreshed.map(\.fileID))
                for old in remote where !retained.contains(old.fileID) { persist(old, deleting: true) }
                remote = refreshed
                applyPending()
                for feed in remote where previous[feed.fileID] != feed { persist(feed) }
                rebuild()
                schedulePush()
            } catch {
                if Task.isCancelled { return }
                messages.append(error.localizedDescription)
            }
        }
        if showLocal && !Task.isCancelled {
            let failed = await update(local.map(\.url))
            if failed > 0 { messages.append("\(failed) 个本机订阅未能刷新，已保留缓存。") }
        }
        if !Task.isCancelled {
            if messages.isEmpty { lastRefresh = Date() }
            notice = messages.isEmpty ? nil : messages.joined(separator: "\n")
        }
    }

    // 分批限制并发，网络请求期间的已读和星标以合并时的本机状态为准。
    private func update(_ urls: [URL]) async -> Int {
        var failed = 0
        for start in stride(from: 0, to: urls.count, by: 6) {
            if Task.isCancelled { break }
            await withTaskGroup(of: ReaderFeed?.self) { group in
                for url in urls[start...].prefix(6) {
                    group.addTask { try? await ReaderSource.fetch(url, discover: false) }
                }
                for await result in group {
                    guard let result, let i = local.firstIndex(where: { $0.url == result.url }) else {
                        failed += 1
                        continue
                    }
                    local[i].merge(result)
                    persist(local[i])
                }
            }
            rebuild()
        }
        return failed
    }

    func toggleRead(_ article: ReaderArticle) { edit([article], read: !article.isRead) }
    func toggleStar(_ article: ReaderArticle) { edit([article], starred: !article.isStarred) }
    func markRead(_ items: [ReaderArticle]) { edit(items.filter { !$0.isRead }, read: true) }

    private func edit(_ items: [ReaderArticle], read: Bool? = nil, starred: Bool? = nil) {
        guard !items.isEmpty else { return }
        let groups = Dictionary(grouping: items, by: \.feedURL)
        for (url, selected) in groups {
            let isRemote = url.scheme == "freshrss"
            guard let index = (isRemote ? remote : local).firstIndex(where: { $0.url == url }) else { continue }
            var feed = isRemote ? remote[index] : local[index]
            let ids = Set(selected.map(\.guid))
            for j in feed.articles.indices where ids.contains(feed.articles[j].guid) {
                let guid = feed.articles[j].guid
                var change = FreshChange(guid: guid, read: read, starred: starred)
                if isRemote {
                    change.read = read ?? pending[guid]?.read
                    change.starred = starred ?? pending[guid]?.starred
                    pending[guid] = change
                }
                change.apply(to: &feed.articles[j])
            }
            if isRemote { remote[index] = feed } else { local[index] = feed }
            persist(feed)
        }
        rebuild()
        if !pending.isEmpty {
            savePending()
            if !busy { schedulePush() }
        }
    }

    // 同步过程中也允许阅读。先应用服务器快照，再覆盖请求发出后发生的本机操作。
    private func applyPending() {
        guard !pending.isEmpty else { return }
        for i in remote.indices {
            for j in remote[i].articles.indices {
                let guid = remote[i].articles[j].guid
                pending[guid]?.apply(to: &remote[i].articles[j])
            }
        }
    }

    private func savePending() {
        UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: pendingKey)
    }

    private func push(_ client: FreshRSS) async throws {
        guard !pending.isEmpty else { return }
        let sent = pending
        try await client.send(Array(sent.values))
        try Task.checkCancellation()
        for (id, change) in sent where pending[id] == change { pending.removeValue(forKey: id) }
        savePending()
    }

    private func schedulePush() {
        guard let client, !pending.isEmpty, sending == nil else { return }
        sending = Task {
            do {
                while !pending.isEmpty && !Task.isCancelled { try await push(client) }
            } catch {
                if !Task.isCancelled { notice = "更改已保存在本机，下次刷新时重试同步。" }
            }
            if !Task.isCancelled { sending = nil }
        }
    }
}
