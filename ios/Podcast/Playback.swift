import Accelerate
import AVFoundation
import MediaPlayer
import MediaToolbox
import UIKit

struct Episode: Codable, Identifiable, Equatable {
    let id: String
    let url: URL
    let title: String
    let artist: String
    let artwork: URL?
    let duration: Double
    let published: Double
    let position: Double

    var isPlayable: Bool {
        !id.isEmpty && url.hasWebAddress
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

struct PlaybackSnapshot {
    let id: String?
    let episode: Episode?
    let playing: Bool
    let buffering: Bool
    let ended: Bool
    let position: Double
    let duration: Double
    let volume: Float
    let mixesWithMusic: Bool
    let error: String?
    let progress: [Bookmark]

    var volumeLimit: Double { Double(PlaybackGain.maximum(mixing: mixesWithMusic)) }
}

// 播客使用固定增益，文件视频按音量动态调整。每条音轨独立保存增益，声道之间共用。
final class PlaybackGain {
    enum Mode {
        case fixed(Float)
        case leveling
    }

    static func maximum(mixing: Bool) -> Float { mixing ? 3 : 1 }

    private let lock = NSLock()
    private var mode: Mode = .fixed(1)

    func update(_ mode: Mode) {
        lock.lock()
        self.mode = mode
        lock.unlock()
    }

    final class TapState {
        private let control: PlaybackGain
        private var mode: Mode = .fixed(1)
        private var gain: Float = 1
        private var sampleRate: Float = 0

        init(_ control: PlaybackGain) { self.control = control }

        func prepare(_ format: AudioStreamBasicDescription) {
            let supported = format.mFormatID == kAudioFormatLinearPCM
                && format.mBitsPerChannel == 32
                && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
                && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
            sampleRate = supported ? Float(format.mSampleRate) : 0
            gain = 1
        }

        func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: CMItemCount) {
            guard sampleRate > 0, frames > 0 else { return }
            // 渲染线程不能等待 UI 写入音量，下一个音频块再读取即可。
            if control.lock.try() {
                mode = control.mode
                control.lock.unlock()
            }
            let audio = UnsafeMutableAudioBufferListPointer(buffers)
            let start: Float
            switch mode {
            case .fixed(let value):
                gain = value
                guard value > 1 else { return }
                start = value
            case .leveling:
                start = gain
                gain = nextGain(audio, frames: frames)
            }
            let step = (gain - start) / Float(frames)
            for buffer in audio {
                guard let data = buffer.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                let channels = Int(buffer.mNumberChannels)
                guard channels > 0 else { continue }
                let count = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride / channels)
                for frame in 0..<count {
                    let scale = start + step * Float(frame + 1)
                    for channel in 0..<channels {
                        let index = frame * channels + channel
                        samples[index] = Self.limit(samples[index] * scale)
                    }
                }
            }
        }

        private func nextGain(_ audio: UnsafeMutableAudioBufferListPointer, frames: Int) -> Float {
            var energy: Float = 0
            var count = 0
            for buffer in audio {
                guard let data = buffer.mData else { continue }
                let n = min(frames * Int(buffer.mNumberChannels), Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
                guard n > 0 else { continue }
                var sum: Float = 0
                vDSP_svesq(data.assumingMemoryBound(to: Float.self), 1, &sum, vDSP_Length(n))
                energy += sum
                count += n
            }
            guard count > 0, energy.isFinite else { return gain }
            // 以约 -18 dBFS 为中心做 2:1 压缩。近乎静音时回到原声，避免持续放大底噪。
            let rms = sqrt(energy / Float(count))
            let target: Float = rms < 0.004 ? 1 : min(3, sqrt(0.125 / rms))
            // 快速压低突发响声，缓慢恢复，块内逐帧插值以免增益跳变。
            let seconds: Float = target < gain ? 0.012 : 0.4
            return target + (gain - target) * exp(-Float(frames) / (sampleRate * seconds))
        }

        private static func limit(_ sample: Float) -> Float {
            let magnitude = abs(sample)
            guard magnitude > 0.8 else { return sample }
            // 软限幅，避免放大后直接削平峰值。
            let excess = magnitude - 0.8
            let limited = 0.8 + 0.2 * (excess / (0.2 + excess))
            return sample < 0 ? -limited : limited
        }
    }

    @MainActor
    func install(on player: AVPlayer) async {
        guard !Task.isCancelled, let item = player.currentItem, item.audioMix == nil,
              let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
              !Task.isCancelled, player.currentItem === item else { return }
        let inputs = tracks.compactMap { mixInput(for: $0) }
        guard !inputs.isEmpty else { return }
        let mix = AVMutableAudioMix()
        mix.inputParameters = inputs
        item.audioMix = mix
    }

    private func mixInput(for track: AVAssetTrack) -> AVMutableAudioMixInputParameters? {
        let state = TapState(self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(state).toOpaque(),
            init: { _, info, storage in
                guard let info else { return }
                storage.pointee = Unmanaged<TapState>.fromOpaque(info).retain().toOpaque()
            },
            finalize: { tap in Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    .prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                framesOut.pointee = 0
                flagsOut.pointee = 0
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut) == noErr else {
                    framesOut.pointee = 0
                    return
                }
                Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    .process(buffers, frames: framesOut.pointee)
            }
        )
        var tap: MTAudioProcessingTap?
        let status = withExtendedLifetime(state) {
            MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        }
        guard status == noErr, let tap else { return nil }
        let input = AVMutableAudioMixInputParameters(track: track)
        input.audioTapProcessor = tap
        return input
    }
}

