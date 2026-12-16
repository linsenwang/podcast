import Foundation
import Combine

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

struct Feed: Identifiable, Codable {
    let id: String
    let title: String
    let episodes: [Episode]
    let err: String?
    var latest: Episode? { episodes.max { $0.published < $1.published } }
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

    static func cached() async -> [Feed] {
        (try? JSONDecoder().decode([Feed].self, from: Data(contentsOf: path))) ?? []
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

    static func load(force: Bool, previous: [Feed]) async throws -> [Feed] {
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
            if episodes.isEmpty { episodes = previous.first { $0.id == source.id }?.episodes ?? [] }
            feeds.append(Feed(id: source.id, title: title, episodes: episodes, err: source.err))
        }
        guard !feeds.isEmpty else { throw URLError(.cannotParseResponse) }
        try JSONEncoder().encode(feeds).write(to: path, options: .atomic)
        return feeds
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
    @Published private(set) var feeds: [Feed] = []
    @Published private(set) var ordered: [Episode] = []
    @Published private(set) var refreshing = false
    @Published private(set) var notice: String?
    @Published private(set) var syncError = false
    @Published var newestFirst = !UserDefaults.standard.bool(forKey: "oldestFirst") {
        didSet {
            UserDefaults.standard.set(!newestFirst, forKey: "oldestFirst")
            reorder()
        }
    }
    @Published var expanded = false
    @Published private(set) var current: Episode?
    @Published var undo: [String: ListeningRecord] = [:]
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
            cleanFinishedDownloads()
        }
    }
    var needsBackgroundRefresh: Bool { downloadLatest || keepFinishedHours > 0 }
    private var cleanupTask: Task<Void, Never>?

    private(set) var history: SyncDocument
    private var clock: Int
    private var lastRefresh = Date.distantPast
    private var loaded = false
    private var pendingPush: Task<Void, Never>?
    private var pushing = false
    private var queueFeed: String?
    private var offlineQueue = false
    private var pinnedQueue = false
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
            guard let self else { return episode.url }
            return self.downloads.localURL(episode.id) ?? episode.remote(pinned: self.pinned(episode))
        }
        downloads.onReady = { [weak self] id in
            self?.player.preferDownload(for: id)
            self?.updateQueue()
            self?.cleanFinishedDownloads()
        }
        player.onChange = { [weak self] in self?.receivePlayback() }
        pinnedQueue = defaults.bool(forKey: "pinnedQueue") || defaults.bool(forKey: "savedQueue")
        defaults.set(pinnedQueue, forKey: "pinnedQueue")
        defaults.removeObject(forKey: "savedQueue")
        restorePins()
        offlineQueue = defaults.bool(forKey: "offlineQueue")
        queueFeed = defaults.string(forKey: "queueFeed")
        receivePlayback()
    }

    func refreshIfNeeded() async {
        cleanFinishedDownloads()
        guard Date().timeIntervalSince(lastRefresh) > 60 else { return }
        await refresh(force: false)
    }

    func refresh(force: Bool = true) async {
        guard !refreshing else { return }
        refreshing = true
        lastRefresh = Date()
        defer { refreshing = false }
        if !loaded {
            feeds = await Catalog.cached()
            loaded = true
            reorder()
        }
        async let sync: Void = pull()
        do {
            feeds = try await Catalog.load(force: force, previous: feeds)
            let count = feeds.filter { !($0.err ?? "").isEmpty }.count
            notice = count > 0 ? "\(count) 个订阅更新失败，已保留上次内容" : nil
            reorder()
        } catch {
            notice = feeds.isEmpty ? "无法读取订阅，请检查网络连接" : "无法更新订阅，正在显示本地列表"
            lastRefresh = .distantPast
        }
        await sync
        if !Task.isCancelled {
            cleanFinishedDownloads()
            downloadLatestEpisodes()
        }
    }

    private func downloadLatestEpisodes() {
        guard downloadLatest else { return }
        let removed = Set(defaults.stringArray(forKey: "podcast.removedDownloads") ?? [])
        for feed in feeds {
            let latest = feed.episodes.sorted { $0.published > $1.published }.prefix(latestCount)
            for episode in latest where !finished(episode) && !removed.contains(episode.id)
                && downloads.items[episode.id] == nil {
                download(episode, automatic: true)
            }
        }
    }

    func cleanFinishedDownloads() {
        cleanupTask?.cancel()
        guard keepFinishedHours > 0 else { return }
        let nowDate = Date()
        var next: Date?
        for item in downloads.items.values where item.ready {
            guard let record = history.progress[item.id], record.finished,
                  let milliseconds = record.c ?? record.u, milliseconds > 0 else { continue }
            // 手动重新下载听过的单集时，从这次下载开始保留。
            let completed = Date(timeIntervalSince1970: milliseconds / 1000)
            let deadline = max(completed, item.created).addingTimeInterval(Double(keepFinishedHours) * 3600)
            if deadline <= nowDate {
                if now.state.id == item.id && (now.state.playing || now.state.buffering) { continue }
                removeDownload(item)
            } else {
                next = min(next ?? deadline, deadline)
            }
        }
        if let next {
            let delay = min(next.timeIntervalSince(nowDate), 86400)
            cleanupTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return }
                self?.cleanFinishedDownloads()
            }
        }
    }

    private func pull() async {
        do {
            var seen = defaults.dictionary(forKey: "podcast.native.seen") as? [String: String] ?? [:]
            if defaults.data(forKey: Self.historyKey) == nil { seen = [:] }
            try await Server.pull(seen: seen, device: history.device ?? "") { [self] batch, stamps in
                history.merge(batch)
                clock = max(clock, batch.maxVersion)
                save()
                seen.merge(stamps) { _, new in new }
                defaults.set(seen, forKey: "podcast.native.seen")
                player.setSpeed(history.playback.speed)
                if let id = now.state.id, let record = history.progress[id] {
                    player.restorePosition(record.finished ? 0 : record.p ?? 0)
                }
                reorder()
            }
            syncError = false
        } catch { syncError = true }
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
                if clock == version { defaults.set(false, forKey: "podcast.native.dirty") }
            } catch { syncError = true }
            pushing = false
            if clock != version { schedulePush(after: 1) }
        }
    }

    private func nextVersion() -> Int { clock += 1; return clock }
    func pinned(_ episode: Episode) -> Bool { history.pins?[episode.id]?.on == 1 }
    func finished(_ episode: Episode) -> Bool { history.progress[episode.id]?.finished == true }

    private func reorder() {
        let pins = history.pins?.filter { $0.value.on == 1 } ?? [:]
        var episodes = feeds.flatMap(\.episodes)
        // 源站下架后仍可通过本地保存的单集信息访问置顶和下载。
        let known = Set(episodes.map(\.id))
        episodes += pinnedEpisodes.filter { pins[$0.id] != nil && !known.contains($0.id) }
        let sorted = episodes.sorted { a, b in
            let x = pins[a.id]?.rank, y = pins[b.id]?.rank
            if let x, let y { return x == y ? a.id < b.id : x < y }
            if x != nil || y != nil { return x != nil }
            return newestFirst ? a.published > b.published : a.published < b.published
        }
        pinnedEpisodes = Array(sorted.prefix { pins[$0.id] != nil })
        defaults.set(try? JSONEncoder().encode(pinnedEpisodes), forKey: "podcast.pinnedEpisodes")
        ordered = sorted
        updateQueue()
    }

    private func restorePins() {
        let decoder = JSONDecoder()
        if let cache = defaults.data(forKey: "podcast.pinnedEpisodes") {
            pinnedEpisodes = (try? decoder.decode([Episode].self, from: cache)) ?? []
        }
        // 旧版本的本机收藏只合并一次，避免取消置顶后重启又被加回。
        guard let data = defaults.data(forKey: "podcast.savedEpisodes"),
              let favorites = try? decoder.decode([Episode].self, from: data) else { return }
        for episode in favorites {
            if !pinned(episode) { history.pin(episode.id, version: nextVersion()) }
            if !pinnedEpisodes.contains(where: { $0.id == episode.id }) { pinnedEpisodes.append(episode) }
        }
        commit()
        reorder()
        defaults.removeObject(forKey: "podcast.savedEpisodes")
    }

    func togglePin(_ episode: Episode) {
        history.pin(episode.id, version: nextVersion())
        if pinned(episode) {
            defaults.set(false, forKey: "collapsePins")
            pinnedEpisodes.append(episode)
        }
        commit()
        reorder()
    }

    var finishedPins: [Episode] { pinnedEpisodes.filter(finished) }

    func unpinFinished() {
        let episodes = finishedPins
        guard !episodes.isEmpty else { return }
        for episode in episodes where pinned(episode) {
            history.pin(episode.id, version: nextVersion())
        }
        commit()
        reorder()
    }

    func toggleDone(_ episode: Episode) {
        let done = !finished(episode)
        history.update(episode.id, position: done ? (history.progress[episode.id]?.p ?? 0) : 0,
                       duration: episode.duration, finished: done, version: nextVersion())
        commit()
        updateQueue()
        cleanFinishedDownloads()
    }

    func complete(_ feed: Feed) {
        var previous = [String: ListeningRecord]()
        for episode in feed.episodes where !finished(episode) {
            let old = history.progress[episode.id] ?? ListeningRecord()
            previous[episode.id] = old
            history.update(episode.id, position: old.p ?? 0, duration: episode.duration, finished: true, version: nextVersion())
        }
        undo = previous
        commit()
        updateQueue()
        cleanFinishedDownloads()
    }

    func undoComplete() {
        for (id, old) in undo where history.progress[id]?.finished == true {
            history.update(id, position: old.p ?? 0, duration: old.d ?? 0, finished: false, version: nextVersion())
        }
        undo = [:]
        commit()
        updateQueue()
        cleanFinishedDownloads()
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
            history.update(entry.id, position: entry.position, duration: entry.duration,
                           finished: entry.finished || history.progress[entry.id]?.f == 1, version: nextVersion())
        }
        if let last = state.progress.last {
            commit(delay: paused || changed || last.finished ? 1 : 20)
            player.acknowledge(last.revision)
        } else if paused && defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 1) }
        if changed {
            current = state.episode
            updateQueue()
        }
        if paused || changed || state.progress.contains(where: { $0.finished }) { cleanFinishedDownloads() }
        if state.playing, !state.buffering, let episode = state.episode, automaticID != episode.id,
           defaults.bool(forKey: "automaticDownload") {
            automaticID = episode.id
            download(episode, automatic: true)
        }
    }

    func checkpoint() {
        player.checkpoint()
        receivePlayback()
        if defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 0) }
    }

    func toggle() {
        if now.state.playing { player.pause() } else { player.play() }
    }

    func play(_ episode: Episode, feed: String? = nil, offline: Bool = false, pinsOnly: Bool = false) {
        pinnedQueue = pinsOnly
        defaults.set(pinsOnly, forKey: "pinnedQueue")
        queueFeed = feed
        offlineQueue = offline
        defaults.set(feed, forKey: "queueFeed")
        defaults.set(offline, forKey: "offlineQueue")
        if episode.id == now.state.id && !now.state.ended {
            toggle()
        } else {
            player.load(resuming(episode), speed: history.playback.speed)
        }
        updateQueue()
    }

    private func resuming(_ episode: Episode) -> Episode {
        episode.at(finished(episode) ? 0 : history.progress[episode.id]?.p ?? 0)
    }

    func download(_ episode: Episode, automatic: Bool = false) {
        downloads.start(episode, pinned: pinned(episode), automatic: automatic)
    }

    func remove(_ item: Download) {
        removeDownload(item)
        guard downloads.items[item.id] == nil else { return }
        let key = "podcast.removedDownloads"
        var removed = Set(defaults.stringArray(forKey: key) ?? [])
        removed.insert(item.id)
        defaults.set(Array(removed), forKey: key)
    }

    private func removeDownload(_ item: Download) {
        downloads.remove(item)
        if item.ready && downloads.items[item.id] == nil {
            player.downloadRemoved(for: item.id)
            updateQueue()
        }
    }

    private func updateQueue() {
        guard let id = now.state.id else { return }
        let source = offlineQueue ? downloads.ordered.filter(\.ready).map(\.episode) : (pinnedQueue ? pinnedEpisodes : ordered)
        guard let index = source.firstIndex(where: { $0.id == id }) else {
            player.replaceQueue(after: id, with: [])
            return
        }
        let next = source.dropFirst(index + 1).lazy.filter {
            (self.queueFeed == nil || $0.feed == self.queueFeed) && !self.finished($0)
        }
        player.replaceQueue(after: id, with: next.prefix(20).map(resuming))
    }
}
