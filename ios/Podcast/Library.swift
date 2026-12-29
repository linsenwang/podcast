import Foundation
import Combine
import SwiftUI

extension String {
    // 统一外部节目文案的分隔方式，保留原始数据、同步键和链接。
    var displayText: String { replacingOccurrences(of: "\u{00B7}", with: " ") }
}

// 先计算清理计划。后台唤醒时可只检查是否到期，核对完播状态后再按最新记录重新计算。
struct FinishedItemCleanup {
    private(set) var pins: [String] = []
    private(set) var downloads: [Download] = []
    private(set) var next: Date?
    var hasExpiredItems: Bool { !pins.isEmpty || !downloads.isEmpty }

    init(history: SyncDocument, downloads: [String: Download], active: String?, now: Date,
         unpinDays: Int, keepFinishedHours: Int) {
        func completed(_ id: String) -> Date? {
            guard let record = history.progress[id], record.finished,
                  let time = record.c ?? record.u, time > 0 else { return nil }
            return Date(timeIntervalSince1970: time / 1000)
        }

        // 手动重新置顶、下载已听完的内容时，从新操作开始计时。
        if unpinDays > 0 {
            for (id, pin) in history.pins ?? [:] where pin.on == 1 {
                guard let finished = completed(id) else { continue }
                let pinned = Date(timeIntervalSince1970: (pin.u ?? 0) / 1000)
                let deadline = max(finished, pinned).addingTimeInterval(Double(unpinDays) * 86400)
                if deadline <= now { pins.append(id) }
                else { next = min(next ?? deadline, deadline) }
            }
        }
        if keepFinishedHours > 0 {
            for item in downloads.values where item.ready {
                guard let finished = completed(item.id) else { continue }
                let deadline = max(finished, item.created).addingTimeInterval(Double(keepFinishedHours) * 3600)
                if deadline > now { next = min(next ?? deadline, deadline) }
                else if item.id != active { self.downloads.append(item) }
            }
        }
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
    private(set) var orderRevision = 0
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
        let manual: [Episode]
        let queueRevision: Int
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
    private var lastSuccessfulPull: Date?
    private var managedFeedsChanged = false
    private var loaded = false
    private var pendingPush: Task<Void, Never>?
    private var pushDue: Date?
    private var pushing = false
    private var changedDuringPush = false
    private var pushFailures = 0
    private var plan = QueuePlan()
    private var queueRevision = 0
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
    private lazy var writer = HistoryWriter { [defaults, player] data, revision in
        defaults.set(data, forKey: Library.historyKey)
        if let revision { player.acknowledge(revision) }
    }

    init() {
        let saved = UserDefaults.standard.data(forKey: Self.historyKey)
        let restored = SyncDocument.restoreLocal(saved)
        history = restored.history
        // 进度缓存不可读时需重新核对所有设备，不能把旧水位应用到空历史上。
        if !restored.intact { UserDefaults.standard.removeObject(forKey: "podcast.native.seen") }
        clock = history.maxVersion
        now = NowPlaying(player.snapshot)
        current = player.snapshot.episode
        player.setSpeed(history.playback.speed)
        player.metadata = { [weak self] episode in
            guard let self else { return episode }
            if let item = self.downloads.items[episode.id], item.ready { return item.episode }
            return self.latestVersion(of: episode)
        }
        player.source = { [weak self] episode in
            guard let self else { return nil }
            if let local = self.downloads.localURL(episode.id) { return local }
            guard !self.offlineQueue else { return nil }
            return self.latestVersion(of: episode).remote(pinned: self.pinned(episode))
        }
        downloads.onReady = { [weak self] id in
            guard let self else { return }
            if id == self.current?.id { self.player.refreshMetadata() }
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
        // 上次同步时本机播放器可能仍挂着音源，不会立即跳转。重启后再对齐已合并的进度。
        if let id = current?.id, let record = history.progress[id], !record.finished, !now.state.ended,
           let position = record.p, position != now.state.position {
            player.restorePosition(position)
        }
        updateQueue()
    }

    func refreshIfNeeded() async {
        guard !refreshing else { return }
        guard Date().timeIntervalSince(lastRefresh) > 60 else {
            cleanFinishedItems()
            downloads.retryPending()
            if defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 1) }
            return
        }
        await refresh(force: false)
    }

    func refreshManagedFeeds() async {
        // 启动刷新可能已拿到旧目录。合并期间重复的管理操作，结束后只补一次强刷。
        if refreshing { managedFeedsChanged = true }
        else { await refresh(force: true) }
    }

