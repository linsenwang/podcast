import AVFoundation
import MediaPlayer
import MediaToolbox
import UIKit
import ImageIO

// 列表、播放器前景与背景、锁屏共同订阅同一张解码后的封面。
// 主线程只管理订阅和同步内存命中，下载与 ImageIO 解码均在后台执行。
@MainActor
enum PodcastArtwork {
    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    private struct Request {
        let task: Task<UIImage?, Never>
        var subscribers = 0
    }
    private static var requests: [URL: Request] = [:]

    static func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    static func image(for url: URL) async -> UIImage? {
        guard !Task.isCancelled, ["https", "http"].contains(url.scheme) else { return nil }
        if let image = cached(url) { return image }
        let task = requests[url]?.task ?? Task.detached(priority: .utility) { await download(url) }
        requests[url, default: Request(task: task)].subscribers += 1
        return await withTaskCancellationHandler {
            let image = await task.value
            if requests[url]?.task == task {
                requests[url] = nil
                if let image, let pixels = image.cgImage {
                    cache.setObject(image, forKey: url as NSURL, cost: pixels.bytesPerRow * pixels.height)
                }
            }
            return Task.isCancelled ? nil : image
        } onCancel: {
            Task { @MainActor in
                guard requests[url]?.task == task else { return }
                requests[url]?.subscribers -= 1
                if requests[url]?.subscribers == 0 {
                    requests[url] = nil
                    task.cancel()
                }
            }
        }
    }

    private nonisolated static func download(_ url: URL) async -> UIImage? {
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        request.networkServiceType = .background
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        // 服务端通常已提供小图。对直接返回的原图限制长边，避免列表滚动时全尺寸解码。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: pixels)
    }
}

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

    var volumeLimit: Double { Double(PodcastGain.maximum(mixing: mixesWithMusic)) }
}

private final class PodcastGain {
    static func maximum(mixing: Bool) -> Float { mixing ? 3 : 1 }

    private let lock = NSLock()
    private var gain: Float = 1

    func update(_ gain: Float) {
        lock.lock()
        self.gain = gain
        lock.unlock()
    }

    private final class TapState {
        let control: PodcastGain
        var gain: Float = 1
        var supportsFormat = false

        init(_ control: PodcastGain) { self.control = control }

        func prepare(_ format: AudioStreamBasicDescription) {
            supportsFormat = format.mFormatID == kAudioFormatLinearPCM
                && format.mBitsPerChannel == 32
                && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
                && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
        }

