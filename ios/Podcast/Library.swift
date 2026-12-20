import Foundation
import Combine
import SwiftUI

extension String {
    // 统一外部节目文案的分隔方式，保留原始数据、同步键和链接。
    var displayText: String { replacingOccurrences(of: "\u{00B7}", with: " ") }
}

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

// 随目录在后台构建，播放进度、刷新状态和切换标签都不改变这些索引。
private struct CatalogIndex {
    let feeds: [Feed]
    let byFeed: [String: Feed]
    let byID: [String: Episode]
    let newest: [Episode]
    let oldest: [Episode]
    let newestShows: [Feed]
    let oldestShows: [Feed]
    let notice: String?

    init(_ feeds: [Feed] = []) {
        self.feeds = feeds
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
        notice = failures > 0 ? "\(failures) 个订阅更新失败，已保留上次内容" : nil
    }
}

private enum Catalog {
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

    static func cached() async -> CatalogIndex {
        let feeds = (try? JSONDecoder().decode([Feed].self, from: Data(contentsOf: path))) ?? []
        return CatalogIndex(feeds.map { $0.newestFirst() })
    }

    static func artwork(_ value: String?) -> URL? {
        guard let value, !value.isEmpty,
              var parts = URLComponents(string: value) else { return nil }
        if parts.scheme == "http" { parts.scheme = "https" }
        guard let url = parts.url(relativeTo: Server.base)?.absoluteURL else { return nil }
        if url.host == Server.base.host { return url }
        var thumb = URLComponents(url: Server.base.appendingPathComponent("thumb"), resolvingAgainstBaseURL: false)
        thumb?.queryItems = [URLQueryItem(name: "v", value: "2"), URLQueryItem(name: "u", value: url.absoluteString)]
        let query = thumb?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        thumb?.percentEncodedQuery = query
        return thumb?.url
    }

    static func load(force: Bool, previous: CatalogIndex) async throws -> CatalogIndex? {
        let data = try await Server.data("api/feeds.json" + (force ? "?refresh=1" : ""), timeout: 45)
        let bundle = try JSONDecoder().decode(Bundle.self, from: data)
        var ids = Set<String>()
        var feeds = [Feed]()
        for source in bundle.feeds where !source.id.isEmpty && ids.insert(source.id).inserted {
            let title = source.title ?? source.id
            var keys = Set<String>()
            var episodes = [Episode]()
            for item in source.episodes {
                guard !item.u.isEmpty, let url = URL(string: item.u, relativeTo: Server.base)?.absoluteURL else { continue }
                let id = source.id + "/" + (item.g?.isEmpty == false ? item.g! : item.u)
                let episode = Episode(id: id, url: url, title: item.t ?? title, artist: title,
                                      artwork: artwork(item.i), duration: max(0, item.d ?? 0),
                                      published: item.p ?? 0, position: 0)
                if episode.isPlayable && keys.insert(id).inserted { episodes.append(episode) }
            }
            if episodes.isEmpty { episodes = previous.byFeed[source.id]?.episodes ?? [] }
            else { episodes.sort { $0.published > $1.published } }
            feeds.append(Feed(id: source.id, title: title, episodes: episodes, err: source.err))
        }
        guard !feeds.isEmpty else { throw URLError(.cannotParseResponse) }
        guard feeds != previous.feeds else { return nil }
        try JSONEncoder().encode(feeds).write(to: path, options: .atomic)
        return CatalogIndex(feeds)
    }
}

// 播放计时器每秒更新，订阅列表只在内容或筛选改变时重排。
@MainActor
final class NowPlaying: ObservableObject {
    @Published var state: PlaybackSnapshot
    init(_ state: PlaybackSnapshot) { self.state = state }
}

