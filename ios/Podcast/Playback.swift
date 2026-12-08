import AVFoundation
import MediaPlayer
import UIKit

struct Episode: Codable {
    let id: String
    let url: URL
    let title: String
    let artist: String
    let artwork: URL?
    let duration: Double
    let published: Double
    let position: Double

    var isPlayable: Bool {
        !id.isEmpty && url.host != nil && ["https", "http"].contains(url.scheme)
    }

    func at(_ position: Double) -> Episode {
        Episode(id: id, url: url, title: title, artist: artist, artwork: artwork,
                duration: duration, published: published, position: position)
    }
}

struct Bookmark: Codable {
    let id: String
    let position: Double
    let duration: Double
    let finished: Bool
    let revision: Int
}

struct PlaybackSnapshot: Encodable {
    let sequence: Int
    let id: String?
    let episode: Episode?
    let playing: Bool
    let ended: Bool
    let position: Double
    let duration: Double
    let error: String?
    let progress: [Bookmark]
}

@MainActor
final class Playback {
    private struct StoredState: Codable {
        var episode: Episode?
        var bookmarks: [String: Bookmark] = [:]
        var revision = 0
        var ended = false
    }

    private let storageKey = "podcast.native.playback"
    private let session = AVAudioSession.sharedInstance()
    private let nowPlaying = MPNowPlayingInfoCenter.default()
    private var player = AVPlayer()
    private var stored = StoredState()
    private var itemStatus: NSKeyValueObservation?
    private var itemDuration: NSKeyValueObservation?
    private var timeStatus: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObservers: [NSObjectProtocol] = []
    private var sessionObservers: [NSObjectProtocol] = []
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var artworkTask: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?
    private var queue: ArraySlice<Episode> = []
    private var seekTarget: Double?
    private var seekRevision = 0
    private var lastCheckpoint = Date.distantPast
    private var lastPosition: Double?
    private var interrupted = false
    private var resumeAfterInterruption = false
    private var rewindOnPlay = false
    private var published = false
    private var wantsPlayback = false
    private var speed: Float = 2
    private var playbackError: String?
    private var episode: Episode?
    private var ended = false
    var sequence = 0
    var onChange: (() -> Void)?

