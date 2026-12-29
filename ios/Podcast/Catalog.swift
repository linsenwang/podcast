import Foundation

extension Episode {
    var feed: String { String(id.prefix { $0 != "/" }) }

    func remote(pinned: Bool) -> URL {
        guard pinned, url.host != Server.base.host,
              let split = id.firstIndex(of: "/"),
              var parts = URLComponents(url: Server.base.appendingPathComponent("feeds/api/pinned.mp3"),
                                        resolvingAgainstBaseURL: false) else { return url }
        parts.queryItems = [URLQueryItem(name: "feed", value: feed),
                            URLQueryItem(name: "guid", value: String(id[id.index(after: split)...]))]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url ?? url
    }
}

struct Feed: Identifiable, Codable, Equatable {
    let id: String
    let title: String
    let episodes: [Episode]
    let err: String?
    // 目录载入时已按发布时间降序排列。
    var latest: Episode? { episodes.first }

    func newestFirst() -> Feed {
        Feed(id: id, title: title, episodes: episodes.sorted { $0.published > $1.published }, err: err)
    }
}

// 搜索整个资料库时在后台处理列表快照。目录更新、置顶和排序都会改变结果顺序。
struct EpisodeSearch: Equatable {
    let text: String
    let revision: Int

    func matches(in episodes: [Episode]) async throws -> [Episode] {
        try episodes.filter { episode in
            try Task.checkCancellation()
            return episode.title.localizedCaseInsensitiveContains(text)
        }
    }
}

// 随目录在后台构建，播放进度、刷新状态和切换标签都不改变这些索引。
struct CatalogIndex {
    let feeds: [Feed]
    let byFeed: [String: Feed]
    let byID: [String: Episode]
    let newest: [Episode]
    let oldest: [Episode]
    let newestShows: [Feed]
    let oldestShows: [Feed]
    private let updateNotice: String?
    let etag: String?
    var needsSave = false
    fileprivate var allowsCaching = true
    var notice: String? {
        needsSave ? "订阅已更新，未能保存到本机，请检查可用空间" : updateNotice
    }

    init(_ feeds: [Feed] = [], etag: String? = nil) {
        self.feeds = feeds
        self.etag = etag
        byFeed = Dictionary(uniqueKeysWithValues: feeds.map { ($0.id, $0) })
        let episodes = feeds.flatMap(\.episodes)
        byID = Dictionary(episodes.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        newest = episodes.sorted { $0.published > $1.published }
        oldest = episodes.sorted { $0.published < $1.published }
        // 同日同一时间的节目在两个方向上都按标题排。
        let shows = feeds.filter { $0.latest != nil }.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        newestShows = shows.sorted { ($0.latest?.published ?? 0) > ($1.latest?.published ?? 0) }
        oldestShows = shows.sorted { ($0.latest?.published ?? 0) < ($1.latest?.published ?? 0) }
        let failures = feeds.lazy.filter { !($0.err ?? "").isEmpty }.count
        updateNotice = failures > 0 ? "\(failures) 个订阅更新失败，已保留上次内容" : nil
    }
}

enum Catalog {
    struct Bundle: Decodable {
        struct Source: Decodable {
            struct Item: Decodable {
                let u: String
                let t, g, i: String?
                let p, d: Double?
            }
            let id: String
            let title, err: String?
            let episodes: [Item]
        }
        let feeds: [Source]
    }

    static let path = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("feeds.json")

    // 校验值只对同一服务器、同一份完整目录有效，二者随目录一起原子保存。
    private struct Cache: Codable {
        let server: URL
        let etag: String?
        let feeds: [Feed]
    }

    static func cached(at file: URL = path) async -> CatalogIndex {
        guard let data = try? Data(contentsOf: file) else { return CatalogIndex() }
        let decoder = JSONDecoder()
        let cache: Cache
        if let saved = try? decoder.decode(Cache.self, from: data) {
            guard saved.server == Server.base else { return CatalogIndex() }
            cache = saved
        } else if let legacy = try? decoder.decode([Feed].self, from: data) {
            cache = Cache(server: Server.base, etag: nil, feeds: legacy)
        } else { return CatalogIndex() }
        var ids = Set<String>()
        var complete = true
        let valid = cache.feeds.compactMap { feed -> Feed? in
            guard !feed.id.isEmpty, ids.insert(feed.id).inserted else { complete = false; return nil }
            var keys = Set<String>()
            let episodes = feed.episodes.filter { $0.isPlayable && keys.insert($0.id).inserted }
            if episodes.count != feed.episodes.count { complete = false }
            return Feed(id: feed.id, title: feed.title, episodes: episodes, err: feed.err).newestFirst()
        }
        guard !valid.isEmpty else { return CatalogIndex() }
        return CatalogIndex(valid, etag: complete ? cache.etag : nil)
    }

