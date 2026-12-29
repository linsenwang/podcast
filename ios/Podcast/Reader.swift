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
    // 无原文链接时，保留正文解析时的基址以便离线缓存重新打开相对链接。
    var contentBase: URL?
    var isRead = false
    var isStarred = false
    var received = Date()

    var id: String { feedURL.absoluteString + "\n" + guid }
    var sortDate: Date { date ?? received }

    static func homeWindow(endingAt now: Date = Date()) -> ClosedRange<Date> {
        now.addingTimeInterval(-86_400)...now
    }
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

    fileprivate var hasValidAddress: Bool {
        if let remoteID { return url == FreshRSS.feedURL(for: remoteID) }
        return ReaderSource.webURL(url.absoluteString) != nil
    }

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
        var previous = Dictionary(articles.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var items = update.articles.filter { seen.insert($0.guid).inserted }
        for index in items.indices {
            guard let old = previous.removeValue(forKey: items[index].guid) else { continue }
            items[index].isRead = old.isRead
            items[index].isStarred = old.isStarred
            items[index].received = old.received
        }
        items.append(contentsOf: previous.values)
        items.sort { $0.sortDate == $1.sortDate ? $0.guid < $1.guid : $0.sortDate > $1.sortDate }
        articles = Array(items.prefix(200)) + items.dropFirst(200).filter(\.isStarred)
    }
}