        func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: CMItemCount) {
            guard supportsFormat, frames > 0 else { return }
            // 渲染线程不能等待 UI 写入音量，下一个音频块再读取即可。
            if control.lock.try() {
                gain = control.gain
                control.lock.unlock()
            }
            guard gain > 1 else { return }
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                guard let data = buffer.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                let count = min(frames * Int(buffer.mNumberChannels), Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
                for index in 0..<count {
                    let sample = samples[index] * gain
                    let magnitude = abs(sample)
                    if magnitude <= 0.8 {
                        samples[index] = sample
                    } else {
                        // 软限幅，避免放大后直接削平峰值。
                        let excess = magnitude - 0.8
                        let limited = 0.8 + 0.2 * (excess / (0.2 + excess))
                        samples[index] = sample < 0 ? -limited : limited
                    }
                }
            }
        }
    }

    func mixInput(for track: AVAssetTrack) -> AVMutableAudioMixInputParameters? {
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
    private let session = AVAudioSession.sharedInstance()
    private let nowPlaying = MPNowPlayingInfoCenter.default()
    private let gain = PodcastGain()
    private var player = AVPlayer()
    private var stored = StoredState()
    private var itemStatus: NSKeyValueObservation?
    private var itemDuration: NSKeyValueObservation?
    private var timeStatus: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObservers: [NSObjectProtocol] = []
    private var sessionObservers: [NSObjectProtocol] = []
    private weak var activeVideo: AVPlayer?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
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
    private var rewindOnPlay = false
    private var published = false
    private var loadTask: Task<Void, Never>?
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
    var source: (Episode) -> URL? = { $0.url }
    var onChange: (() -> Void)?

    init() {
        mixesWithMusic = UserDefaults.standard.bool(forKey: mixingKey)
        if let savedVolume = UserDefaults.standard.object(forKey: volumeKey) as? NSNumber,
           (0...PodcastGain.maximum(mixing: true)).contains(savedVolume.floatValue) {
            volume = savedVolume.floatValue
        }
        applyVolume()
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
        setSpeed(speed)
        select(episode)
        start(rewind: false)
    }

    func replaceQueue(after id: String, with episodes: [Episode]) {
        guard episode?.id == id else { return }
        queue = episodes.filter { $0.isPlayable && $0.id != id }[...]
        updateRemoteCommands()
    }

    // 保留远端地址作为持久身份，每次开播（包括自动连播和冷启动）重新解析本地文件。
    func preferDownload(for id: String) {
        guard let episode, episode.id == id, player.currentItem != nil,
              let local = source(episode), local.isFileURL,
              (player.currentItem?.asset as? AVURLAsset)?.url != local else { return }
        let at = position
        player.pause()
        detachItem()
        seekTarget = at
        if wantsPlayback { connectAndPlay(local) }
        changed()
    }

    func downloadRemoved(for id: String) {
        guard episode?.id == id, let asset = player.currentItem?.asset as? AVURLAsset,
              asset.url.isFileURL else { return }
        // 删除时停止使用本地文件，避免偷偷切换到蜂窝网络。下一次播放再解析音源。
        pause(allowRewind: false)
        seekTarget = position
        detachItem()
        changed()
    }

    func restorePosition(_ seconds: Double) {
        guard let episode, !wantsPlayback, player.currentItem == nil, seekTarget == nil else { return }
        self.episode = episode.at(seconds)
        ended = false
        persist()
        onChange?()
    }

    func play() {
        start(rewind: rewindOnPlay)
    }

    func pause() {
        pause(allowRewind: true)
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

    // 连按时从上一次尚未完成的目标位置继续跳，避免重复落在同一点。
    func skip(by seconds: TimeInterval) {
        seek(to: position + seconds)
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

    func setVolume(_ value: Double) {
        guard value.isFinite else { return }
        let clamped = min(Float(max(value, 0)), PodcastGain.maximum(mixing: mixesWithMusic))
        guard volume != clamped else { return }
        volume = clamped
        applyVolume()
        onChange?()
    }

    private func applyVolume() {
        volume = min(volume, PodcastGain.maximum(mixing: mixesWithMusic))
        UserDefaults.standard.set(volume, forKey: volumeKey)
        player.volume = min(volume, 1)
        gain.update(max(volume, 1))
    }

    func setMixesWithMusic(_ enabled: Bool) {
        guard enabled != mixesWithMusic else { onChange?(); return }
        let wasPlaying = wantsPlayback
        defer {
            if wasPlaying && wantsPlayback && seekTarget == nil { player.playImmediately(atRate: speed) }
        }
        if wasPlaying {
            player.pause()
            try? session.setActive(false, options: enabled ? .notifyOthersOnDeactivation : [])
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
        } else if enabled && !interrupted {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        mixesWithMusic = enabled
        UserDefaults.standard.set(enabled, forKey: mixingKey)
        // 先撤掉额外增益，再恢复播放。低于 100% 的个人音量保持不变。
        applyVolume()
        playbackError = nil
        changed()
    }

    // 视频接管音频会话时，不能让锁屏的播放操作同时唤醒暂停的播客。
    func prepareVideo(_ video: AVPlayer) {
        if wantsPlayback { pause() }
        activeVideo = video
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
        if published { nowPlaying.nowPlayingInfo = nil }
        video.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        do {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .default)
            try session.setActive(true)
        } catch { NSLog("无法激活视频音频会话 %@", error.localizedDescription) }
    }

    func finishVideo(_ video: AVPlayer) {
        guard activeVideo === video else { return }
        activeVideo = nil
        if !wantsPlayback { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        configureRemoteCommands()
        publishNowPlaying()
    }

    private func activateSession(mixing: Bool) throws {
        try session.setCategory(.playback, mode: .spokenAudio,
                                policy: mixing ? .default : .longFormAudio,
                                options: mixing ? .mixWithOthers : [])
        try session.setActive(true)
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
        self.episode = episode
        ended = false
        playbackError = nil
        lastPosition = nil
        rewindOnPlay = false
        seekTarget = episode.position > 0 ? episode.position : nil
        persist()
        artworkTask?.cancel()
        artwork = episode.artwork.flatMap(PodcastArtwork.cached).map { image in
            MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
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
            let at = position
            detachItem()
            seekTarget = at > 0 ? at : nil
            connectAndPlay(source(episode))
            changed()
            return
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
        if player.currentItem == nil || player.currentItem?.status == .unknown {
            seekTarget = position
            detachItem()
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

    // 只处理启动阶段。暂停、切集或中断时取消等待，避免旧任务重新播放。
    private func retryLoad() {
        guard wantsPlayback, loadRetries < 2 else {
            fail("音频加载失败，点播放重试")
            return
        }
        let at = position
        detachItem()
        seekTarget = at
        loadRetries += 1
        guard let episode else { return }
        connectAndPlay(source(episode))
    }

    private func connectAndPlay(_ source: URL?) {
        guard let url = source else {
            fail("下载文件不可用，请重新下载")
            return
        }
        if loadRetries > 0 && !url.isFileURL { warmPodcastRoute() }
        let delay = UInt64(loadRetries) * 500_000_000
        loadTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled, let self, self.wantsPlayback else { return }
            if self.seekTarget == 0 { self.seekTarget = nil }
            self.attachItem(url)
            if self.seekTarget == nil { self.player.playImmediately(atRate: self.speed) }
        }
    }

    private func attachItem(_ url: URL) {
        let item = AVPlayerItem(url: url)
        if !url.isFileURL { item.preferredForwardBufferDuration = 90 }
        item.audioTimePitchAlgorithm = .timeDomain
        player.replaceCurrentItem(with: item)
        // 中继上获取音频元数据可能耗时几十秒。只在 AVPlayer 报错后重试，
        // 避免按固定秒数丢弃仍在传输的 Range 请求。
        audioMixTask = Task { [weak self, weak item] in
            guard let item, let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
                  !Task.isCancelled, let self, self.player.currentItem === item else { return }
            let inputs = tracks.compactMap { self.gain.mixInput(for: $0) }
            guard !inputs.isEmpty else { return }
            let mix = AVMutableAudioMix()
            mix.inputParameters = inputs
            item.audioMix = mix
        }
        itemStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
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
        loadTask?.cancel()
        seekRevision += 1
        audioMixTask?.cancel()
        audioMixTask = nil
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
        guard seekTarget == nil else { return }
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
        guard activeVideo == nil, published, let episode else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title.displayText,
            MPMediaItemPropertyArtist: episode.artist.displayText,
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

    private func install(_ command: MPRemoteCommand, action: @escaping (Playback, MPRemoteCommandEvent) -> Void) {
        let target = command.addTarget { [weak self] event in
            DispatchQueue.main.async {
                if let self, self.episode != nil, self.activeVideo == nil { action(self, event) }
            }
            return .success
        }
        remoteTargets.append((command, target))
    }

    private func updateRemoteCommands() {
        guard activeVideo == nil else { return }
        let commands = MPRemoteCommandCenter.shared()
        let available = episode != nil
        commands.nextTrackCommand.isEnabled = available
        commands.previousTrackCommand.isEnabled = available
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
        applyVolume()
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