    init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let state = try? JSONDecoder().decode(StoredState.self, from: data) {
            stored = state
            episode = state.episode
            ended = state.ended
        }
        observePlayer()
        observeSession()
        configureRemoteCommands()
    }

    private var position: Double {
        if let seekTarget { return seekTarget }
        guard player.currentItem != nil else { return episode?.position ?? 0 }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : episode?.position ?? 0
    }

    private var actualDuration: Double? {
        guard let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else {
            return nil
        }
        return seconds
    }

    private var duration: Double {
        let declared = episode?.duration ?? 0
        if let actualDuration, declared <= 0 || actualDuration >= declared * 0.9 {
            return actualDuration
        }
        return declared
    }

    var snapshot: PlaybackSnapshot {
        PlaybackSnapshot(sequence: sequence, id: episode?.id, episode: episode, playing: wantsPlayback,
                         ended: ended, position: position, duration: duration, error: playbackError,
                         progress: stored.bookmarks.values.sorted { $0.revision < $1.revision })
    }

    func load(_ episode: Episode, speed: Double) {
        guard episode.isPlayable else {
            onChange?()
            return
        }
        checkpoint()
        queue = []
        setSpeed(speed)
        select(episode)
        start(rewind: false)
    }

    func replaceQueue(after id: String, with episodes: [Episode]) {
        guard episode?.id == id else { return }
        queue = episodes.filter { $0.isPlayable && $0.id != id }[...]
    }

    func play() {
        start(rewind: rewindOnPlay)
    }

    func pause() {
        pause(allowRewind: true)
    }

    func clear() {
        checkpoint()
        wantsPlayback = false
        resumeAfterInterruption = false
        player.pause()
        detachItem()
        episode = nil
        seekTarget = nil
        queue = []
        ended = false
        published = false
        playbackError = nil
        nowPlaying.nowPlayingInfo = nil
        persist()
        updateRemoteCommands()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        onChange?()
    }

    func seek(to seconds: Double) {
        guard episode != nil, seconds.isFinite else { return }
        let target = max(0, duration > 0 ? min(seconds, max(0, duration - 0.5)) : seconds)
        ended = false
        rewindOnPlay = false
        seekTarget = target
        applySeek()
        checkpoint()
        changed()
    }

    func setSpeed(_ value: Double) {
        guard value.isFinite, value > 0 else { return }
        speed = Float(min(max(value, 0.5), 4))
        if wantsPlayback && seekTarget == nil { player.rate = speed }
        publishNowPlaying()
    }

    func checkpoint() {
        saveBookmark()
    }

    func acknowledge(_ revision: Int) {
        let remaining = stored.bookmarks.filter { $0.value.revision > revision }
        guard remaining.count != stored.bookmarks.count else { return }
        stored.bookmarks = remaining
        persist()
    }

    private func select(_ episode: Episode) {
        wantsPlayback = false
        player.pause()
        detachItem()
        self.episode = episode
        ended = false
        playbackError = nil
        lastPosition = nil
        rewindOnPlay = false
        seekTarget = episode.position > 0 ? episode.position : nil
        persist()
        fetchArtwork(episode.artwork)
    }

    private func start(rewind: Bool) {
        guard let episode, !wantsPlayback else { onChange?(); return }
        playbackError = nil
        if ended {
            ended = false
            seekTarget = 0
        } else if rewind {
            seekTarget = max(0, position - 5)
        }
        rewindOnPlay = false
        do {
            try session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
            try session.setActive(true)
        } catch {
            fail("无法开启音频会话，点播放重试")
            return
        }
        interrupted = false
        resumeAfterInterruption = false
        wantsPlayback = true
        if player.currentItem == nil || player.currentItem?.status == .failed {
            let at = position
            detachItem()
            seekTarget = at > 0 ? at : nil
            attachItem(episode.url)
        }
        if seekTarget != nil { applySeek() }
        else { player.playImmediately(atRate: speed) }
        changed()
    }

    private func pause(allowRewind: Bool) {
        if wantsPlayback { rewindOnPlay = allowRewind }
        wantsPlayback = false
        resumeAfterInterruption = false
        player.pause()
        checkpoint()
        changed()
    }

    private func applySeek() {
        guard let target = seekTarget, let item = player.currentItem, item.status == .readyToPlay else { return }
        let clamped = actualDuration.map { min(target, max(0, $0 - 0.25)) } ?? target
        seekRevision += 1
        let revision = seekRevision
        player.pause()
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
            DispatchQueue.main.async {
                guard let self, self.seekRevision == revision, self.player.currentItem === item else { return }
                guard completed else { self.fail("无法跳到指定位置，点播放重试"); return }
                self.seekTarget = nil
                self.checkpoint()
                if self.wantsPlayback { self.player.playImmediately(atRate: self.speed) }
                self.changed()
            }
        }
    }

    private func attachItem(_ url: URL) {
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain
        player.replaceCurrentItem(with: item)
        itemStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.applySeek()
                    self.changed()
                case .failed:
                    self.fail("音频加载失败，点播放重试")
                default: break
                }
            }
        }
        itemDuration = item.observe(\.duration, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.player.currentItem === item else { return }
                self.changed()
            }
        }
        let center = NotificationCenter.default
        endObservers = [
            center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.player.currentItem === item else { return }
                    self.finish()
                }
            },
            center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.player.currentItem === item else { return }
                    self.fail("音频播放中断，点播放重试")
                }
            }
        ]
    }

    private func detachItem() {
        seekRevision += 1
        itemStatus = nil
        itemDuration = nil
        endObservers.forEach(NotificationCenter.default.removeObserver)
        endObservers = []
        player.replaceCurrentItem(with: nil)
    }

    private func finish() {
        guard let actualDuration, actualDuration >= (episode?.duration ?? 0) * 0.9 else {
            fail("音频提前结束，点播放重试")
            return
        }
        wantsPlayback = false
        ended = true
        seekTarget = nil
        saveBookmark(finished: true)
        if let next = queue.popFirst() {
            select(next)
            start(rewind: false)
        } else {
            player.pause()
            changed()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func fail(_ message: String) {
        wantsPlayback = false
        player.pause()
        checkpoint()
        let at = position
        detachItem()
        seekTarget = at > 0 ? at : nil
        playbackError = message
        changed()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observePlayer() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player.timeControlStatus == .playing, self.seekTarget == nil else { return }
                if Date().timeIntervalSince(self.lastCheckpoint) >= 5 { self.checkpoint() }
                self.onChange?()
            }
        }
        timeStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.player.timeControlStatus == .playing { self.published = true }
                self.changed()
            }
        }
    }

    private func saveBookmark(finished: Bool = false) {
        guard let episode, player.currentItem != nil || seekTarget != nil else { return }
        let at = finished ? duration : position
        if !finished, at == lastPosition { return }
        lastPosition = at
        lastCheckpoint = Date()
        stored.revision += 1
        stored.bookmarks[episode.id] = Bookmark(id: episode.id, position: at, duration: duration,
                                               finished: finished || (duration > 0 && at / duration >= 0.98),
                                               revision: stored.revision)
        persist()
    }

    private func persist() {
        stored.episode = episode?.at(position)
        stored.ended = ended
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func changed() {
        updateRemoteCommands()
        publishNowPlaying()
        onChange?()
    }

    private func publishNowPlaying() {
        guard published, let episode else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: episode.artist,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: min(position, duration > 0 ? duration : position),
            MPNowPlayingInfoPropertyDefaultPlaybackRate: speed,
            MPNowPlayingInfoPropertyPlaybackRate: player.timeControlStatus == .playing && seekTarget == nil ? speed : 0
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        nowPlaying.nowPlayingInfo = info
    }

    private func fetchArtwork(_ url: URL?) {
        artworkTask?.cancel()
        artwork = nil
        guard let url, ["https", "http"].contains(url.scheme) else { return }
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  !Task.isCancelled, let self, let image = UIImage(data: data) else { return }
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.publishNowPlaying()
        }
    }

    private func configureRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        commands.skipBackwardCommand.preferredIntervals = [10]
        commands.skipForwardCommand.preferredIntervals = [30]
        install(commands.playCommand) { player, _ in player.play() }
        install(commands.pauseCommand) { player, _ in player.pause() }
        install(commands.togglePlayPauseCommand) { player, _ in
            if player.wantsPlayback { player.pause() } else { player.play() }
        }
        install(commands.skipBackwardCommand) { player, event in
            player.seek(to: player.position - ((event as? MPSkipIntervalCommandEvent)?.interval ?? 10))
        }
        install(commands.skipForwardCommand) { player, event in
            player.seek(to: player.position + ((event as? MPSkipIntervalCommandEvent)?.interval ?? 30))
        }
        install(commands.changePlaybackPositionCommand) { player, event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { player.seek(to: event.positionTime) }
        }
        updateRemoteCommands()
    }

    private func install(_ command: MPRemoteCommand, action: @escaping (Playback, MPRemoteCommandEvent) -> Void) {
        let target = command.addTarget { [weak self] event in
            DispatchQueue.main.async {
                if let self, self.episode != nil { action(self, event) }
            }
            return .success
        }
        remoteTargets.append((command, target))
    }

    private func updateRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        let available = episode != nil
        commands.playCommand.isEnabled = available && !wantsPlayback
        commands.pauseCommand.isEnabled = available && wantsPlayback
        commands.togglePlayPauseCommand.isEnabled = available
        commands.skipBackwardCommand.isEnabled = available
        commands.skipForwardCommand.isEnabled = available
        commands.changePlaybackPositionCommand.isEnabled = available && duration > 0
    }

    private func observeSession() {
        let center = NotificationCenter.default
        sessionObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.handleInterruption(note) }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, self.wantsPlayback,
                          note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                    self.pause()
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetMediaServices() }
            }
        ]
    }

    private func resetMediaServices() {
        guard episode != nil else { return }
        fail("系统音频已重置，点播放继续")
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeStatus = nil
        player = AVPlayer()
        observePlayer()
    }

    private func handleInterruption(_ note: Notification) {
        guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: value) else { return }
        if type == .began {
            guard !interrupted else { return }
            interrupted = true
            let wasPlaying = wantsPlayback
            pause(allowRewind: false)
            resumeAfterInterruption = wasPlaying
        } else {
            interrupted = false
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = resumeAfterInterruption &&
                AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            resumeAfterInterruption = false
            if shouldResume { start(rewind: false) }
        }
    }
}