    func refresh(force: Bool = true) async {
        guard !refreshing else { return }
        refreshing = true
        lastRefresh = Date()
        let restoredID = loaded ? nil : current?.id
        if !loaded {
            catalog = await Catalog.cached()
            loaded = true
            reorder()
            player.refreshMetadata()
        }
        async let sync: Void = pull()
        do {
            if let updated = try await Catalog.load(force: force, previous: catalog) {
                catalog = updated
                reorder()
                player.refreshMetadata()
            }
            downloads.retryPending(episodes: catalog.byID, immediately: force)
            if notice != catalog.notice { notice = catalog.notice }
        } catch {
            lastRefresh = .distantPast
            if !Task.isCancelled {
                notice = feeds.isEmpty ? "无法读取订阅，请检查网络连接" : "无法更新订阅，正在显示本地列表"
            }
        }
        await sync
        lastSuccessfulPull = Task.isCancelled || pullFailed ? nil : Date()
        if Task.isCancelled { lastRefresh = .distantPast }
        refreshing = false
        if !Task.isCancelled {
            // 冷启动的旧完播记录可能已被其他设备撤销。等同步结束后再考虑跳过和清理。
            if let current, current.id == restoredID, !now.state.playing, finished(current) || now.state.ended {
                player.advance()
            }
            cleanFinishedItems()
            downloadLatestEpisodes()
        }
        if managedFeedsChanged {
            managedFeedsChanged = false
            Task { await refresh(force: true) }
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

    private func cleanupPlan(at date: Date) -> FinishedItemCleanup {
        let active = now.state.playing || now.state.buffering ? now.state.id : nil
        return FinishedItemCleanup(history: history, downloads: downloads.items, active: active, now: date,
                                   unpinDays: unpinDays, keepFinishedHours: keepFinishedHours)
    }

    var hasExpiredItems: Bool { cleanupPlan(at: Date()).hasExpiredItems }

    private func cleanFinishedItems() {
        guard !refreshing else { return }
        cleanupTask?.cancel()
        cleanupTask = nil
        // 旧完播可能已被另一台设备撤销。启动、取消或拉取不完整时先保留本机文件和置顶。
        guard let lastSuccessfulPull else { return }
        let date = Date()
        let plan = cleanupPlan(at: date)
        if plan.hasExpiredItems && abs(date.timeIntervalSince(lastSuccessfulPull)) > 60 {
            // 长时间播放中恰好到期时也要核对最新状态。没有到期项时不增加请求。
            cleanupTask = Task { [weak self] in
                guard let self, !Task.isCancelled, !refreshing else { return }
                cleanupTask = nil
                warmPodcastRoute()
                await refresh(force: false)
            }
            return
        }
        if !plan.pins.isEmpty {
            for id in plan.pins { history.pin(id, version: nextVersion()) }
            commit()
            reorder()
        }
        if !plan.downloads.isEmpty { removeDownloads(plan.downloads, manual: false) }
        if let next = plan.next {
            let delay = min(next.timeIntervalSince(date), 86400)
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
            try await Server.pull(seen: seen, device: history.device ?? "", observeVersion: { [self] in
                clock = max(clock, $0)
            }) { [self] batch, version, stamps in
                let previous = current.flatMap { history.progress[$0.id] }
                let changes = history.merge(batch)
                clock = max(clock, version)
                if changes.any { writer.save(history) }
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
        if !Task.isCancelled && defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 1) }
    }

    private func commit(bookmark: Int? = nil, duringPlayback: Bool = false) {
        writer.save(history, through: bookmark, deferred: duringPlayback)
        defaults.set(true, forKey: "podcast.native.dirty")
        if pushing { changedDuringPush = true }
        schedulePush(after: duringPlayback ? 20 : 1)
        // 当前行已订阅 NowPlaying，常规进度不需要让整份列表重新布局。
        if !duringPlayback { objectWillChange.send() }
    }

    private func schedulePush(after seconds: UInt64) {
        guard !pushing else { return }
        let deadline = Date(timeIntervalSinceNow: Double(seconds))
        if let pushDue, pushDue <= deadline { return }
        pendingPush?.cancel()
        pushDue = deadline
        pendingPush = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard let self, !Task.isCancelled else { return }
            pendingPush = nil
            pushDue = nil
            pushing = true
            changedDuringPush = false
            do {
                try await Server.push(history)
                pushFailures = 0
                if pushFailed { pushFailed = false }
                if !changedDuringPush { defaults.set(false, forKey: "podcast.native.dirty") }
            } catch {
                pushFailures += 1
                if !pushFailed { pushFailed = true }
            }
            pushing = false
            // 在暂停或退出前的最后一次上传也可能断网。有限次数重试，之后由新操作或回前台触发。
            let delays: [UInt64] = [5, 20, 60]
            if pushFailures > 0 && pushFailures <= delays.count {
                schedulePush(after: delays[pushFailures - 1])
            } else if changedDuringPush {
                schedulePush(after: pushFailed ? 20 : 1)
            }
        }
    }

    private func nextVersion() -> Int {
        clock = SyncDocument.nextVersion(after: clock)
        return clock
    }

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
        orderRevision += 1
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
        let manual = plan.manual
        commit()
        updateQueue()
        undo = CompletionUndo(feedID: feed.id, previous: previous, expires: Date(timeIntervalSinceNow: 6),
                              manual: manual, queueRevision: queueRevision)
        undoTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
            self?.dismissUndo()
        }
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
        var restored = Set<String>()
        for (id, old) in undo.previous {
            guard let record = history.progress[id], record.rank == old.rank else { continue }
            history.update(id, position: old.record.p ?? 0, duration: old.record.d ?? 0, finished: false, version: nextVersion())
            restored.insert(id)
        }
        guard !restored.isEmpty else { return }
        // 只恢复本次完播移走的手排，不覆盖其后的切集、清空或重新排序。
        if queueRevision == undo.queueRevision && undo.manual.count > plan.manual.count {
            plan.manual = undo.manual.filter { undo.previous[$0.id] == nil || restored.contains($0.id) }
            saveQueue()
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
        let progress = state.progress.drop { $0.revision <= (writer.pendingRevision ?? -1) }
        var completionChanged = false
        for entry in progress {
            let wasFinished = history.progress[entry.id]?.finished == true
            history.update(entry.id, position: entry.position, duration: entry.duration,
                           finished: entry.finished || history.progress[entry.id]?.f == 1, version: nextVersion())
            if wasFinished != history.progress[entry.id]?.finished { completionChanged = true }
        }
        if completionChanged { invalidateCompletion() }
        if let last = progress.last {
            let ongoing = state.playing && !changed && !completionChanged && !last.finished && last.id == state.id
            commit(bookmark: last.revision, duringPlayback: ongoing)
        } else if paused && defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 1) }
        if changed {
            current = state.episode
            selected(state.id)
            updateQueue()
        } else if current != state.episode {
            current = state.episode
        }
        // 98% 书签只标记收听记录。自动连播由播放器收到实际结束通知后触发。
        if paused || changed || progress.contains(where: { $0.finished }) { cleanFinishedItems() }
        if state.playing, !state.buffering, let episode = state.episode, automaticID != episode.id,
           defaults.bool(forKey: "automaticDownload") {
            automaticID = episode.id
            guard !finished(episode), downloads.items[episode.id] == nil,
                  defaults.stringArray(forKey: "podcast.removedDownloads")?.contains(episode.id) != true else { return }
            download(episode, automatic: true)
        }
    }

    func checkpoint() {
        player.checkpoint()
        receivePlayback()
        if writer.pendingRevision != nil { writer.save(history) }
        dismissUndo()
        if defaults.bool(forKey: "podcast.native.dirty") { schedulePush(after: 0) }
    }

    func toggle() {
        if now.state.playing { player.pause() } else { player.play() }
    }

    func play(_ episode: Episode, feed: String? = nil, offline: Bool = false, pinsOnly: Bool = false,
              latest: Bool = false, search: String = "", favoritesOnly: Bool = false) {
        if episode.id == now.state.id && !now.state.ended {
            // 在「已下载」继续同一集也要切换队列，不能沿用在线列表自动播放下一集。
            if offline && !offlineQueue {
                configureSource(offline: true)
                plan.anchor = episode.id
                plan.removedAnchorDate = nil
                saveQueue()
                updateQueue()
                player.preferDownload(for: episode.id)
            }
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
        // 收藏、待播清单和旧下载任务可能仍指向已到期的音频地址。
        let source = latestVersion(of: episode)
        downloads.start(source, pinned: pinned(source), automatic: automatic)
    }

    func remove(_ item: Download) {
        removeDownloads([item])
    }

    func removeDownloads(_ items: [Download], manual: Bool = true) {
        var removed = Set<String>()
        for item in downloads.remove(items) {
            removed.insert(item.id)
            if item.ready && current?.id == item.id {
                if offlineQueue { player.clear() }
                else {
                    player.downloadRemoved(for: item.id)
                    player.refreshMetadata()
                }
            } else if offlineQueue && plan.anchor == item.id {
                // 正在插播时删除上一个下载，仍从它原来的时间位置继续离线列表。
                plan.removedAnchorDate = item.created
                saveQueue()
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
        var removedAnchorDate: Date?
        var excluded: Set<String> = []
        var stopAfterManual = false
    }

    private func saveQueue() {
        queueRevision += 1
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
            plan.removedAnchorDate = nil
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
            let start: Int?
            if let anchor = source.firstIndex(where: { $0.id == (plan.anchor ?? id) }) {
                start = anchor + 1
            } else if offlineQueue, let boundary = plan.removedAnchorDate {
                start = downloads.sections.ready.firstIndex { $0.created < boundary }
            } else {
                start = nil
            }
            if let start {
                var seen = plan.excluded.union(result.map(\.id))
                seen.insert(id)
                for episode in source.dropFirst(start) {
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
