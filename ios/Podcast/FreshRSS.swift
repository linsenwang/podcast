import Foundation

struct FreshRSS {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let endpoint: URL
    let auth: String
    private let transport: Transport

    private static let state = "user/-/state/com.google/"
    private static let itemPrefix = "tag:google.com,2005:reader/item/"
    private typealias Fields = [(String, String)]

    init(endpoint: URL, auth: String, transport: @escaping Transport = { try await session.data(for: $0) }) {
        self.endpoint = endpoint
        self.auth = auth
        self.transport = transport
    }

    static func login(endpoint: URL, username: String, password: String,
                      transport: @escaping Transport = { try await session.data(for: $0) }) async throws -> String {
        let client = FreshRSS(endpoint: endpoint, auth: "", transport: transport)
        let data = try await client.request("accounts/ClientLogin", form: [("Email", username), ("Passwd", password)])
        guard let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .first(where: { $0.hasPrefix("Auth=") }), line.count > 5, !line.contains(where: \.isWhitespace) else {
            throw Failure("FreshRSS 登录失败，请检查服务器地址、用户名和 API 密码。")
        }
        return String(line.dropFirst(5))
    }

    func authenticated(username: String, password: String) async throws -> FreshRSS {
        let token = try await Self.login(endpoint: endpoint, username: username, password: password, transport: transport)
        return FreshRSS(endpoint: endpoint, auth: token, transport: transport)
    }

    static func feedURL(for id: String) -> URL? {
        guard id.hasPrefix("feed/"), UInt64(id.dropFirst(5)) != nil else { return nil }
        return URL(string: "freshrss://account/" + id)
    }