// 每个源单独写入。pending 只在锁内访问，所有磁盘操作都在同一个串行队列执行。
final class ReaderFiles: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Podcast.ReaderFiles", qos: .utility)
    private let directory: URL
    var namespace: String { directory.lastPathComponent }

    private struct Write {
        let feed: ReaderFeed
        let deleting: Bool
        let onError: @MainActor @Sendable () -> Void
    }

    private let lock = NSLock()
    private var pending: [UUID: Write] = [:]
    // 以下状态仅从 queue 读写。
    private var failed: [UUID: Write] = [:]
    private var duplicates: [UUID: [URL]] = [:]

    init(directory: URL = ReaderFiles.location()) {
        self.directory = directory
    }

    private static func location() -> URL {
        var folder = "Reader"
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["PODCAST_TEST_SERVER"] != nil {
            folder = "ReaderTest-\(Server.base.port ?? 0)"
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folder, isDirectory: true)
    }

    struct FirstPage {
        let showLocal: Bool
        let connected: Bool
        let publish: @MainActor @Sendable ([ReaderFeed]) -> Void
    }

    // 首批和最终结果按顺序交付。返回值仅含尚未交付的完整订阅，避免覆盖加载期间的阅读操作。
    func load(firstPage: FirstPage? = nil) async throws -> (feeds: [ReaderFeed], skipped: Int) {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let result = Result { try self.loadFiles(firstPage: firstPage) }
                DispatchQueue.main.async { continuation.resume(with: result) }
            }
        }
    }

    private func loadFiles(firstPage: FirstPage?) throws -> (feeds: [ReaderFeed], skipped: Int) {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        var cached: [(url: URL, date: Date)] = []
        for url in urls where url.pathExtension == "json" {
            let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
            cached.append((url, values.contentModificationDate ?? .distantPast))
        }
        cached.sort {
            if $0.date == $1.date { return $0.url.lastPathComponent < $1.url.lastPathComponent }
            return $0.date > $1.date
        }
        let decoder = JSONDecoder()
        var seen: [URL: UUID] = [:]
        var copies: [UUID: [URL]] = [:]
        var feeds: [ReaderFeed] = []
        var skipped = 0
        let window = ReaderArticle.homeWindow()
        var firstPage = firstPage
        var recentCount = 0
        for (index, entry) in cached.enumerated() {
            let url = entry.url
            // 文件受保护等暂时性读错误仍应抛出，避免在无法读取原文件时重复创建订阅。
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard var feed = try? decoder.decode(ReaderFeed.self, from: data), feed.hasValidAddress,
                  url.lastPathComponent == feed.fileID.uuidString + ".json" else {
                // 隔离坏缓存，不删除原文件，也不阻塞其他来源。
                skipped += 1
                continue
            }
            // 同一地址只展示最后保存的版本。原始副本留到明确取消订阅时一并移除。
            if let newest = seen[feed.url] {
                copies[newest, default: []].append(url)
                skipped += 1
                continue
            }
            seen[feed.url] = feed.fileID
            let source = feed.url
            var guids = Set<String>()
            feed.articles.removeAll { $0.feedURL != source || !guids.insert($0.guid).inserted }
            feeds.append(feed)
            // 最近保存的源排在前面。凑够一屏或已读过 8 个源时先显示最近 24 小时的内容，只额外排序一次。
            if let page = firstPage, index + 1 < cached.count {
                if feed.remoteID == nil ? page.showLocal : page.connected {
                    for article in feed.articles where window.contains(article.sortDate) {
                        recentCount += 1
                    }
                }
                if recentCount >= 8 || (recentCount > 0 && feeds.count >= 8) {
                    let batch = feeds
                    DispatchQueue.main.async { page.publish(batch) }
                    feeds = []
                    firstPage = nil
                }
            }
        }
        duplicates = copies
        return (feeds, skipped)
    }

    // 等待磁盘操作和错误回调。每次打开或手动刷新时重试，订阅内容不变也不能漏写读状态。
    @discardableResult
    func flush(retryFailures: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if retryFailures {
                    for (id, write) in failed where lock.withLock({ pending[id] == nil }) {
                        commit(write)
                    }
                }
                let success = failed.isEmpty
                DispatchQueue.main.async { continuation.resume(returning: success) }
            }
        }
    }

    // 连续阅读同一订阅时，尚未开始编码的旧快照可直接由最后一次操作覆盖。
    func save(_ feed: ReaderFeed, deleting: Bool = false, onError: @escaping @MainActor @Sendable () -> Void) {
        let id = feed.fileID
        let write = Write(feed: feed, deleting: deleting, onError: onError)
        let enqueue = lock.withLock { pending.updateValue(write, forKey: id) == nil }
        guard enqueue else { return }
        queue.async { [self] in
            guard let write = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
            commit(write)
        }
    }

    private func commit(_ write: Write) {
        let id = write.feed.fileID
        let url = directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        do {
            if write.deleting {
                for file in (duplicates[id] ?? []) + [url] {
                    do { try FileManager.default.removeItem(at: file) }
                    catch CocoaError.fileNoSuchFile { continue }
                }
                duplicates[id] = nil
            } else {
                if failed[id] != nil {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                }
                try JSONEncoder().encode(write.feed).write(to: url, options: .atomic)
            }
            failed[id] = nil
        } catch {
            failed[id] = write
            DispatchQueue.main.async { write.onError() }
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
@MainActor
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
            guard loaded, showLocal != oldValue else { return }
            defaults.set(showLocal, forKey: files.namespace + ".showLocal")
            rebuild()
        }
    }
    let username = "yangqian"
    let endpoint = URL(string: "https://aliyun.taild6a905.ts.net:8443/api/greader.php")!
    private(set) var articles: [ReaderArticle] = []
    private(set) var contentRevision = 0
    private var positions: [URL: [Int]] = [:]
    private var local: [ReaderFeed] = []
    private var remote: [ReaderFeed] = []
    private let files: ReaderFiles
    private let defaults: UserDefaults
    private let fetch: @Sendable (URL, Bool) async throws -> ReaderFeed
    @Published private(set) var loaded = false
    private var restoringSession = true
    private var syncingRemote = false
    private var lastRefresh = Date.distantPast
    private var client: FreshRSS?
    private var sending: Task<Void, Never>?
    private var pending: [String: FreshChange] = [:]
    private var pendingKey: String { files.namespace + ".freshChanges" }
    private var backupKey: String { pendingKey + ".unreadable" }

    init(files: ReaderFiles = ReaderFiles(), defaults: UserDefaults = .standard, client: FreshRSS? = nil,
         fetch: @escaping @Sendable (URL, Bool) async throws -> ReaderFeed = { try await ReaderSource.fetch($0, discover: $1) }) {
        self.files = files
        self.defaults = defaults
        self.client = client
        self.fetch = fetch
    }

    nonisolated static var backgroundEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "Reader.backgroundRefresh") }
        set { UserDefaults.standard.set(newValue, forKey: "Reader.backgroundRefresh") }
    }

    func refreshInBackground() async -> Bool {
        guard !Task.isCancelled else { return false }
        await open(force: true)
        // 在刷新本机订阅的后半段仍可能产生 FreshRSS 操作。
        await waitForPush()
        let saved = await files.flush()
        return loaded && saved && !busy && (!connected || pending.isEmpty) && notice == nil && !Task.isCancelled
    }

    func open(force: Bool = false) async {
        guard !busy else { return }
        var warnings: [String] = []
        if !loaded || restoringSession {
            busy = true
            defer { busy = false }
            notice = nil
            // 锁屏导致钥匙串暂不可读时仍展示本机内容，下一次回到前台再恢复登录。
            do {
                if client == nil, files.namespace == "Reader", let auth = try FreshSession.load() {
                    client = FreshRSS(endpoint: endpoint, auth: auth)
                }
                restoringSession = false
                connected = client != nil
                if connected { lastRefresh = .distantPast }
            } catch {
                warnings.append(error.localizedDescription)
            }
            if !loaded {
                showLocal = defaults.bool(forKey: files.namespace + ".showLocal")
                if !restorePending() {
                    warnings.append("部分 FreshRSS 更改无法恢复，原始记录已保留。")
                }
                do {
                    let page = ReaderFiles.FirstPage(showLocal: showLocal, connected: connected) { [self] feeds in
                        appendCache(feeds)
                        rebuild()
                    }
                    let saved = try await files.load(firstPage: page)
                    appendCache(saved.feeds)
                    if saved.skipped > 0 {
                        warnings.append("已跳过 \(saved.skipped) 个损坏或重复的订阅缓存，原文件已保留。")
                    }
                    loaded = true
                } catch {
                    local = []
                    remote = []
                    rebuild()
                    notice = error.localizedDescription
                    return
                }
            }
            rebuild()
        }
        if !Task.isCancelled {
            if force || Date().timeIntervalSince(lastRefresh) > 900 || (connected && !pending.isEmpty) { await refresh() }
            else { await retryWrites() }
        }
        for warning in warnings { report(warning) }
    }

    // 按实际经过的 24 小时筛选，不受午夜、时区和夏令时切换影响。
    func recentArticles(endingAt now: Date = Date()) -> [ReaderArticle] {
        Array(articles[recentArticleRange(endingAt: now)])
    }

    func recentArticleRange(endingAt now: Date) -> Range<Int> {
        let window = ReaderArticle.homeWindow(endingAt: now)
        func firstIndex(where matches: (Date) -> Bool) -> Int {
            var low = 0, high = articles.count
            while low < high {
                let mid = low + (high - low) / 2
                if matches(articles[mid].sortDate) { high = mid }
                else { low = mid + 1 }
            }
            return low
        }
        let start = firstIndex { $0 <= window.upperBound }
        let end = firstIndex { $0 < window.lowerBound }
        return start..<end
    }

    private func rebuild() {
        if loaded, files.namespace == "Reader", !restoringSession {
            let enabled = connected || (showLocal && !local.isEmpty)
            if Self.backgroundEnabled != enabled { Self.backgroundEnabled = enabled }
        }
        let visible = (connected ? remote : []) + (showLocal ? local : [])
        let sorted = visible.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.url.absoluteString < $1.url.absoluteString : order == .orderedAscending
        }
        // 排序时只移动日期和两个整数，最后一次性构造列表和每条文章在列表中的位置。
        var order: [(date: Date, feed: Int, row: Int)] = []
        order.reserveCapacity(sorted.reduce(0) { $0 + $1.articles.count })
        for (i, feed) in sorted.enumerated() {
            for (j, article) in feed.articles.enumerated() { order.append((article.sortDate, i, j)) }
        }
        let addresses = sorted.map { $0.url.absoluteString }
        order.sort {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.feed != $1.feed { return addresses[$0.feed] < addresses[$1.feed] }
            return sorted[$0.feed].articles[$0.row].guid < sorted[$1.feed].articles[$1.row].guid
        }
        var offsets = sorted.map { Array(repeating: 0, count: $0.articles.count) }
        var timeline: [ReaderArticle] = []
        timeline.reserveCapacity(order.count)
        for (index, item) in order.enumerated() {
            offsets[item.feed][item.row] = index
            timeline.append(sorted[item.feed].articles[item.row])
        }
        positions = Dictionary(uniqueKeysWithValues: zip(sorted.map(\.url), offsets))
        articles = timeline
        contentRevision += 1
        feeds = sorted
    }

    private func report(_ message: String) {
        if let notice, !notice.isEmpty {
            if !notice.contains(message) { self.notice = notice + "\n" + message }
        } else { notice = message }
    }

    private static let saveWarning = "本机订阅保存失败，请检查可用空间。"

    private func retryWrites() async {
        if await files.flush(retryFailures: true) {
            if notice == Self.saveWarning { notice = nil }
        } else { report(Self.saveWarning) }
    }

    private func persist(_ feed: ReaderFeed, deleting: Bool = false) {
        files.save(feed, deleting: deleting) { [weak self] in
            self?.report(Self.saveWarning)
        }
    }

    func login(password: String) async throws {
        guard loaded, !busy else { throw ReaderError.unavailable }
        busy = true
        defer { busy = false }
        let server = client ?? FreshRSS(endpoint: endpoint, auth: "")
        let session = try await server.authenticated(username: username, password: password)
        try Task.checkCancellation()
        if files.namespace == "Reader" { try FreshSession.save(session.auth) }
        // 重新登录保留队列，旧凭据下尚未完成的请求由新会话幂等重试。
        sending?.cancel()
        sending = nil
        client = session
        connected = true
        restoringSession = false
        rebuild()
        Task { await self.refresh() }
    }

    func logout() {
        guard !busy else { return }
        if files.namespace == "Reader" {
            do { try FreshSession.save(nil) }
            catch { notice = error.localizedDescription; return }
        }
        client = nil
        connected = false
        sending?.cancel()
        sending = nil
        pending.removeAll()
        defaults.removeObject(forKey: pendingKey)
        defaults.removeObject(forKey: backupKey)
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
        let result = try await fetch(url, true)
        try Task.checkCancellation()
        guard !local.contains(where: { $0.url == result.url }) else { throw ReaderError.duplicate }
        var feed = ReaderFeed(url: result.url, title: result.title, articles: [])
        feed.merge(result)
        local.append(feed)
        persist(feed)
        if showLocal { rebuild() } else { showLocal = true }
        notice = nil
    }

    func remove(_ feed: ReaderFeed) {
        guard !busy, feed.remoteID == nil,
              let i = local.firstIndex(where: { $0.fileID == feed.fileID }) else { return }
        persist(local.remove(at: i), deleting: true)
        rebuild()
        notice = nil
    }

    func importOPML(_ file: URL) async {
        guard loaded, !busy else { return }
        busy = true
        defer { busy = false }
        notice = nil
        do {
            let urls = try await ReaderSource.importOPML(file)
            try Task.checkCancellation()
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
            guard !Task.isCancelled else { return }
            report("已导入 \(added.count) 个订阅，跳过 \(urls.count - added.count) 个重复订阅。"
                + (failed == 0 ? "" : "其中 \(failed) 个待刷新。"))
        } catch { if !Task.isCancelled { report(error.localizedDescription) } }
    }

    func refresh() async {
        guard !busy else { return }
        guard loaded else { await open(force: true); return }
        busy = true
        defer { busy = false }
        notice = nil
        await retryWrites()
        guard !Task.isCancelled, connected || (showLocal && !local.isEmpty) else { return }
        if let client {
            do { try await sync(client) }
            catch {
                if Task.isCancelled { return }
                report(error.localizedDescription)
            }
        }
        if showLocal && !Task.isCancelled {
            let failed = await update(local.map(\.url))
            if failed > 0, !Task.isCancelled { report("\(failed) 个本机订阅未能刷新，已保留缓存。") }
        }
        if !Task.isCancelled && notice == nil { lastRefresh = Date() }
    }

    // 读取快照和提交本机更改不能并发，否则快照可能覆盖刚被服务器确认的操作。
    private func sync(_ client: FreshRSS) async throws {
        syncingRemote = true
        defer { syncingRemote = false }
        await waitForPush()
        try Task.checkCancellation()
        try await push(client)
        let refreshed = try await client.sync(cached: remote)
        try Task.checkCancellation()
        let previous = Dictionary(uniqueKeysWithValues: remote.map { ($0.fileID, $0) })
        let retained = Set(refreshed.map(\.fileID))
        for old in remote where !retained.contains(old.fileID) { persist(old, deleting: true) }
        remote = refreshed
        applyPending(preserving: previous)
        var changed = previous.count != remote.count
        for feed in remote where previous[feed.fileID] != feed {
            persist(feed)
            changed = true
        }
        if changed { rebuild() }
        // 用户可以在拉取快照时继续阅读。等这部分操作也成功提交后再结束后台任务。
        while !pending.isEmpty { try await push(client) }
    }

    // 任何一个源完成后立即补入下一项，一个慢站点不会阻塞其余订阅。
    private func update(_ urls: [URL]) async -> Int {
        guard !urls.isEmpty else { return 0 }
        let fetch = self.fetch
        var failed = 0
        let indices = Dictionary(uniqueKeysWithValues: local.indices.map { (local[$0].url, $0) })
        var waiting = urls.makeIterator()
        var remaining = urls.count
        var results: [ReaderFeed] = []
        var published = Date.distantPast
        func publish() {
            var changed = false
            for result in results {
                guard let i = indices[result.url] else { continue }
                // 合并时才读取最新状态，网络请求期间的已读和星标也会保留。
                var feed = local[i]
                feed.merge(result)
                guard feed != local[i] else { continue }
                local[i] = feed
                persist(feed)
                changed = true
            }
            results.removeAll(keepingCapacity: true)
            if changed {
                rebuild()
                published = Date()
            }
        }
        await withTaskGroup(of: ReaderFeed?.self) { group in
            for _ in 0..<6 {
                guard let url = waiting.next() else { break }
                group.addTask { try? await fetch(url, false) }
            }
            while let result = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if let url = waiting.next() {
                    group.addTask { try? await fetch(url, false) }
                }
                remaining -= 1
                if let result { results.append(result) } else { failed += 1 }
                if !results.isEmpty, remaining == 1 || results.count >= 6 || Date().timeIntervalSince(published) >= 0.5 {
                    publish()
                }
            }
        }
        publish()
        return failed
    }

    func toggleRead(_ article: ReaderArticle) {
        edit([article]) { FreshChange(guid: $0.guid, read: !$0.isRead) }
    }

    func toggleStar(_ article: ReaderArticle) {
        edit([article]) { FreshChange(guid: $0.guid, starred: !$0.isStarred) }
    }

    func markRead(_ items: [ReaderArticle]) {
        edit(items) { $0.isRead ? nil : FreshChange(guid: $0.guid, read: true) }
    }

    // 读状态和星标不影响日期、标题或正文，只更新受影响的行，不重排所有文章。
    private func edit(_ items: [ReaderArticle], operation: (ReaderArticle) -> FreshChange?) {
        guard !items.isEmpty else { return }
        var targets: [URL: Set<String>] = [:]
        for item in items { targets[item.feedURL, default: []].insert(item.guid) }
        var updated: [URL: ReaderFeed] = [:]
        var needPush = false
        for sources in [local, remote] {
            for (index, var feed) in sources.enumerated() {
                if targets.isEmpty { break }
                guard let ids = targets.removeValue(forKey: feed.url) else { continue }
                let offsets = positions[feed.url]
                var changed = false
                for j in feed.articles.indices where ids.contains(feed.articles[j].guid) {
                    guard var change = operation(feed.articles[j]) else { continue }
                    let guid = change.guid
                    if feed.remoteID != nil {
                        change.read = change.read ?? pending[guid]?.read
                        change.starred = change.starred ?? pending[guid]?.starred
                        pending[guid] = change
                        needPush = true
                    }
                    change.apply(to: &feed.articles[j])
                    if let position = offsets?[j] { change.apply(to: &articles[position]) }
                    changed = true
                }
                guard changed else { continue }
                if feed.remoteID != nil { remote[index] = feed } else { local[index] = feed }
                persist(feed)
                updated[feed.url] = feed
            }
        }
        if !updated.isEmpty { feeds = feeds.map { updated[$0.url] ?? $0 } }
        if needPush {
            savePending()
            if loaded && !syncingRemote { schedulePush() }
        }
    }

    // 会话不能跨设备迁移。本地操作与订阅缓存一同恢复，手动重新登录后也能接着提交。
    private func restorePending() -> Bool {
        guard let data = defaults.data(forKey: pendingKey) else { return true }
        struct Entry: Decodable {
            let change: FreshChange?
            init(from decoder: Decoder) throws { change = try? FreshChange(from: decoder) }
        }
        let entries = try? JSONDecoder().decode([String: Entry].self, from: data)
        for (key, entry) in entries ?? [:] {
            guard let change = entry.change, change.guid == key, change.read != nil || change.starred != nil else { continue }
            pending[key] = change
        }
        if pending.count == entries?.count { return true }
        defaults.set(data, forKey: backupKey)
        return false
    }

    private func appendCache(_ feeds: [ReaderFeed]) {
        local.append(contentsOf: feeds.filter { $0.remoteID == nil })
        remote.append(contentsOf: feeds.filter { $0.remoteID != nil })
        if !pending.isEmpty {
            // 上次可能在偏好落盘后、订阅文件写完之前被系统终止。先修复缓存再提交更改。
            let cached = remote
            applyPending()
            for i in remote.indices where cached[i] != remote[i] { persist(remote[i]) }
        }
    }

    // 同步过程中也允许阅读。先应用服务器快照，再覆盖请求发出后发生的本机操作。
    private func applyPending(preserving previous: [UUID: ReaderFeed] = [:]) {
        guard !pending.isEmpty else { return }
        for i in remote.indices {
            var feed = remote[i]
            // 服务器裁剪旧历史时，仍保留拉取过程中刚刚被加星或标为未读的文章。
            if let old = previous[feed.fileID] {
                let ids = Set(feed.articles.map(\.guid))
                let kept = old.articles.filter {
                    guard let change = pending[$0.guid] else { return false }
                    return (change.starred == true || change.read == false) && !ids.contains($0.guid)
                }
                if !kept.isEmpty {
                    feed.articles += kept
                    feed.articles.sort(by: FreshRSS.newer)
                }
            }
            for j in feed.articles.indices {
                let guid = feed.articles[j].guid
                pending[guid]?.apply(to: &feed.articles[j])
            }
            remote[i] = feed
        }
    }

    private func savePending() {
        if pending.isEmpty { defaults.removeObject(forKey: pendingKey) }
        else { defaults.set(try? JSONEncoder().encode(pending), forKey: pendingKey) }
    }

    private func push(_ client: FreshRSS) async throws {
        guard !pending.isEmpty else { return }
        let sent = pending
        try await client.send(Array(sent.values))
        try Task.checkCancellation()
        for (id, change) in sent where pending[id] == change { pending.removeValue(forKey: id) }
        savePending()
    }

    // 自动发送早于后台任务启动，是独立的 Task。后台时间耗尽时也要能结束等待并保留待发记录。
    private func waitForPush() async {
        guard let active = sending else { return }
        await withTaskCancellationHandler {
            await active.value
        } onCancel: {
            active.cancel()
        }
        if sending == active { sending = nil }
    }

    private func schedulePush() {
        guard let client, !pending.isEmpty, sending == nil else { return }
        sending = Task {
            do {
                while !pending.isEmpty && !Task.isCancelled { try await push(client) }
            } catch {
                if !Task.isCancelled && !syncingRemote { report("更改已保存在本机，下次刷新时重试同步。") }
            }
            if !Task.isCancelled { sending = nil }
        }
    }
}