@MainActor
final class Library: ObservableObject {
    let player = Playback()
    let now: NowPlaying
    let downloads = Downloads.shared
    private(set) var pinnedEpisodes: [Episode] = []
    private var catalog = CatalogIndex()
    var feeds: [Feed] { catalog.feeds }
    func feed(id: String) -> Feed? { catalog.byFeed[id] }
    func shows(oldest: Bool) -> [Feed] { oldest ? catalog.oldestShows : catalog.newestShows }
    func latestVersion(of episode: Episode) -> Episode { catalog.byID[episode.id] ?? episode }
    @Published private(set) var ordered: [Episode] = []
    // 正常下拉的进度由 refreshable 自己显示。只有空列表和错误提示需要跟随状态刷新。
    private(set) var refreshing = false {
        willSet {
            if feeds.isEmpty || notice != nil || syncError { objectWillChange.send() }
        }
    }
    @Published private(set) var notice: String?
    @Published private var pullFailed = false
    @Published private var pushFailed = false
    var syncError: Bool { pullFailed || pushFailed }
    @Published var newestFirst = !UserDefaults.standard.bool(forKey: "oldestFirst") {
        didSet {
            UserDefaults.standard.set(!newestFirst, forKey: "oldestFirst")
            reorder()
        }
    }
    @Published private(set) var current: Episode?
    struct CompletionUndo {
        let feedID: String
        let previous: [String: (record: ListeningRecord, rank: (Int, String))]
        let expires: Date
    }
    @Published private(set) var undo: CompletionUndo?
    private var undoTask: Task<Void, Never>?
    @Published var downloadLatest = UserDefaults.standard.bool(forKey: "downloadLatest") {
        didSet {
            defaults.set(downloadLatest, forKey: "downloadLatest")
            LatestRefresh.schedule(enabled: needsBackgroundRefresh)
            if !refreshing { downloadLatestEpisodes() }
        }
    }
    @Published var latestCount = UserDefaults.standard.integer(forKey: "latestCount") {
        didSet {
            defaults.set(latestCount, forKey: "latestCount")
            if !refreshing { downloadLatestEpisodes() }
        }
    }
    @Published var keepFinishedHours = UserDefaults.standard.integer(forKey: "keepFinishedHours") {
        didSet {
            defaults.set(keepFinishedHours, forKey: "keepFinishedHours")
            LatestRefresh.schedule(enabled: needsBackgroundRefresh)
            cleanFinishedItems()
        }
    }
    @Published var unpinDays = UserDefaults.standard.integer(forKey: "unpinDays") {
        didSet {
            defaults.set(unpinDays, forKey: "unpinDays")
            LatestRefresh.schedule(enabled: needsBackgroundRefresh)
            cleanFinishedItems()
        }
    }
    var needsBackgroundRefresh: Bool { downloadLatest || keepFinishedHours > 0 || unpinDays > 0 }
    private var cleanupTask: Task<Void, Never>?

    private(set) var history: SyncDocument
    private var clock: Int
    private var lastRefresh = Date.distantPast
    private var loaded = false
    private var pendingPush: Task<Void, Never>?
    private var pushing = false
    private var plan = QueuePlan()
    @Published private(set) var upcoming: [Episode] = []
    private(set) var manualCount = 0
    @Published private(set) var queueNotice: String?
    private var noticeTask: Task<Void, Never>?
    private var queueFeed: String?
    private var offlineQueue = false
    private var pinnedQueue = false
    private var latestQueue = false
    private var favoritesQueue = false
    @Published private(set) var favorites: [Episode] = []
    private var favoriteIDs = Set<String>()
    private var queueSearch = ""
    private var automaticID: String?
    private let defaults = UserDefaults.standard
    private static let historyKey = "podcast.native.history"

