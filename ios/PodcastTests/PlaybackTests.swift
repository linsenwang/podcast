import AVFoundation
import UIKit
import XCTest
@testable import Podcast

@MainActor
final class PlaybackTests: XCTestCase {
    func testMovieLevelingBalancesVolumeAndPreservesStereo() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        audio.frameLength = 480
        let channels = try XCTUnwrap(audio.floatChannelData)
        let control = PlaybackGain()
        let tap = PlaybackGain.TapState(control)
        tap.prepare(format.streamDescription.pointee)
        func render(_ level: Float, blocks: Int) -> Float {
            for _ in 0..<blocks {
                channels[0].update(repeating: level, count: 480)
                channels[1].update(repeating: -level / 2, count: 480)
                tap.process(audio.mutableAudioBufferList, frames: 480)
            }
            return channels[0][479]
        }

        control.update(.leveling)
        let quiet = render(0.025, blocks: 100)
        XCTAssertGreaterThan(quiet, 0.05)
        XCTAssertEqual(channels[1][479], -quiet / 2, accuracy: 0.00001)
        let loud = render(0.8, blocks: 10)
        XCTAssertLessThan(loud, 0.5)
        XCTAssertEqual(channels[1][479], -loud / 2, accuracy: 0.00001)
        XCTAssertEqual(render(0, blocks: 1), 0)