    func sync(cached: [ReaderFeed]) async throws -> [ReaderFeed] {
        let list: SubscriptionList = try await json("subscription/list")
        let old = Dictionary(cached.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        var feeds: [String: ReaderFeed] = [:]
        var homepages: [String: URL] = [:]
        for sub in list.subscriptions {
            try Task.checkCancellation()
            guard let url = Self.feedURL(for: sub.id) else { throw Failure.invalidData }
            var feed = old[url] ?? ReaderFeed(url: url, title: sub.title, articles: [])
            feed.title = ReaderText.plain(sub.title)
            feed.remoteID = sub.id
            feed.folder = sub.categories?.first?.label
            feed.sourceURL = ReaderSource.webURL(sub.url)
            feed.iconURL = ReaderSource.siteIcon(sub.iconUrl, homepage: sub.htmlUrl) ?? feed.iconURL
            if let page = ReaderSource.contentBase(ReaderSource.webURL(sub.htmlUrl)) {
                homepages[sub.id] = page
                // 旧缓存没有原文链接时，以主页解析相对链接，避免指向订阅代理。
                for i in feed.articles.indices where feed.articles[i].link == nil && feed.articles[i].contentBase == nil {
                    feed.articles[i].contentBase = page
                }
            }
            feeds[sub.id] = feed
        }
        guard !feeds.isEmpty else { return [] }

        // 已读和星标以完整快照为准，旧文章也能接收到其他设备的状态变化。
        async let unreadIDs = ids("reading-list", unreadOnly: true)
        async let starredIDs = ids("starred")
        // FreshRSS 的 ot 按抓取时间过滤，延后发布的旧条目需要从近期历史补齐。
        async let recentIDs = ids("reading-list", limit: 1500)
        async let windowIDs = ids("reading-list", since: ReaderArticle.homeWindow().lowerBound)
        let (unread, starred, recent, window) = try await (unreadIDs, starredIDs, recentIDs, windowIDs)
        let required = unread.union(starred).union(recent).union(window)
        var missing = required
        // 仅为缺少正文或作者字段的旧缓存补取一次数据，保留已从服务端清理的文章。
        var legacy: [String: (feed: String, index: Int)] = [:]
        for (id, feed) in feeds {
            try Task.checkCancellation()
            for (index, article) in feed.articles.enumerated() {
                if article.html == nil || article.authors == nil {
                    legacy[article.guid] = (id, index)
                    missing.insert(article.guid)
                } else {
                    missing.remove(article.guid)
                }
            }
        }

        let pending = missing.sorted(by: >)
        let received = Date()
        // 首次同步可能有数千篇。最多同时取两批正文，避免串行等待，也限制大响应的内存占用。
        try await withThrowingTaskGroup(of: Contents.self) { group in
            var batches = stride(from: 0, to: pending.count, by: 50).makeIterator()
            for _ in 0..<2 {
                guard let start = batches.next() else { break }
                group.addTask { try await contents(pending[start...].prefix(50)) }
            }
            while let result = try await group.next() {
                try Task.checkCancellation()
                if let start = batches.next() {
                    group.addTask { try await contents(pending[start...].prefix(50)) }
                }
                for item in result.items {
                    try Task.checkCancellation()
                    let id = item.origin.streamId
                    guard let url = feeds[id]?.url, missing.remove(item.id) != nil else { continue }
                    if feeds[id]?.iconURL == nil, let home = item.origin.htmlUrl {
                        feeds[id]?.iconURL = ReaderSource.siteIcon(nil, homepage: home)
                    }
                    var article = item.article(feedURL: url, source: homepages[id] ?? feeds[id]?.sourceURL)
                    if let old = legacy[item.id], old.feed == id {
                        if let received = feeds[id]?.articles[old.index].received { article.received = received }
                        feeds[id]?.articles[old.index] = article
                    } else {
                        article.received = received
                        feeds[id]?.articles.append(article)
                    }
                }
            }
        }

        // 绝大多数刷新只增加少量文章。状态和次序未变时沿用原数组，避免整库复制。
        return try feeds.values.map { feed in
            try Task.checkCancellation()
            var result = feed
            var ordered = true
            for (index, article) in feed.articles.enumerated() {
                if ordered, index > 0, Self.newer(article, feed.articles[index - 1]) { ordered = false }
                let read = !unread.contains(article.guid)
                let star = starred.contains(article.guid)
                if article.isRead != read { result.articles[index].isRead = read }
                if article.isStarred != star { result.articles[index].isStarred = star }
            }
            if !ordered { result.articles.sort(by: Self.newer) }
            let old = result.articles.dropFirst(200)
            if old.contains(where: { !required.contains($0.guid) }) {
                result.articles = Array(result.articles.prefix(200)) + old.filter { required.contains($0.guid) }
            }
            return result
        }
    }

    static func newer(_ a: ReaderArticle, _ b: ReaderArticle) -> Bool {
        a.sortDate == b.sortDate ? a.guid > b.guid : a.sortDate > b.sortDate
    }

    private func contents(_ ids: ArraySlice<String>) async throws -> Contents {
        try await json("stream/items/contents", form: ids.map { ("i", $0) })
    }

    private func ids(_ stream: String, unreadOnly: Bool = false, limit: Int? = nil, since: Date? = nil) async throws -> Set<String> {
        var result = Set<String>()
        var cursor: String?
        var seen = Set<String>()
        repeat {
            var query = [("s", Self.state + stream), ("n", String(limit.map { $0 - result.count } ?? 5000))]
            if let since { query.append(("ot", String(Int(since.timeIntervalSince1970)))) }
            if unreadOnly { query.append(("xt", Self.state + "read")) }
            if let cursor { query.append(("c", cursor)) }
            let page: References = try await json("stream/items/ids", query: query)
            for ref in page.itemRefs {
                // ids 接口返回十进制字符串，正文和 edit-tag 使用 16 位十六进制标签。
                guard let value = UInt64(ref.id) else { throw Failure.invalidData }
                result.insert(Self.itemPrefix + String(format: "%016llx", value))
                if let limit, result.count >= limit { return result }
            }
            guard let next = page.continuation, !next.isEmpty else { break }
            guard seen.insert(next).inserted else { throw Failure.invalidData }
            cursor = next
        } while true
        return result
    }

    func send(_ changes: [FreshChange]) async throws {
        guard !changes.isEmpty else { return }
        let data = try await request("reader/api/0/token")
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains("<") else { throw Failure.invalidData }
        // read 和 starred 分别合并至最后一次指定的值，重复发送同一批操作不会翻转状态。
        for (name, field) in [("read", \FreshChange.read), ("starred", \FreshChange.starred)] {
            var latest: [String: Bool] = [:]
            for change in changes {
                if let value = change[keyPath: field] { latest[change.guid] = value }
            }
            for value in [true, false] {
                let ids = latest.compactMap { $0.value == value ? $0.key : nil }
                for start in stride(from: 0, to: ids.count, by: 200) {
                    let form = [("T", token), (value ? "a" : "r", Self.state + name)]
                        + ids[start...].prefix(200).map { ("i", $0) }
                    let response = try await request("reader/api/0/edit-tag", form: form)
                    guard String(decoding: response, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
                    else { throw Failure("FreshRSS 未确认更改，请稍后重试。") }
                }
            }
        }
    }

    private struct SubscriptionList: Decodable {
        struct Subscription: Decodable {
            struct Category: Decodable { let label: String? }
            let id: String
            let title: String
            let url: String?
            let iconUrl: String?
            let htmlUrl: String?
            let categories: [Category]?
        }
        let subscriptions: [Subscription]
    }

    private struct References: Decodable {
        struct Reference: Decodable { let id: String }
        let itemRefs: [Reference]
        let continuation: String?
    }

    private struct Contents: Decodable {
        struct Item: Decodable {
            struct Origin: Decodable { let streamId: String; let htmlUrl: String? }
            struct Body: Decodable { let content: String? }
            struct Link: Decodable { let href: String?; let type: String? }
            struct Enclosures: Decodable {
                let links: [Link]
                init(from decoder: Decoder) throws {
                    let value = try decoder.singleValueContainer()
                    links = (try? value.decode([Link].self)) ?? []
                }
            }
            let id: String
            let origin: Origin
            let title: String?
            let author: String?
            let published: TimeInterval?
            let summary: Body?
            let content: Body?
            let canonical: [Link]?
            let alternate: [Link]?

            let enclosure: Enclosures?

            func article(feedURL: URL, source: URL?) -> ReaderArticle {
                let base = ReaderSource.webURL(origin.htmlUrl) ?? source
                func validLink(_ links: [Link]?) -> URL? {
                    links?.lazy.compactMap { ReaderSource.webURL($0.href, relativeTo: base) }.first
                }
                let link = validLink(canonical) ?? validLink(alternate)
                let contentBase = link == nil ? ReaderSource.contentBase(base) : nil
                let attachments = enclosure?.links.compactMap { media in media.href.map { ($0, media.type) } } ?? []
                let full = content?.content.flatMap { $0.contains(where: { !$0.isWhitespace }) ? $0 : nil }
                var body = ReaderBody(html: full ?? summary?.content, base: link ?? contentBase, enclosures: attachments)
                // 正文可能仅有注释或空标签，仍可阅读来源提供的摘要。
                if full != nil, body.text.isEmpty, body.html.isEmpty, let summary = summary?.content {
                    body = ReaderBody(html: summary, base: link ?? contentBase, enclosures: attachments)
                }
                let heading = ReaderText.plain(title ?? "")
                let authors = ReaderText.plain(author ?? "").split(separator: ";")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                let fallback = body.text.isEmpty ? (link?.host ?? "无标题") : String(body.text.prefix(60))
                return ReaderArticle(feedURL: feedURL, guid: id, title: heading.isEmpty ? fallback : heading,
                                     text: body.text, link: link, date: published.map { Date(timeIntervalSince1970: $0) },
                                     html: body.html, thumbnail: body.thumbnail, hasVideo: body.hasVideo, authors: authors,
                                     contentBase: contentBase)
            }
        }
        let items: [Item]
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
        static let invalidData = Failure("FreshRSS 返回的数据无效，请检查服务器地址和 API 设置。")
    }

    private func json<T: Decodable>(_ path: String, query: Fields = [], form: Fields = []) async throws -> T {
        let data = try await request("reader/api/0/" + path, query: query + [("output", "json")], form: form)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw Failure.invalidData }
    }

    private func request(_ path: String, query: Fields = [], form: Fields = []) async throws -> Data {
        try Task.checkCancellation()
        var secure = endpoint.scheme?.lowercased() == "https"
        #if targetEnvironment(simulator)
        if endpoint.scheme == "http", ["localhost", "127.0.0.1", "[::1]"].contains(endpoint.host) { secure = true }
        #endif
        guard secure, ReaderSource.webURL(endpoint.absoluteString) != nil, endpoint.query == nil, endpoint.fragment == nil,
              var parts = URLComponents(url: endpoint.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        else { throw Failure("请使用有效的 FreshRSS HTTPS 地址。") }
        if !query.isEmpty {
            parts.queryItems = query.map { URLQueryItem(name: $0, value: $1) }
            // URLComponents 保留查询参数中的 +，但 PHP 会把它解析成空格，导致分页游标失效。
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw Failure.invalidData }
        var request = URLRequest(url: url)
        if !auth.isEmpty { request.setValue("GoogleLogin auth=" + auth, forHTTPHeaderField: "Authorization") }
        if !form.isEmpty {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let body = form.map { key, value in
                key + "=" + (value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
            }.joined(separator: "&")
            request.httpBody = Data(body.utf8)
        }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await transport(request) }
        catch {
            try Task.checkCancellation()
            throw Failure("无法连接 FreshRSS，请检查网络和服务器地址。")
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidData }
        switch http.statusCode {
        case 200...299:
            guard !http.isPartialDocument else { throw Failure("FreshRSS 响应不完整，请稍后重试。") }
            return data
        case 300...399: throw Failure("FreshRSS 尝试跳转至其他服务器，请直接填写最终的 HTTPS 地址。")
        case 401, 403: throw Failure("FreshRSS 认证失败，请检查用户名和 API 密码后重新登录。")
        case 503: throw Failure("FreshRSS 服务不可用，请检查是否已启用 API。")
        default: throw Failure("FreshRSS 请求失败（HTTP \(http.statusCode)）。")
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config, delegate: SameOrigin(), delegateQueue: nil)
    }()

    private final class SameOrigin: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let from = task.originalRequest?.url, let to = request.url,
                  from.scheme == to.scheme, from.host == to.host, from.port == to.port,
                  to.user == nil, to.password == nil else { completionHandler(nil); return }
            completionHandler(request)
        }
    }
}