    init() {
        let saved = UserDefaults.standard.data(forKey: Self.historyKey)
        history = saved.flatMap { try? JSONDecoder().decode(SyncDocument.self, from: $0) } ?? SyncDocument()
        clock = history.maxVersion
        now = NowPlaying(player.snapshot)
        current = player.snapshot.episode
        player.setSpeed(history.playback.speed)
        player.source = { [weak self] episode in
            guard let self else { return nil }
            if let local = self.downloads.localURL(episode.id) { return local }
            guard !self.offlineQueue else { return nil }
            return episode.remote(pinned: self.pinned(episode))
        }
        downloads.onReady = { [weak self] id in
            guard let self else { return }
            self.player.preferDownload(for: id)
            if self.offlineQueue { self.updateQueue() }
            if self.history.progress[id]?.finished == true { self.cleanFinishedItems() }
        }
        player.onChange = { [weak self] in self?.receivePlayback() }
        pinnedQueue = defaults.bool(forKey: "pinnedQueue") || defaults.bool(forKey: "savedQueue")
        defaults.set(pinnedQueue, forKey: "pinnedQueue")
        defaults.removeObject(forKey: "savedQueue")
        favoritesQueue = defaults.bool(forKey: "favoritesQueue")
        if let data = defaults.data(forKey: "podcast.favorites") {
            favorites = (try? JSONDecoder().decode([Episode].self, from: data)) ?? []
            favoriteIDs = Set(favorites.map(\.id))
        }
        restorePins()
        offlineQueue = defaults.bool(forKey: "offlineQueue")
        queueFeed = defaults.string(forKey: "queueFeed")
        latestQueue = defaults.bool(forKey: "latestQueue")
        queueSearch = defaults.string(forKey: "queueSearch") ?? ""
        if current != nil, let data = defaults.data(forKey: "podcast.queue"),
           let saved = try? JSONDecoder().decode(QueuePlan.self, from: data) {
            plan = saved
        }
        receivePlayback()
        updateQueue()
    }

    func refreshIfNeeded() async {
        cleanFinishedItems()
        guard Date().timeIntervalSince(lastRefresh) > 60 else {
            downloads.retryPending()
            return
        }
        await refresh(force: false)
    }

    func refresh(force: Bool = true) async {
        guard !refreshing else { return }
        refreshing = true
        lastRefresh = Date()
        defer { refreshing = false }
        if !loaded {
            catalog = await Catalog.cached()
            loaded = true
            reorder()
            // 旧版本可能把已完播的单集留在播放器里。
            if let current, !now.state.playing, finished(current) || now.state.ended {
                player.advance()
            }
        }
        async let sync: Void = pull()
        do {
            if let updated = try await Catalog.load(force: force, previous: catalog) {
                catalog = updated
                reorder()
            }
            downloads.retryPending(episodes: catalog.byID, immediately: force)
            if notice != catalog.notice { notice = catalog.notice }
        } catch {
            notice = feeds.isEmpty ? "无法读取订阅，请检查网络连接" : "无法更新订阅，正在显示本地列表"
            lastRefresh = .distantPast
        }
        await sync
        if !Task.isCancelled {
            cleanFinishedItems()
            downloadLatestEpisodes()
        }
    }

    private func downloadLatestEpisodes() {
        guard downloadLatest else { return }
        let removed = Set(defaults.stringArray(forKey: "podcast.removedDownloads") ?? [])
        for feed in feeds {
            let latest = feed.episodes.prefix(max(0, latestCount))
            for episode in latest where !finished(episode) && !removed.contains(episode.id)
                && downloads.items[episode.id] == nil {
                download(episode, automatic: true)
            }
        }
    }