// 每个回调令牌与注册它的对象一起释放。重置音频服务时尤其要从原 AVPlayer 上移除计时器。
private final class PlaybackObservers {
    var time: (player: AVPlayer, token: Any)?
    var endObservers: [NSObjectProtocol] = []
    var sessionObservers: [NSObjectProtocol] = []
    var videoTimeJump: NSObjectProtocol?
    var remoteTargets: [(MPRemoteCommand, Any)] = []

    func removeTimeObserver() {
        if let time { time.player.removeTimeObserver(time.token) }
        time = nil
    }

    func removeEndObservers() {
        endObservers.forEach(NotificationCenter.default.removeObserver)
        endObservers.removeAll()
    }

    func removeVideoJump() {
        if let videoTimeJump { NotificationCenter.default.removeObserver(videoTimeJump) }
        videoTimeJump = nil
    }

    func removeRemoteTargets() {
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
    }

    deinit {
        removeTimeObserver()
        removeEndObservers()
        removeVideoJump()
        removeRemoteTargets()
        sessionObservers.forEach(NotificationCenter.default.removeObserver)
    }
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
    private let volumeKey = "podcast.native.volume"
    private let mixingKey = "podcast.native.mixWithMusic"
    private let defaults: UserDefaults
    private let session: AVAudioSession?
    private let nowPlaying: MPNowPlayingInfoCenter?
    private let gain = PlaybackGain()
    private var player = AVPlayer()
    private var stored = StoredState()
    private var itemStatus: NSKeyValueObservation?
    private var itemDuration: NSKeyValueObservation?
    private var timeStatus: NSKeyValueObservation?
    private let observers = PlaybackObservers()
    private weak var activeVideo: AVPlayer?
    private var readerVideo: (title: String, artist: String, rate: Float)?
    private var videoSeekTarget: (seconds: Double, id: UUID)?
    private var videoObservations: [NSKeyValueObservation] = []
    private var remoteRevision = 0
    private var artworkTask: Task<Void, Never>?
    private var audioMixTask: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?
    private var queue: ArraySlice<Episode> = []
    private var seekTarget: Double?
    private var seekRevision = 0
    private var lastCheckpoint = Date.distantPast
    private var lastPosition: Double?
    private var interrupted = false
    private var resumeAfterInterruption = false
    private enum ResumeMode { case normal, rewind, manualSeek }
    private var resumeMode = ResumeMode.normal
    private var published = false
    private var loadTask: Task<Void, Never>?
    // 从选定音源到卸载单集一直保留，包括等待重试、尚未创建 AVPlayerItem 的时间。
    private var activeSource: (url: URL, duration: Double)?
    private var loadRetries = 0
    private var wantsPlayback = false {
        didSet { if !wantsPlayback { loadTask?.cancel() } }
    }
    private var speed: Float = 2
    private var volume: Float = 1
    private var mixesWithMusic: Bool
    private var playbackError: String?
    private var episode: Episode?
    private var ended = false
    var metadata: (Episode) -> Episode = { $0 }
    var source: (Episode) -> URL? = { $0.url }
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard, session: AVAudioSession? = .sharedInstance()) {
        self.defaults = defaults
        self.session = session
        nowPlaying = session == nil ? nil : .default()
        mixesWithMusic = defaults.bool(forKey: mixingKey)
        if let savedVolume = defaults.object(forKey: volumeKey) as? NSNumber,
           (0...PlaybackGain.maximum(mixing: true)).contains(savedVolume.floatValue) {
            volume = savedVolume.floatValue
        }
        applyVolume()
        if let data = defaults.data(forKey: storageKey),
           let state = try? JSONDecoder().decode(StoredState.self, from: data) {
            stored = state
            episode = state.episode
            lastPosition = episode?.position
            ended = state.ended
        }
        observePlayer()
        if session != nil { observeSession() }
        configureRemoteCommands()
    }

    deinit {
        loadTask?.cancel()
        artworkTask?.cancel()
        audioMixTask?.cancel()
    }

    private var position: Double {
        if let seekTarget { return seekTarget }
        guard player.currentItem != nil else { return episode?.position ?? 0 }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : lastPosition ?? episode?.position ?? 0
    }

    private var actualDuration: Double? {
        guard let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else {
            return nil
        }
        return seconds
    }

    // 刷新目录后同一 ID 的地址可能指向新版音频。旧音源仍按开始播放时的时长判断是否完整。
    private var declaredDuration: Double { activeSource?.duration ?? episode?.duration ?? 0 }

    private var duration: Double {
        let declared = declaredDuration
        if let actualDuration, declared <= 0 || actualDuration >= declared * 0.9 {
            return actualDuration
        }
        return declared
    }

    var snapshot: PlaybackSnapshot {
        PlaybackSnapshot(id: episode?.id, episode: episode, playing: wantsPlayback,
                         buffering: wantsPlayback && player.timeControlStatus != .playing,
                         ended: ended, position: position, duration: duration, volume: volume,
                         mixesWithMusic: mixesWithMusic, error: playbackError,
                         progress: stored.bookmarks.values.sorted { $0.revision < $1.revision })
    }

    func prepare(_ episode: Episode) {
        guard self.episode == nil, episode.isPlayable else { return }
        select(episode)
        changed()
    }

    func load(_ episode: Episode, speed: Double) {
        guard episode.isPlayable else {
            onChange?()
            return
        }
        checkpoint()
        queue = []
        select(episode)
        setSpeed(speed)
        start(rewind: false)
    }

    func replaceQueue(after id: String, with episodes: [Episode]) {
        guard episode?.id == id else { return }
        queue = episodes.filter { $0.isPlayable && $0.id != id }[...]
        updateRemoteCommands()
    }

    private func resolvedEpisode(_ episode: Episode) -> Episode {
        let latest = metadata(episode)
        guard latest.id == episode.id, latest.isPlayable else { return episode }
        return latest.at(episode.position)
    }

    // 仅更新单集快照，不替换已经加载的音源或移动播放进度。
    func refreshMetadata() {
        if updateMetadata() { changed() }
    }

    @discardableResult
    private func updateMetadata() -> Bool {
        guard let episode else { return false }
        let latest = resolvedEpisode(episode)
        guard latest != episode else { return false }
        self.episode = latest
        if latest.artwork != episode.artwork {
            resetArtwork(latest.artwork)
            if published || player.currentItem?.status == .readyToPlay { fetchArtwork(latest.artwork) }
        }
        persist()
        return true
    }

    // 保留远端地址作为持久身份，每次开播（包括自动连播和冷启动）重新解析本地文件。
    func preferDownload(for id: String) {
        guard let episode, episode.id == id, let activeSource,
              let local = source(episode), local.isFileURL, activeSource.url != local else { return }
        player.pause()
        detachItem(keepingPosition: true)
        loadRetries = 0
        if wantsPlayback { connectAndPlay(local) }
        else { updateMetadata(); changed() }
    }

    func downloadRemoved(for id: String) {
        guard episode?.id == id else { return }
        // 来电可能已卸载尚未就绪的本地文件，删除后不能在通话结束时自动切到网络。
        resumeAfterInterruption = false
        if activeSource?.url.isFileURL == true { pause(.downloadRemoved) }
    }

    func restorePosition(_ seconds: Double) {
        // Library 已比较两端的进度版本。普通暂停保留了旧 AVPlayerItem，下次开播应从新进度重连。
        // 手动跳转、通话中断和未落盘的本地书签仍优先。
        guard seconds.isFinite, seconds >= 0, let episode, !wantsPlayback, !interrupted,
              !resumeAfterInterruption, resumeMode != .manualSeek, stored.bookmarks[episode.id] == nil,
              player.currentItem == nil || seekTarget == nil else { return }
        detachItem()
        self.episode = episode.at(seconds)
        lastPosition = seconds
        resumeMode = .normal
        ended = false
        persist()
        changed()
    }

    func play() {
        start(rewind: resumeMode == .rewind)
    }

    func pause() {
        pause(.user)
    }

    func clear() {
        checkpoint()
        resetSelection()
    }

    private func resetSelection() {
        wantsPlayback = false
        resumeAfterInterruption = false
        player.pause()
        detachItem()
        artworkTask?.cancel()
        artwork = nil
        episode = nil
        queue = []
        ended = false
        published = false
        playbackError = nil
        if activeVideo == nil {
            nowPlaying?.nowPlayingInfo = nil
            try? session?.setActive(false, options: .notifyOthersOnDeactivation)
        }
        persist()
        updateRemoteCommands()
        onChange?()
    }

    // 连按时从上一次尚未完成的目标位置继续跳，避免重复落在同一点。
    func skip(by seconds: TimeInterval) {
        seek(to: position + seconds)
    }

    func seek(to seconds: Double) {
        guard episode != nil, seconds.isFinite else { return }
        let length = duration
        let target = max(0, length > 0 ? min(seconds, max(0, length - 0.5)) : seconds)
        ended = false
        resumeMode = .manualSeek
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

    func setVolume(_ value: Double) {
        guard value.isFinite else { return }
        let clamped = min(Float(max(value, 0)), PlaybackGain.maximum(mixing: mixesWithMusic))
        guard volume != clamped else { return }
        volume = clamped
        applyVolume()
        onChange?()
    }

    private func applyVolume() {
        volume = min(volume, PlaybackGain.maximum(mixing: mixesWithMusic))
        defaults.set(volume, forKey: volumeKey)
        player.volume = min(volume, 1)
        gain.update(.fixed(max(volume, 1)))
        prepareBoostIfNeeded()
    }

    // 普通音量直接交给 AVPlayer。第一次超过 100% 才读取音轨、安装处理回调，
    // 本集内继续拖动音量时复用同一个 tap，避免反复重建音频链路。
    private func prepareBoostIfNeeded() {
        guard volume > 1, audioMixTask == nil, player.currentItem != nil else { return }
        audioMixTask = Task { [gain, weak player] in
            if let player { await gain.install(on: player) }
        }
    }

    func setMixesWithMusic(_ enabled: Bool) {
        guard enabled != mixesWithMusic else { onChange?(); return }
        let wasPlaying = wantsPlayback
        defer {
            if wasPlaying && wantsPlayback && seekTarget == nil { player.playImmediately(atRate: speed) }
        }
        if wasPlaying {
            player.pause()
            try? session?.setActive(false, options: enabled ? .notifyOthersOnDeactivation : [])
            do {
                try activateSession(mixing: enabled)
            } catch {
                let message = "无法切换播放模式"
                do {
                    try activateSession(mixing: mixesWithMusic)
                    playbackError = message
                    changed()
                } catch {
                    fail(message + "，点播放重试")
                }
                return
            }
        } else if enabled && !interrupted && activeVideo == nil {
            try? session?.setActive(false, options: .notifyOthersOnDeactivation)
        }
        mixesWithMusic = enabled
        defaults.set(enabled, forKey: mixingKey)
        // 先撤掉额外增益，再恢复播放。低于 100% 的个人音量保持不变。
        applyVolume()
        playbackError = nil
        changed()
    }

    // 视频接管音频会话时，不能让锁屏的播放操作同时唤醒暂停的播客。
    func prepareVideo(_ video: AVPlayer) {
        if let previous = activeVideo, previous !== video { previous.pause() }
        if wantsPlayback { pause() }
        resumeAfterInterruption = false
        clearVideoObservers()
        activeVideo = video
        removeRemoteCommands()
        nowPlaying?.nowPlayingInfo = nil
        video.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        do {
            try session?.setCategory(.playback, mode: .moviePlayback, policy: .default, options: [])
            try session?.setActive(true)
        } catch { NSLog("无法激活视频音频会话 %@", error.localizedDescription) }
    }

    // 阅读视频由本应用发布媒体信息。SMB 预览沿用不带标题的入口。
    func prepareVideo(_ video: AVPlayer, title: String, artist: String) {
        guard activeVideo !== video || readerVideo == nil else { return }
        prepareVideo(video)
        readerVideo = (title.displayText, artist.displayText, 1)
        configureRemoteCommands()
        let refresh: @Sendable () -> Void = { [weak self, weak video] in
            DispatchQueue.main.async { [weak self, weak video] in
                guard let self, let video, self.activeVideo === video else { return }
                self.publishVideo(video)
            }
        }
        videoObservations = [
            video.observe(\.timeControlStatus, options: [.new]) { _, _ in refresh() },
            video.observe(\.rate, options: [.new]) { _, _ in refresh() }
        ]
        if let item = video.currentItem {
            videoObservations.append(item.observe(\.duration, options: [.new]) { _, _ in refresh() })
            observers.videoTimeJump = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemTimeJumped, object: item, queue: .main
            ) { _ in refresh() }
        }
        publishVideo(video)
    }

    private func clearVideoObservers() {
        readerVideo = nil
        videoSeekTarget = nil
        videoObservations.removeAll()
        observers.removeVideoJump()
    }

    private func publishVideo(_ video: AVPlayer) {
        if video.rate > 0 { readerVideo?.rate = video.rate }
        guard let readerVideo else { return }
        let time = videoSeekTarget?.seconds ?? video.currentTime().seconds
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: readerVideo.title,
            MPMediaItemPropertyArtist: readerVideo.artist,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time.isFinite ? max(0, time) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: readerVideo.rate,
            MPNowPlayingInfoPropertyPlaybackRate: video.timeControlStatus == .playing && videoSeekTarget == nil ? video.rate : 0
        ]
        if let duration = video.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        nowPlaying?.nowPlayingInfo = info
        updateRemoteCommands()
    }

    func finishVideo(_ video: AVPlayer) {
        guard activeVideo === video else { return }
        clearVideoObservers()
        removeRemoteCommands()
        activeVideo = nil
        nowPlaying?.nowPlayingInfo = nil
        if !wantsPlayback {
            try? session?.setActive(false, options: .notifyOthersOnDeactivation)
            try? configurePodcastSession(mixing: mixesWithMusic)
        }
        configureRemoteCommands()
        publishNowPlaying()
    }

    private func configurePodcastSession(mixing: Bool) throws {
        try session?.setCategory(.playback, mode: .spokenAudio,
                                 policy: mixing ? .default : .longFormAudio,
                                 options: mixing ? .mixWithOthers : [])
    }

    private func activateSession(mixing: Bool) throws {
        try configurePodcastSession(mixing: mixing)
        try session?.setActive(true)
    }

    func checkpoint() {
        saveBookmark(finished: ended)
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
        let episode = resolvedEpisode(episode)
        self.episode = episode
        ended = false
        playbackError = nil
        resumeMode = .normal
        // 暂停时的队列选择仅提供初始位置，不能冒充本地跳转覆盖其他设备的新进度。
        lastPosition = episode.position
        persist()
        resetArtwork(episode.artwork)
    }

    private func resetArtwork(_ url: URL?) {
        artworkTask?.cancel()
        artworkTask = nil
        artwork = url.flatMap(PodcastArtwork.cached).map { image in
            MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
    }

    private func start(rewind: Bool) {
        guard episode != nil, !wantsPlayback else { onChange?(); return }
        if let video = activeVideo {
            video.pause()
            finishVideo(video)
        }
        playbackError = nil
        if ended {
            ended = false
            seekTarget = 0
        } else if rewind {
            seekTarget = max(0, position - 5)
        }
        resumeMode = .normal
        do {
            try activateSession(mixing: mixesWithMusic)
        } catch {
            fail("无法开启音频会话，点播放重试")
            return
        }
        interrupted = false
        resumeAfterInterruption = false
        loadRetries = 0
        wantsPlayback = true
        if player.currentItem == nil || player.currentItem?.status == .failed {
            detachItem(keepingPosition: true)
            connectAndPlay()
            return
        }
        if seekTarget != nil { applySeek() }
        else { player.playImmediately(atRate: speed) }
        changed()
    }

    private enum PauseReason { case user, interruption, downloadRemoved }

    private func pause(_ reason: PauseReason) {
        resumeAfterInterruption = wantsPlayback && reason == .interruption
        guard wantsPlayback || reason == .downloadRemoved else { return }
        if wantsPlayback, resumeMode != .manualSeek || seekTarget == nil {
            resumeMode = reason == .user ? .rewind : .normal
        }
        wantsPlayback = false
        player.pause()
        if reason == .downloadRemoved || player.currentItem?.status != .readyToPlay {
            detachItem(keepingPosition: true)
        }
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
            DispatchQueue.main.async { [weak self] in
                guard let self, self.seekRevision == revision, self.player.currentItem === item else { return }
                guard completed else { self.fail("无法跳到指定位置，点播放重试"); return }
                self.seekTarget = nil
                self.checkpoint()
                if self.wantsPlayback { self.player.playImmediately(atRate: self.speed) }
                self.changed()
            }
        }
    }

    // 只处理启动阶段。暂停、切集或中断时取消等待，避免旧任务重新播放。
    private func retryLoad() {
        guard wantsPlayback else { return }
        guard loadRetries < 2 else {
            fail("音频加载失败，点播放重试")
            return
        }
        detachItem(keepingPosition: true)
        loadRetries += 1
        connectAndPlay()
    }

    private func connectAndPlay(_ preferred: URL? = nil) {
        guard let selected = episode else { return }
        let resolvedURL = preferred ?? source(selected)
        // source 会核对下载文件，若本地文件已丢失，需要改用线上单集的元数据。
        updateMetadata()
        guard let episode, let url = resolvedURL else {
            fail("下载文件不可用，请重新下载")
            return
        }
        activeSource = (url, episode.duration)
        if loadRetries > 0 && !url.isFileURL { warmPodcastRoute() }
        let delay = UInt64(loadRetries) * 500_000_000
        loadTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled, let self, self.wantsPlayback else { return }
            self.loadTask = nil
            if self.seekTarget == 0 { self.seekTarget = nil }
            self.attachItem(url)
            if self.seekTarget == nil { self.player.playImmediately(atRate: self.speed) }
        }
        changed()
    }

    private func attachItem(_ url: URL) {
        let item = AVPlayerItem(url: url)
        if !url.isFileURL { item.preferredForwardBufferDuration = 90 }
        item.audioTimePitchAlgorithm = .timeDomain
        player.replaceCurrentItem(with: item)
        prepareBoostIfNeeded()
        // 中继上获取音频元数据可能耗时几十秒。只在 AVPlayer 报错后重试，
        // 避免按固定秒数丢弃仍在传输的 Range 请求。
        itemStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            // 枚举状态的 KVO change.newValue 可能为空，应直接读取本次通知对应的状态。
            let status = item.status
            guard status != .unknown else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player.currentItem === item, item.status == status else { return }
                switch status {
                case .readyToPlay:
                    self.applySeek()
                    self.fetchArtwork(self.episode?.artwork)
                    self.changed()
                case .failed:
                    self.retryLoad()
                default: break
                }
            }
        }
        itemDuration = item.observe(\.duration, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player.currentItem === item else { return }
                self.changed()
            }
        }
        let center = NotificationCenter.default
        observers.endObservers = [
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

    private func detachItem(keepingPosition: Bool = false) {
        // 0 也是有效跳转目标。待播任务尚未挂载时清空它，会回到单集首次载入的位置。
        seekTarget = keepingPosition ? position : nil
        loadTask?.cancel()
        loadTask = nil
        activeSource = nil
        seekRevision += 1
        audioMixTask?.cancel()
        audioMixTask = nil
        itemStatus = nil
        itemDuration = nil
        observers.removeEndObservers()
        player.replaceCurrentItem(with: nil)
    }

    private func finish() {
        guard wantsPlayback, seekTarget == nil else { return }
        guard let actualDuration, actualDuration >= declaredDuration * 0.9 else {
            fail("音频提前结束，点播放重试")
            return
        }
        ended = true
        saveBookmark(finished: true)
        advance()
    }

    // 完播记录已经写入，切集时不能再用旧播放位置覆盖它。
    func advance() {
        guard let next = queue.popFirst() else {
            resetSelection()
            return
        }
        let autoplay = wantsPlayback
        resumeAfterInterruption = false
        select(next)
        if autoplay { start(rewind: false) }
        else { changed() }
    }

    private func fail(_ message: String) {
        wantsPlayback = false
        player.pause()
        checkpoint()
        detachItem(keepingPosition: true)
        playbackError = message
        if activeVideo == nil {
            try? session?.setActive(false, options: .notifyOthersOnDeactivation)
        }
        changed()
    }

    private func observePlayer() {
        let token = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.wantsPlayback, self.player.timeControlStatus == .playing, self.seekTarget == nil else { return }
                if Date().timeIntervalSince(self.lastCheckpoint) >= 5 { self.checkpoint() }
                self.onChange?()
            }
        }
        observers.time = (player, token)
        timeStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player === player else { return }
                if self.player.timeControlStatus == .playing { self.published = true }
                self.changed()
            }
        }
    }

    private func saveBookmark(finished: Bool = false) {
        guard let episode, player.currentItem != nil || seekTarget != nil else { return }
        let length = duration
        let at = finished ? length : position
        if !finished, at == lastPosition { return }
        lastPosition = at
        lastCheckpoint = Date()
        stored.revision += 1
        stored.bookmarks[episode.id] = Bookmark(id: episode.id, position: at, duration: length,
                                               finished: finished || (length > 0 && at / length >= 0.98),
                                               revision: stored.revision)
        persist()
    }

    private func persist() {
        stored.episode = episode?.at(position)
        stored.ended = ended
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func changed() {
        updateRemoteCommands()
        publishNowPlaying()
        onChange?()
    }

    private func publishNowPlaying() {
        guard activeVideo == nil, published, let episode else { return }
        let elapsed = position
        let length = duration
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title.displayText,
            MPMediaItemPropertyArtist: episode.artist.displayText,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: length > 0 ? min(elapsed, length) : elapsed,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: speed,
            MPNowPlayingInfoPropertyPlaybackRate: player.timeControlStatus == .playing && seekTarget == nil ? speed : 0
        ]
        if length > 0 { info[MPMediaItemPropertyPlaybackDuration] = length }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        nowPlaying?.nowPlayingInfo = info
    }

    private func fetchArtwork(_ url: URL?) {
        guard artwork == nil, let url else { return }
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let image = await PodcastArtwork.image(for: url),
                  !Task.isCancelled, let self, self.episode?.artwork == url else { return }
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.publishNowPlaying()
        }
    }

    private func configureRemoteCommands() {
        guard session != nil else { return }
        let commands = MPRemoteCommandCenter.shared()
        let backward: TimeInterval = 10
        let forward: TimeInterval = 30
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: backward)]
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: forward)]
        install(commands.playCommand) { player, _ in player.play() }
        // 耳机的多击手势可能被系统转成上/下一曲，和锁屏的跳转命令使用相同的单集内操作。
        install(commands.nextTrackCommand) { player, _ in player.skip(by: forward) }
        install(commands.previousTrackCommand) { player, _ in player.skip(by: -backward) }
        install(commands.pauseCommand) { player, _ in player.pause() }
        install(commands.togglePlayPauseCommand) { player, _ in
            if player.wantsPlayback { player.pause() } else { player.play() }
        }
        install(commands.skipBackwardCommand) { player, event in
            player.skip(by: -((event as? MPSkipIntervalCommandEvent)?.interval ?? backward))
        }
        install(commands.skipForwardCommand) { player, event in
            player.skip(by: (event as? MPSkipIntervalCommandEvent)?.interval ?? forward)
        }
        install(commands.changePlaybackPositionCommand) { player, event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { player.seek(to: event.positionTime) }
        }
        updateRemoteCommands()
    }

    private func removeRemoteCommands() {
        remoteRevision += 1
        observers.removeRemoteTargets()
    }

    enum VideoSeek { case absolute(TimeInterval), relative(TimeInterval) }

    // 连续耳机指令可能比 AVPlayer 的时钟更新更快。以最新目标累加，旧回调不能清除新目标。
    func seekVideo(_ video: AVPlayer, _ seek: VideoSeek) {
        guard activeVideo === video, readerVideo != nil,
              let duration = video.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return }
        let target: Double
        switch seek {
        case .absolute(let time): target = time
        case .relative(let delta): target = (videoSeekTarget?.seconds ?? video.currentTime().seconds) + delta
        }
        guard target.isFinite else { return }
        let seconds = max(0, min(target, duration))
        let id = UUID()
        videoSeekTarget = (seconds, id)
        video.seek(to: CMTime(seconds: seconds, preferredTimescale: 600)) { [weak self, weak video] _ in
            DispatchQueue.main.async { [weak self, weak video] in
                guard let self, let video, self.activeVideo === video, self.videoSeekTarget?.id == id else { return }
                self.videoSeekTarget = nil
                self.publishVideo(video)
            }
        }
        publishVideo(video)
    }

    private func handleVideoCommand(_ event: MPRemoteCommandEvent, video: AVPlayer) {
        guard let readerVideo else { return }
        let commands = MPRemoteCommandCenter.shared()
        let command = event.command
        if command == commands.pauseCommand ||
            (command == commands.togglePlayPauseCommand && video.timeControlStatus != .paused) {
            video.pause()
        } else if command == commands.playCommand || command == commands.togglePlayPauseCommand {
            try? session?.setActive(true)
            let time = videoSeekTarget?.seconds ?? video.currentTime().seconds
            if let duration = video.currentItem?.duration.seconds, duration.isFinite, time >= duration {
                seekVideo(video, .absolute(0))
            }
            video.playImmediately(atRate: readerVideo.rate)
        } else if let change = event as? MPChangePlaybackPositionCommandEvent {
            seekVideo(video, .absolute(change.positionTime))
        } else {
            let backward = command == commands.skipBackwardCommand || command == commands.previousTrackCommand
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? (backward ? 10 : 30)
            seekVideo(video, .relative(backward ? -interval : interval))
        }
    }

    private func install(_ command: MPRemoteCommand, action: @escaping (Playback, MPRemoteCommandEvent) -> Void) {
        let owner = activeVideo.map(ObjectIdentifier.init)
        let revision = remoteRevision
        let target = command.addTarget { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.remoteRevision == revision, self.activeVideo.map(ObjectIdentifier.init) == owner else { return }
                if let video = self.activeVideo { self.handleVideoCommand(event, video: video) }
                else if self.episode != nil { action(self, event) }
            }
            return .success
        }
        observers.remoteTargets.append((command, target))
    }

    private func updateRemoteCommands() {
        guard !observers.remoteTargets.isEmpty, activeVideo == nil || readerVideo != nil else { return }
        let commands = MPRemoteCommandCenter.shared()
        let available = activeVideo != nil || episode != nil
        let playing = activeVideo.map { $0.timeControlStatus != .paused } ?? wantsPlayback
        let length = activeVideo.map { $0.currentItem?.duration.seconds ?? 0 } ?? duration
        let seekable = available && length.isFinite && length > 0
        let canSkip = activeVideo == nil ? available : seekable
        commands.nextTrackCommand.isEnabled = canSkip
        commands.previousTrackCommand.isEnabled = canSkip
        commands.playCommand.isEnabled = available && !playing
        commands.pauseCommand.isEnabled = available && playing
        commands.togglePlayPauseCommand.isEnabled = available
        commands.skipBackwardCommand.isEnabled = canSkip
        commands.skipForwardCommand.isEnabled = canSkip
        commands.changePlaybackPositionCommand.isEnabled = seekable
    }

    private func observeSession() {
        let center = NotificationCenter.default
        observers.sessionObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
                guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: value) else { return }
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                MainActor.assumeIsolated { self?.handleInterruption(type, options: .init(rawValue: options)) }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
                // 中断期间拔掉耳机也要取消自动续播，避免在扬声器上突然播放。
                guard let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                MainActor.assumeIsolated { self?.pause() }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetMediaServices() }
            }
        ]
    }

    private func resetMediaServices() {
        interrupted = false
        resumeAfterInterruption = false
        if activeSource != nil { fail("系统音频已重置，点播放继续") }
        observers.removeTimeObserver()
        timeStatus = nil
        player = AVPlayer()
        applyVolume()
        observePlayer()
    }

    func handleInterruption(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions = []) {
        if type == .began {
            guard !interrupted else { return }
            interrupted = true
            pause(.interruption)
        } else if type == .ended, interrupted {
            interrupted = false
            let shouldResume = resumeAfterInterruption && options.contains(.shouldResume)
            resumeAfterInterruption = false
            if shouldResume { start(rewind: false) }
        }
    }
}