    static func artwork(_ value: String?) -> URL? {
        guard let value, !value.isEmpty,
              var parts = URLComponents(string: value) else { return nil }
        if parts.scheme?.lowercased() == "http" { parts.scheme = "https" }
        guard let url = parts.url(relativeTo: Server.base)?.absoluteURL, url.hasWebAddress else { return nil }
        if url.host == Server.base.host { return url }
        var thumb = URLComponents(url: Server.base.appendingPathComponent("thumb"), resolvingAgainstBaseURL: false)
        thumb?.queryItems = [URLQueryItem(name: "v", value: "2"), URLQueryItem(name: "u", value: url.absoluteString)]
        let query = thumb?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        thumb?.percentEncodedQuery = query
        return thumb?.url
    }

    static func load(force: Bool, previous: CatalogIndex, at file: URL = path,
                     fetch: (URLRequest) async throws -> (Data, URLResponse) = {
                         try await URLSession.shared.data(for: $0)
                     }) async throws -> CatalogIndex? {
        let resource = "api/feeds.json" + (force ? "?refresh=1" : "")
        guard let url = URL(string: resource, relativeTo: Server.base) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        let validator = previous.needsSave ? nil : previous.etag
        request.setValue(validator, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await fetch(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 304, validator != nil { return nil }
        guard http.isCompleteDocument else { throw URLError(.badServerResponse) }
        let cacheable = http.allowsCaching
        // no-store 只用于本次显示。后来某个节目回源失败时，不能将它的临时内容带入新缓存。
        let fallback = !previous.allowsCaching && cacheable ? await cached(at: file) : previous
        let bundle = try JSONDecoder().decode(Bundle.self, from: data)
        var ids = Set<String>()
        var feeds = [Feed]()
        var complete = true
        for source in bundle.feeds where !source.id.isEmpty && ids.insert(source.id).inserted {
            try Task.checkCancellation()
            let title = source.title ?? source.id
            var keys = Set<String>()
            var episodes = [Episode]()
            for item in source.episodes {
                let address = item.u.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !address.isEmpty, let url = URL(string: address, relativeTo: Server.base)?.absoluteURL else { continue }
                let id = source.id + "/" + (item.g?.isEmpty == false ? item.g! : item.u)
                let episode = Episode(id: id, url: url, title: item.t ?? title, artist: title,
                                      artwork: artwork(item.i), duration: max(0, item.d ?? 0),
                                      published: item.p ?? 0, position: 0)
                if episode.isPlayable && keys.insert(id).inserted { episodes.append(episode) }
            }
            if episodes.count != source.episodes.count { complete = false }
            if episodes.isEmpty {
                episodes = fallback.byFeed[source.id]?.episodes ?? []
                if !episodes.isEmpty { complete = false }
            } else { episodes.sort { $0.published > $1.published } }
            feeds.append(Feed(id: source.id, title: title, episodes: episodes, err: source.err))
        }
        guard !feeds.isEmpty, previous.byID.isEmpty || feeds.contains(where: { !$0.episodes.isEmpty }) else {
            throw URLError(.cannotParseResponse)
        }
        let etag = cacheable && complete && feeds.count == bundle.feeds.count
            ? http.value(forHTTPHeaderField: "ETag") : nil
        guard previous.needsSave || previous.allowsCaching != cacheable || etag != previous.etag
            || feeds != previous.feeds else { return nil }
        var index = CatalogIndex(feeds, etag: etag)
        guard cacheable else {
            index.allowsCaching = false
            return index
        }
        let snapshot = Cache(server: Server.base, etag: etag, feeds: feeds)
        let encoded = try JSONEncoder().encode(snapshot)
        try Task.checkCancellation()
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: file, options: .atomic)
        } catch {
            // 磁盘暂时不可写时仍显示新内容，下一次刷新重新尝试写入。
            index.needsSave = true
        }
        return index
    }
}