        control.update(.fixed(1))
        XCTAssertEqual(render(0.95, blocks: 1), 0.95)
        XCTAssertEqual(channels[0][0], 0.95)
        control.update(.leveling)
        XCTAssertGreaterThan(render(0.025, blocks: 100), 0.05)
    }

    func testMovieLevelingLimitsPeaksAndLeavesInterleavedChannelsAligned() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100,
                                                 channels: 2, interleaved: true))
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441))
        audio.frameLength = 441
        let samples = try XCTUnwrap(audio.floatChannelData)[0]
        let control = PlaybackGain()
        let tap = PlaybackGain.TapState(control)
        tap.prepare(format.streamDescription.pointee)
        control.update(.leveling)
        for _ in 0..<100 {
            samples.update(repeating: 0.02, count: 882)
            tap.process(audio.mutableAudioBufferList, frames: 441)
        }
        samples.update(repeating: 1, count: 882)
        samples[1] = -1
        tap.process(audio.mutableAudioBufferList, frames: 441)
        XCTAssertEqual(samples[0], -samples[1])
        XCTAssertLessThan(samples[0], 1)
        XCTAssertGreaterThan(samples[0], 0.8)
        XCTAssertEqual(samples[880], samples[881])
        control.update(.fixed(2))
        samples.update(repeating: 0.2, count: 882)
        tap.process(audio.mutableAudioBufferList, frames: 441)
        XCTAssertEqual(samples[881], 0.4)
    }

    private func episode(_ id: String, at position: Double = 0, title: String? = nil, duration: Double = 100) -> Episode {
        Episode(id: id, url: URL(string: "https://example.invalid/\(title ?? id).mp3")!,
                title: title ?? id, artist: "播客", artwork: nil, duration: duration, published: 0, position: position)
    }

    // 每例独立存档，禁用系统音频会话和锁屏控制。默认同步测试 AVPlayerItem 挂载前的操作。
    private func makePlayer() throws -> (Playback, UserDefaults) {
        let suite = "PlaybackTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = Playback(defaults: defaults, session: nil)
        player.source = { URL(fileURLWithPath: "/tmp/\($0.id).mp3") }
        return (player, defaults)
    }

    func testArtworkRejectsWhitePixelPlaceholderAndPreservesCoverProportions() throws {
        func jpeg(_ size: CGSize) -> Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.88) { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }
        XCTAssertNil(PodcastArtwork.decode(jpeg(CGSize(width: 1, height: 1))))
        XCTAssertNil(PodcastArtwork.decode(Data("invalid".utf8)))
        let image = try XCTUnwrap(PodcastArtwork.decode(jpeg(CGSize(width: 1600, height: 800))))
        XCTAssertLessThanOrEqual(image.size.width, 1024)
        XCTAssertEqual(image.size.width / image.size.height, 2, accuracy: 0.01)
    }

    func testDownloadCompletesThenIsDeletedBeforeAttachment() throws {
        let (player, _) = try makePlayer()
        let item = episode("first", at: 43)
        var resolved = [URL]()
        var source = item.url
        player.source = { _ in resolved.append(source); return source }
        defer { player.clear() }
        player.load(item, speed: 2)
        source = URL(fileURLWithPath: "/tmp/first.mp3")
        player.preferDownload(for: item.id)
        XCTAssertEqual(resolved, [item.url, source])
        player.downloadRemoved(for: "other")
        XCTAssertTrue(player.snapshot.playing)
        player.downloadRemoved(for: item.id)
        XCTAssertFalse(player.snapshot.playing)
        XCTAssertFalse(player.snapshot.buffering)
        XCTAssertEqual(player.snapshot.position, 43)
        XCTAssertEqual(resolved.count, 2, "删除下载不能自行改用网络")
        player.play()
        XCTAssertEqual(player.snapshot.position, 43, "下载被删除导致的暂停无需回退五秒")
        XCTAssertEqual(resolved.count, 3)
    }

    func testPlayerAndVideoObserversAreReleasedWithOwner() throws {
        let video = AVPlayer()
        let suite = "PlaybackObserverTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for index in 1...20 {
            weak var owner: Playback?
            autoreleasepool {
                let player = Playback(defaults: defaults, session: nil)
                owner = player
                player.prepare(episode(String(index)))
                player.prepareVideo(video, title: "视频", artist: "阅读")
            }
            XCTAssertNil(owner)
        }
    }

    func testSeekToZeroSurvivesMissingSourceAndRelaunch() throws {
        let (player, defaults) = try makePlayer()
        player.prepare(episode("rewind", at: 65))
        player.seek(to: 0)
        player.restorePosition(55)
        player.source = { _ in nil }
        player.play()
        XCTAssertFalse(player.snapshot.playing)
        XCTAssertNotNil(player.snapshot.error)
        XCTAssertEqual(player.snapshot.position, 0)
        let revision = try XCTUnwrap(player.snapshot.progress.last?.revision)
        player.acknowledge(revision)
        let restored = Playback(defaults: defaults, session: nil)
        XCTAssertEqual(restored.snapshot.position, 0)
        XCTAssertTrue(restored.snapshot.progress.isEmpty)
    }

    func testRemovingPendingDownloadDuringInterruptionCancelsAutomaticResume() throws {
        let (player, _) = try makePlayer()
        defer { player.clear() }
        player.load(episode("first", at: 17), speed: 1)
        player.handleInterruption(.began)
        player.downloadRemoved(for: "other")
        player.handleInterruption(.ended, options: .shouldResume)
        XCTAssertTrue(player.snapshot.playing)
        XCTAssertEqual(player.snapshot.position, 17)

        player.handleInterruption(.began)
        player.source = { _ in XCTFail("删除后不能自动请求网络音源"); return nil }
        player.downloadRemoved(for: "first")
        player.handleInterruption(.ended, options: .shouldResume)
        XCTAssertFalse(player.snapshot.playing)
        XCTAssertNil(player.snapshot.error)
        XCTAssertEqual(player.snapshot.position, 17)
    }

    func testPausedQueueSelectionAcceptsNewProgressWithoutPostingOldProgress() throws {
        let (player, defaults) = try makePlayer()
        player.prepare(episode("first"))
        player.replaceQueue(after: "first", with: [episode("first"), episode("second", at: 18)])
        player.advance()
        player.pause()
        player.handleInterruption(.began)
        player.handleInterruption(.ended, options: .shouldResume)
        player.checkpoint()
        XCTAssertFalse(player.snapshot.playing)
        XCTAssertEqual(player.snapshot.id, "second")
        XCTAssertTrue(player.snapshot.progress.isEmpty)
        player.restorePosition(52)
        for invalid in [Double.nan, .infinity, -.infinity, -4] { player.restorePosition(invalid) }
        XCTAssertEqual(player.snapshot.position, 52)
        XCTAssertEqual(Playback(defaults: defaults, session: nil).snapshot.position, 52)
    }

    func testRemoteProgressCanReplaceOrdinaryPauseButNotActivePlaybackOrExplicitSeek() throws {
        let (player, _) = try makePlayer()
        defer { player.clear() }
        player.load(episode("first", at: 20), speed: 1)
        player.restorePosition(48)
        XCTAssertEqual(player.snapshot.position, 20)
        player.pause()
        player.restorePosition(48)
        player.play()
        XCTAssertEqual(player.snapshot.position, 48)
        player.pause()
        player.seek(to: 5)
        player.acknowledge(try XCTUnwrap(player.snapshot.progress.last?.revision))
        player.restorePosition(42)
        XCTAssertEqual(player.snapshot.position, 5)
    }

    func testLocalFileStartsFromBookmarkAndPausedPlayerResumesFromSyncedPosition() async throws {
        let (player, _) = try makePlayer()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer {
            player.clear()
            try? FileManager.default.removeItem(at: file)
        }
        // 60 秒、8 kHz、单声道无符号 PCM 静音，实际走 AVPlayer 的状态回调与定位流程。
        let size = 60 * 8000
        var wav = Data("RIFF".utf8)
        func append(_ n: Int) {
            var value = UInt32(n).littleEndian
            wav.append(Data(bytes: &value, count: 4))
        }
        append(size + 36)
        wav.append(Data("WAVEfmt ".utf8))
        [16, 0x00010001, 8000, 8000, 0x00080001].forEach(append)
        wav.append(Data("data".utf8))
        append(size)
        wav.append(Data(repeating: 128, count: size))
        try wav.write(to: file)
        player.source = { _ in file }
        player.setVolume(0)
        player.load(episode("local", at: 20, duration: 60), speed: 1)
        let deadline = Date(timeIntervalSinceNow: 8)
        while player.snapshot.buffering && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(player.snapshot.buffering)
        XCTAssertTrue(player.snapshot.playing)
        XCTAssertGreaterThanOrEqual(player.snapshot.position, 19.9)
        player.pause()
        if let revision = player.snapshot.progress.last?.revision { player.acknowledge(revision) }
        player.restorePosition(48)
        player.play()
        XCTAssertEqual(player.snapshot.position, 48)
    }

    func testNewMetadataPreservesPlayingSourceAndRefreshesStaleQueue() throws {
        let (player, defaults) = try makePlayer()
        defer { player.clear() }
        var catalog: [String: Episode] = [:]
        var sources: [URL] = []
        player.metadata = { catalog[$0.id] ?? $0 }
        player.source = { entry in
            sources.append(entry.url)
            return URL(fileURLWithPath: "/tmp/\(entry.id).wav")
        }
        let first = episode("first", at: 18)
        player.load(first, speed: 2)
        player.replaceQueue(after: "first", with: [episode("second", at: 12)])
        let updated = episode("first", title: "first-v2", duration: 240)
        let next = episode("second", title: "second-v2", duration: 150)
        catalog = ["first": updated, "second": next]
        player.refreshMetadata()
        XCTAssertEqual(player.snapshot.episode, updated.at(18))
        XCTAssertTrue(player.snapshot.playing)
        XCTAssertEqual(player.snapshot.duration, 100, "旧音源不能按新时长判断完播")
        XCTAssertEqual(sources, [first.url])
        XCTAssertEqual(Playback(defaults: defaults, session: nil).snapshot.episode, updated.at(18))
        player.advance()
        XCTAssertEqual(player.snapshot.episode, next.at(12))
        XCTAssertEqual(player.snapshot.duration, 150)
        XCTAssertEqual(sources, [first.url, next.url])
        catalog["second"] = updated
        player.refreshMetadata()
        XCTAssertEqual(player.snapshot.episode, next.at(12), "不能串到另一集")
    }

    func testMissingLocalFileUsesRemoteDurationWhenResolvingSource() throws {
        let (player, _) = try makePlayer()
        defer { player.clear() }
        let local = episode("first", duration: 200)
        let remote = episode("first", title: "remote", duration: 90)
        var localAvailable = true
        player.metadata = { _ in localAvailable ? local : remote }
        player.source = { _ in
            localAvailable = false
            return remote.url
        }
        player.load(local.at(35), speed: 1)
        XCTAssertEqual(player.snapshot.episode, remote.at(35))
        XCTAssertEqual(player.snapshot.duration, 90)
    }

    func testStaleDownloadCallbackCannotStopNextEpisode() throws {
        let (player, _) = try makePlayer()
        defer { player.clear() }
        player.load(episode("first"), speed: 1.5)
        player.replaceQueue(after: "first", with: [episode("second", at: 70)])
        player.advance()
        player.downloadRemoved(for: "first")
        player.preferDownload(for: "first")
        XCTAssertTrue(player.snapshot.playing)
        XCTAssertEqual(player.snapshot.id, "second")
        XCTAssertEqual(player.snapshot.position, 70)
        player.pause()
        player.play()
        XCTAssertEqual(player.snapshot.position, 65)
    }

    func testRapidSkipsAndLateAcknowledgementKeepLatestBookmark() throws {
        let (player, defaults) = try makePlayer()
        player.prepare(episode("first"))
        player.replaceQueue(after: "first", with: [episode("second")])
        player.skip(by: 30)
        let early = try XCTUnwrap(player.snapshot.progress.last?.revision)
        for _ in 0..<3 { player.skip(by: 30) }
        player.acknowledge(early)
        let restored = Playback(defaults: defaults, session: nil)
        XCTAssertEqual(restored.snapshot.id, "first", "98% 只记录完播，不应提前切集")
        XCTAssertEqual(restored.snapshot.position, 99.5)
        let bookmark = try XCTUnwrap(restored.snapshot.progress.last)
        XCTAssertTrue(bookmark.finished)
        XCTAssertGreaterThan(bookmark.revision, early)
        restored.acknowledge(bookmark.revision)
        XCTAssertTrue(restored.snapshot.progress.isEmpty)
    }

    func testVideoTakesOverPendingPodcastAndStaleDismissalDoesNotInterruptResume() throws {
        let (player, _) = try makePlayer()
        defer { player.clear() }
        let article = AVPlayer()
        let preview = AVPlayer()
        player.load(episode("first", at: 40), speed: 2)
        player.prepareVideo(article, title: "正文视频", artist: "订阅")
        XCTAssertFalse(player.snapshot.playing)
        XCTAssertEqual(player.snapshot.position, 40)
        player.prepareVideo(preview)
        player.finishVideo(article)
        XCTAssertFalse(player.snapshot.playing)
        player.play()
        player.finishVideo(preview)
        XCTAssertTrue(player.snapshot.playing)
        XCTAssertEqual(player.snapshot.position, 35)
    }

    // 模拟快速按键时系统时钟尚未反映上一次跳转。无需创建视频文件或启动解码器。
    private final class DelayedVideo: AVPlayer {
        private final class Item: AVPlayerItem {
            override var duration: CMTime { CMTime(value: 90, timescale: 1) }
        }

        private let item = Item(asset: AVMutableComposition())
        private(set) var targets: [Double] = []
        override var currentItem: AVPlayerItem? { item }
        override func currentTime() -> CMTime { .zero }
        override func seek(to time: CMTime, completionHandler: @escaping @Sendable (Bool) -> Void) {
            MainActor.assumeIsolated { targets.append(time.seconds) }
            DispatchQueue.main.async { completionHandler(true) }
        }
    }

    func testRapidVideoSkipsAccumulateAndStayWithTheirPlayer() throws {
        let (player, _) = try makePlayer()
        let first = DelayedVideo()
        let next = DelayedVideo()
        player.prepareVideo(first, title: "第一篇", artist: "订阅")
        player.seekVideo(first, .relative(30))
        player.seekVideo(first, .relative(30))
        player.seekVideo(first, .relative(-10))
        player.seekVideo(first, .absolute(85))
        player.seekVideo(first, .relative(30))
        player.seekVideo(first, .absolute(.nan))
        player.prepareVideo(next, title: "第二篇", artist: "订阅")
        player.seekVideo(first, .relative(-10))
        player.seekVideo(next, .relative(30))
        XCTAssertEqual(first.targets, [30, 60, 50, 85, 90])
        XCTAssertEqual(next.targets, [30])
        player.finishVideo(next)
    }
}