    func cleanFinishedItems() {
        cleanupTask?.cancel()
        let nowDate = Date()
        var next: Date?
        if unpinDays > 0 {
            var changed = false
            for (id, pin) in history.pins ?? [:] where pin.on == 1 {
                guard let record = history.progress[id], record.finished,
                      let finishedAt = record.c ?? record.u, finishedAt > 0 else { continue }
                // 手动重新置顶已听过的内容，从这次置顶重新计时。
                let start = max(finishedAt, pin.u ?? 0) / 1000
                let deadline = Date(timeIntervalSince1970: start + Double(unpinDays) * 86400)
                if deadline <= nowDate {
                    history.pin(id, version: nextVersion())
                    changed = true
                } else {
                    next = min(next ?? deadline, deadline)
                }
            }
            if changed { commit(); reorder() }
        }
        var expired: [Download] = []
        for item in downloads.items.values where keepFinishedHours > 0 && item.ready {
            guard let record = history.progress[item.id], record.finished,
                  let milliseconds = record.c ?? record.u, milliseconds > 0 else { continue }
            // 手动重新下载听过的单集时，从这次下载开始保留。
            let completed = Date(timeIntervalSince1970: milliseconds / 1000)
            let deadline = max(completed, item.created).addingTimeInterval(Double(keepFinishedHours) * 3600)
            if deadline <= nowDate {
                if now.state.id == item.id && (now.state.playing || now.state.buffering) { continue }
                expired.append(item)
            } else {
                next = min(next ?? deadline, deadline)
            }
        }
        if !expired.isEmpty { removeDownloads(expired, manual: false) }
        if let next {
            let delay = min(next.timeIntervalSince(nowDate), 86400)
            cleanupTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return }
                self?.cleanFinishedItems()
            }
        }
    }

    private func pull() async {
        do {
            var seen = defaults.dictionary(forKey: "podcast.native.seen") as? [String: String] ?? [:]
            if defaults.data(forKey: Self.historyKey) == nil { seen = [:] }
            try await Server.pull(seen: seen, device: history.device ?? "") { [self] batch, version, stamps in
                let previous = current.flatMap { history.progress[$0.id] }
                let changes = history.merge(batch)
                clock = max(clock, version)
                if changes.any { save() }
                seen.merge(stamps) { _, new in new }
                defaults.set(seen, forKey: "podcast.native.seen")
                guard changes.any else { return }
                if changes.settings { player.setSpeed(history.playback.speed) }
                if changes.pins { reorder() }
                else {
                    if changes.completion { invalidateCompletion() }
                    if changes.progress { updateQueue() }
                    objectWillChange.send()
                }
                if let id = now.state.id, let record = history.progress[id],
                   record.rank > (previous?.rank ?? (-1, "")) {
                    if record.finished && previous?.finished != true { player.advance() }
                    else if !record.finished { player.restorePosition(record.p ?? 0) }
                }
            }
            if pullFailed { pullFailed = false }
        } catch { if !Task.isCancelled && !pullFailed { pullFailed = true } }
        if defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 1) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: Self.historyKey) }
    }

    private func commit(delay: UInt64 = 1) {
        save()
        defaults.set(true, forKey: "podcast.native.dirty")
        schedulePush(after: delay)
        objectWillChange.send()
    }

    private func schedulePush(after seconds: UInt64) {
        guard !pushing else { return }
        if seconds <= 1 { pendingPush?.cancel(); pendingPush = nil }
        guard pendingPush == nil else { return }
        pendingPush = Task {
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            pendingPush = nil
            pushing = true
            let version = clock
            do {
                try await Server.push(history)
                if pushFailed { pushFailed = false }
                if clock == version { defaults.set(false, forKey: "podcast.native.dirty") }
            } catch { pushFailed = true }
            pushing = false
            if clock != version { schedulePush(after: 1) }
        }
    }

    private func nextVersion() -> Int { clock += 1; return clock }
    func pinned(_ episode: Episode) -> Bool { history.pins?[episode.id]?.on == 1 }
    func finished(_ episode: Episode) -> Bool { history.progress[episode.id]?.finished == true }

    private struct EpisodeFilter: Hashable {
        let feed: String?
        let hideFinished: Bool
        let done: Bool
    }
    private var lists: [EpisodeFilter: [Episode]] = [:]
    private var remaining: [String: Int] = [:]
    private var latestCache: [Episode]?

    private func invalidateCompletion() {
        lists.removeAll()
        remaining.removeAll()
    }

    func unfinishedCount(_ feed: Feed) -> Int {
        if let count = remaining[feed.id] { return count }
        let count = feed.episodes.lazy.filter { !self.finished($0) }.count
        remaining[feed.id] = count
        return count
    }

    func episodes(feed: String?, hideFinished: Bool, done: Bool) -> [Episode] {
        if feed == nil && !hideFinished && !done { return ordered }
        let key = EpisodeFilter(feed: feed, hideFinished: hideFinished, done: done)
        if let cached = lists[key] { return cached }
        var result: [Episode]
        if let feed {
            let pins = pinnedEpisodes.filter { $0.feed == feed }
            let episodes = catalog.byFeed[feed]?.episodes ?? []
            let base = newestFirst ? episodes : episodes.sorted { $0.published < $1.published }
            result = pins.isEmpty ? base : pins + base.filter { !pinned($0) }
        } else {
            result = ordered
        }
        if done || hideFinished { result = result.filter { finished($0) == done } }
        if done {
            let records = history.progress
            result.sort { (records[$0.id]?.c ?? 0) > (records[$1.id]?.c ?? 0) }
        }
        lists[key] = result
        return result
    }

    private func reorder() {
        // 只排置顶的小集合，保留已下架节目的本地快照。
        let pins = history.pins ?? [:]
        let saved = Dictionary(pinnedEpisodes.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let active = pins.compactMap { id, record in
            record.on == 1 ? catalog.byID[id] ?? saved[id] : nil
        }.sorted { a, b in
            let x = pins[a.id]?.rank, y = pins[b.id]?.rank
            guard let x, let y, x != y else { return a.id < b.id }
            return x < y
        }
        pinnedEpisodes = active
        defaults.set(try? JSONEncoder().encode(active), forKey: "podcast.pinnedEpisodes")
        invalidateCompletion()
        latestCache = nil
        let base = newestFirst ? catalog.newest : catalog.oldest
        ordered = active.isEmpty ? base : active + base.filter { pins[$0.id]?.on != 1 }
        if !favorites.isEmpty {
            let updated = favorites.map(latestVersion)
            if updated != favorites {
                favorites = updated
                defaults.set(try? JSONEncoder().encode(updated), forKey: "podcast.favorites")
            }
        }
        updateQueue()
    }

    private func restorePins() {
        let decoder = JSONDecoder()
        if let cache = defaults.data(forKey: "podcast.pinnedEpisodes") {
            pinnedEpisodes = (try? decoder.decode([Episode].self, from: cache)) ?? []
        }
        // 尚未迁移的旧收藏只导入独立收藏，不改现有置顶。
        guard let data = defaults.data(forKey: "podcast.savedEpisodes"),
              let favorites = try? decoder.decode([Episode].self, from: data) else { return }
        for episode in favorites {
            if favoriteIDs.insert(episode.id).inserted { self.favorites.append(episode) }
        }
        if let saved = try? JSONEncoder().encode(self.favorites) {
            defaults.set(saved, forKey: "podcast.favorites")
            defaults.removeObject(forKey: "podcast.savedEpisodes")
        }
    }

    func favorite(_ episode: Episode) -> Bool { favoriteIDs.contains(episode.id) }

    func toggleFavorite(_ episode: Episode) {
        if favoriteIDs.remove(episode.id) != nil {
            favorites.removeAll { $0.id == episode.id }
        } else {
            favoriteIDs.insert(episode.id)
            favorites.insert(episode, at: 0)
        }
        defaults.set(try? JSONEncoder().encode(favorites), forKey: "podcast.favorites")
        updateQueue()
    }

    func togglePin(_ episode: Episode) {
        history.pin(episode.id, version: nextVersion())
        if pinned(episode) {
            defaults.set(false, forKey: "collapsePins")
            pinnedEpisodes.append(episode)
        }
        commit()
        reorder()
        cleanFinishedItems()
    }

    var hasFinishedPins: Bool { pinnedEpisodes.contains(where: finished) }

    func unpinFinished() {
        let episodes = pinnedEpisodes.filter(finished)
        guard !episodes.isEmpty else { return }
        for episode in episodes where pinned(episode) {
            history.pin(episode.id, version: nextVersion())
        }
        commit()
        reorder()
    }

    func toggleDone(_ episode: Episode) {
        invalidateCompletion()
        dismissUndo()
        let done = !finished(episode)
        let at = episode.id == current?.id ? now.state.position : history.progress[episode.id]?.p ?? 0
        history.update(episode.id, position: done ? at : 0,
                       duration: episode.duration, finished: done, version: nextVersion())
        commit()
        updateQueue()
        if done && current?.id == episode.id { player.advance() }
        cleanFinishedItems()
    }

    func complete(_ feed: Feed) {
        invalidateCompletion()
        var previous = [String: (record: ListeningRecord, rank: (Int, String))]()
        for episode in feed.episodes where !finished(episode) {
            let old = history.progress[episode.id] ?? ListeningRecord()
            history.update(episode.id, position: old.p ?? 0, duration: episode.duration, finished: true, version: nextVersion())
            if let rank = history.progress[episode.id]?.rank { previous[episode.id] = (old, rank) }
        }
        guard !previous.isEmpty else { return }
        dismissUndo()
        undo = CompletionUndo(feedID: feed.id, previous: previous,
                              expires: Date(timeIntervalSinceNow: 6))
        undoTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
            self?.dismissUndo()
        }
        commit()
        updateQueue()
        if let current, previous[current.id] != nil { player.advance() }
        cleanFinishedItems()
    }

    func dismissUndo() {
        undoTask?.cancel()
        undoTask = nil
        if undo != nil { undo = nil }
    }

    func undoComplete() {
        invalidateCompletion()
        guard let undo else { return }
        dismissUndo()
        guard undo.expires > Date() else { return }
        for (id, old) in undo.previous {
            guard let record = history.progress[id], record.rank == old.rank else { continue }
            history.update(id, position: old.record.p ?? 0, duration: old.record.d ?? 0, finished: false, version: nextVersion())
        }
        commit()
        updateQueue()
        cleanFinishedItems()
    }

    func speed(_ speed: Double, presets: [Double]? = nil) {
        history.changeSpeed(speed, presets: presets, version: nextVersion())
        player.setSpeed(speed)
        commit()
    }

    private func receivePlayback() {
        let state = player.snapshot
        let changed = state.id != now.state.id
        let paused = now.state.playing && !state.playing
        now.state = state
        for entry in state.progress {
            let wasFinished = history.progress[entry.id]?.finished == true
            history.update(entry.id, position: entry.position, duration: entry.duration,
                           finished: entry.finished || history.progress[entry.id]?.f == 1, version: nextVersion())
            if wasFinished != history.progress[entry.id]?.finished { invalidateCompletion() }
        }
        if let last = state.progress.last {
            commit(delay: paused || changed || last.finished ? 1 : 20)
            player.acknowledge(last.revision)
        } else if paused && defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 1) }
        if changed {
            current = state.episode
            selected(state.id)
            updateQueue()
        }
        // 与网页端共用 98% 完播规则。自然结束已切到下一集，旧书签不能再次切集。
        if state.progress.contains(where: { $0.id == state.id && $0.finished }) {
            updateQueue()
            player.advance()
            return
        }
        if paused || changed || state.progress.contains(where: { $0.finished }) { cleanFinishedItems() }
        if state.playing, !state.buffering, let episode = state.episode, automaticID != episode.id,
           defaults.bool(forKey: "automaticDownload") {
            automaticID = episode.id
            download(episode, automatic: true)
        }
    }

    func checkpoint() {
        player.checkpoint()
        receivePlayback()
        dismissUndo()
        if defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 0) }
    }

    func toggle() {
        if now.state.playing { player.pause() } else { player.play() }
    }

    func play(_ episode: Episode, feed: String? = nil, offline: Bool = false, pinsOnly: Bool = false,
              latest: Bool = false, search: String = "", favoritesOnly: Bool = false) {
        if episode.id == now.state.id && !now.state.ended {
            toggle()
            return
        }
        let retained = plan.manual.filter { $0.id != episode.id && (!offline || downloads.items[$0.id]?.ready == true) }
        plan = QueuePlan(manual: retained, anchor: episode.id)
        configureSource(feed: feed, offline: offline, pinsOnly: pinsOnly, latest: latest, search: search, favoritesOnly: favoritesOnly)
        player.load(resuming(episode), speed: history.playback.speed)
    }

    private func configureSource(feed: String? = nil, offline: Bool = false, pinsOnly: Bool = false,
                                 latest: Bool = false, search: String = "", favoritesOnly: Bool = false) {
        favoritesQueue = favoritesOnly
        defaults.set(favoritesOnly, forKey: "favoritesQueue")
        latestQueue = latest
        queueSearch = search
        defaults.set(latest, forKey: "latestQueue")
        defaults.set(search, forKey: "queueSearch")
        pinnedQueue = pinsOnly
        defaults.set(pinsOnly, forKey: "pinnedQueue")
        queueFeed = feed
        offlineQueue = offline
        defaults.set(feed, forKey: "queueFeed")
        defaults.set(offline, forKey: "offlineQueue")
    }

    private func resuming(_ episode: Episode) -> Episode {
        episode.at(finished(episode) ? 0 : history.progress[episode.id]?.p ?? 0)
    }

    func download(_ episode: Episode, automatic: Bool = false) {
        // 任务可能来自旧订阅缓存；手动重试时使用同一单集最新的音频地址。
        let source = downloads.items[episode.id]?.error != nil
            ? latestVersion(of: episode) : episode
        downloads.start(source, pinned: pinned(source), automatic: automatic)
    }

    func remove(_ item: Download) {
        removeDownloads([item])
    }

    func removeDownloads(_ items: [Download], manual: Bool = true) {
        var removed = Set<String>()
        for item in items {
            downloads.remove(item)
            guard downloads.items[item.id] == nil else { continue }
            removed.insert(item.id)
            if item.ready && current?.id == item.id {
                if offlineQueue { player.clear() }
                else { player.downloadRemoved(for: item.id) }
            }
        }
        guard !removed.isEmpty else { return }
        if offlineQueue { updateQueue() }
        if manual {
            let key = "podcast.removedDownloads"
            removed.formUnion(defaults.stringArray(forKey: key) ?? [])
            defaults.set(Array(removed), forKey: key)
        }
    }

    var latestEpisodes: [Episode] {
        guard !pinnedEpisodes.isEmpty else { return catalog.newest }
        if let latestCache { return latestCache }
        let result = ordered.sorted { $0.published > $1.published }
        latestCache = result
        return result
    }

    // 手动安排的单集优先，播完再回到原列表。插播不能改变原列表的起点。
    private struct QueuePlan: Codable {
        var manual: [Episode] = []
        var anchor: String?
        var excluded: Set<String> = []
        var stopAfterManual = false
    }

    private func saveQueue() {
        defaults.set(try? JSONEncoder().encode(plan), forKey: "podcast.queue")
    }

    private func selected(_ id: String?) {
        guard let id else {
            plan = QueuePlan()
            saveQueue()
            return
        }
        if plan.manual.contains(where: { $0.id == id }) {
            plan.manual.removeAll { $0.id == id }
            plan.excluded.insert(id)
        } else {
            plan.anchor = id
        }
        saveQueue()
    }

    func canEnqueue(episode: Episode) -> Bool {
        episode.isPlayable && episode.id != current?.id && !finished(episode)
            && (!offlineQueue || current == nil || downloads.items[episode.id]?.ready == true)
    }

    func enqueue(_ episode: Episode, next: Bool) {
        guard canEnqueue(episode: episode) else { return }
        if current == nil {
            configureSource()
            plan = QueuePlan(stopAfterManual: true)
            player.prepare(resuming(episode))
        } else {
            plan.manual.removeAll { $0.id == episode.id }
            if next { plan.manual.insert(episode, at: 0) }
            else { plan.manual.append(episode) }
            saveQueue()
            updateQueue()
        }
        queueNotice = next ? "已设为下一集" : "已添加到待播清单"
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_800_000_000) } catch { return }
            self?.queueNotice = nil
        }
    }

    func playPlaylist(_ episodes: [Episode], startingAt episode: Episode) {
        guard let index = episodes.firstIndex(where: { $0.id == episode.id }) else { return }
        configureSource()
        plan = QueuePlan(manual: Array(episodes.dropFirst(index + 1)), stopAfterManual: true)
        saveQueue()
        player.load(resuming(episode), speed: history.playback.speed)
        updateQueue()
    }

    func playUpcoming(_ episode: Episode) {
        guard upcoming.contains(where: { $0.id == episode.id }) else { return }
        player.load(resuming(episode), speed: history.playback.speed)
    }

    func skipToNext() {
        guard !upcoming.isEmpty else { return }
        player.checkpoint()
        player.advance()
    }

    func moveUpcoming(from offsets: IndexSet, to destination: Int) {
        guard offsets.allSatisfy(upcoming.indices.contains), (0...upcoming.count).contains(destination) else { return }
        var edited = upcoming
        edited.move(fromOffsets: offsets, toOffset: destination)
        plan.manual = edited
        saveQueue()
        updateQueue()
    }

    func removeUpcoming(at offsets: IndexSet) {
        let removed = Set(offsets.filter(upcoming.indices.contains).map { upcoming[$0].id })
        plan.excluded.formUnion(removed)
        plan.manual.removeAll { removed.contains($0.id) }
        saveQueue()
        updateQueue()
    }

    func clearUpcoming() {
        plan = QueuePlan(stopAfterManual: true)
        saveQueue()
        updateQueue()
    }

    var continuesAfterQueue: Bool {
        get { !plan.stopAfterManual }
        set {
            plan.stopAfterManual = !newValue
            saveQueue()
            updateQueue()
        }
    }

    private func updateQueue() {
        guard let id = current?.id else {
            if !upcoming.isEmpty { upcoming = [] }
            manualCount = 0
            return
        }
        let before = plan.manual.count
        plan.manual.removeAll {
            $0.id == id || finished($0) || (offlineQueue && downloads.items[$0.id]?.ready != true)
        }
        if before != plan.manual.count { saveQueue() }
        var result = plan.manual
        manualCount = result.count
        if !plan.stopAfterManual && result.count < 20 {
            let source: [Episode]
            if offlineQueue { source = downloads.sections.ready.map(\.episode) }
            else if pinnedQueue { source = pinnedEpisodes }
            else if favoritesQueue { source = favorites }
            else if latestQueue { source = latestEpisodes }
            else if let queueFeed { source = episodes(feed: queueFeed, hideFinished: false, done: false) }
            else { source = ordered }
            if let index = source.firstIndex(where: { $0.id == (plan.anchor ?? id) }) {
                var seen = plan.excluded.union(result.map(\.id))
                seen.insert(id)
                for episode in source.dropFirst(index + 1) {
                    guard !seen.contains(episode.id), !finished(episode),
                          queueSearch.isEmpty || episode.title.localizedCaseInsensitiveContains(queueSearch) else { continue }
                    result.append(episode)
                    if result.count >= 20 { break }
                }
            }
        }
        upcoming = result.map(resuming)
        player.replaceQueue(after: id, with: upcoming)
    }
}
