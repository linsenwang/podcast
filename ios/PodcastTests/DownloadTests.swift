import XCTest
@testable import Podcast

final class DownloadTests: XCTestCase {
    private let media = URL(string: "https://example.invalid/audio.mp3?version=1")!
    private let now = Date(timeIntervalSince1970: 1_445_412_360)

    private func download(automatic: Bool? = nil, url: URL? = nil, duration: Double = 30,
                          id: String = "feed/1", created: Date? = nil) -> Download {
        let episode = Episode(id: id, url: url ?? media, title: "单集", artist: "节目",
                              artwork: nil, duration: duration, published: 0, position: 0)
        return Download(episode: episode, token: UUID(), created: created ?? now, automatic: automatic)
    }

    private func response(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: media, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testLegacyAndAutomaticDownloadsStayOffMeteredNetworks() throws {
        let oldData = try JSONEncoder().encode(download())
        let old = try JSONDecoder().decode(Download.self, from: oldData)
        XCTAssertNil(old.automatic)
        XCTAssertNil(old.resumeData)
        for item in [old, download(automatic: true)] {
            let request = item.request
            XCTAssertFalse(request.allowsCellularAccess)
            XCTAssertFalse(request.allowsExpensiveNetworkAccess)
            XCTAssertFalse(request.allowsConstrainedNetworkAccess)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
            XCTAssertTrue(item.acceptsResumeRequest(request))
            XCTAssertFalse(item.acceptsResumeRequest(download(automatic: false).request))
        }
        XCTAssertTrue(download(automatic: false).request.allowsCellularAccess)
    }

    func testOldAddressAndChangedPolicyDiscardResumeRequest() {
        let item = download(automatic: true)
        XCTAssertFalse(item.acceptsResumeRequest(nil))
        var changed = item.request
        changed.url = URL(string: "https://example.invalid/audio.mp3?version=2")
        XCTAssertFalse(item.acceptsResumeRequest(changed))
        changed = item.request
        changed.allowsConstrainedNetworkAccess = true
        XCTAssertFalse(item.acceptsResumeRequest(changed))
        changed = item.request
        changed.httpMethod = "POST"
        XCTAssertFalse(item.acceptsResumeRequest(changed))
    }

    func testChangedURLRevivesOnlyAddressFailuresAndDropsOldResumeData() {
        let fresh = download(url: URL(string: "https://example.invalid/audio.mp3?version=2")).episode
        for status in [401, 403, 404, 410] {
            var item = download(automatic: true)
            item.recordFailure("旧地址已失效", transient: false, status: status, now: now)
            XCTAssertFalse(item.refreshSource(item.episode))
            XCTAssertFalse(item.canRetry(immediately: true, now: now))
            XCTAssertTrue(item.refreshSource(fresh))
            XCTAssertTrue(item.canRetry(immediately: false, now: now))
            XCTAssertFalse(item.request.allowsCellularAccess)
            XCTAssertFalse(item.refreshSource(fresh))
        }
        var legacy = download()
        legacy.error = "下载失败（HTTP 403）"
        XCTAssertTrue(legacy.refreshSource(fresh))
        var item = download()
        item.recordFailure("证书错误", transient: false, now: now)
        XCTAssertFalse(item.refreshSource(fresh))
        item.recordFailure("连接中断", transient: true, resumeData: Data([1]), now: now)
        XCTAssertTrue(item.refreshSource(fresh))
        XCTAssertNil(item.resumeData)
        XCTAssertEqual(item.request.url, fresh.url)
    }

    func testOnlyTemporaryFailuresRetainBoundedResumeData() throws {
        var item = download()
        let data = Data([1, 2, 3])
        item.recordFailure("断开", transient: true, resumeData: data, now: now)
        var saved = try JSONDecoder().decode(Download.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(saved.resumeData, data)
        XCTAssertEqual(saved.retryAt, now.addingTimeInterval(3))
        saved.clearFailure()
        XCTAssertNil(saved.resumeData)
        XCTAssertFalse(saved.waitingToRetry)
        item.recordFailure("无效文件", transient: false, resumeData: data, now: now)
        XCTAssertNil(item.resumeData)
        XCTAssertFalse(item.waitingToRetry)
        item.recordFailure("断开", transient: true, resumeData: Data(repeating: 0, count: 300_000), now: now)
        XCTAssertNil(item.resumeData)
        XCTAssertTrue(item.waitingToRetry)
    }

    func testRefreshBeforeOldTaskFailsRetainsLatestSourceAcrossRelaunch() throws {
        var item = download(automatic: true)
        let earlier = download(url: URL(string: "https://example.invalid/audio.mp3?version=2")).episode
        let latest = download(url: URL(string: "https://example.invalid/audio.m4a?version=3")).episode
        XCTAssertTrue(item.refreshSource(earlier))
        XCTAssertTrue(item.refreshSource(latest))
        XCTAssertFalse(item.refreshSource(latest))
        XCTAssertEqual(item.request.url, media)
        XCTAssertEqual(item.file.pathExtension, "mp3")
        XCTAssertFalse(item.canRetry(immediately: true, now: now))
        var restored = try JSONDecoder().decode(Download.self, from: JSONEncoder().encode(item))
        restored.recordFailure("已过期", transient: false, status: 403, now: now)
        XCTAssertTrue(restored.canRetry(immediately: false, now: now))
        XCTAssertEqual(restored.request.url, latest.url)
        XCTAssertEqual(restored.file.pathExtension, "m4a")
        XCTAssertFalse(restored.request.allowsCellularAccess)
        item.clearFailure() // 旧地址成功下载时，文件仍使用原扩展名。
        XCTAssertNil(item.pendingSource)
        XCTAssertEqual(item.file.pathExtension, "mp3")
    }

    func testPendingSourceRespectsCancellationAndServerDelay() {
        let updated = download(url: URL(string: "https://example.invalid/replacement.mp3")).episode
        var item = download(automatic: true)
        XCTAssertTrue(item.refreshSource(updated))
        var cancelled = item
        cancelled.recordFailure("已取消", transient: false, now: now)
        XCTAssertFalse(cancelled.canRetry(immediately: true, now: now))
        XCTAssertNil(cancelled.pendingSource)
        XCTAssertTrue(item.refreshSource(item.episode)) // 更新被撤销
        XCTAssertNil(item.pendingSource)
        XCTAssertTrue(item.refreshSource(updated))
        let deadline = now.addingTimeInterval(120)
        item.recordFailure("服务器繁忙", transient: true, status: 429, retryAfter: deadline,
                           resumeData: Data([1]), now: now)
        XCTAssertEqual(item.request.url, updated.url)
        XCTAssertNil(item.resumeData)
        XCTAssertFalse(item.canRetry(immediately: true, now: now))
        XCTAssertTrue(item.canRetry(immediately: false, now: deadline))
    }

    func testExpiringAddressHonorsRetryAfterInEitherRefreshOrder() throws {
        let fresh = download(url: URL(string: "https://example.invalid/renewed.mp3")).episode
        let failure = try XCTUnwrap(Downloads.transferFailure(
            response(403, ["Retry-After": "120"]), expected: 0, size: 0, now: now))
        let deadline = now.addingTimeInterval(120)
        for beforeFailure in [true, false] {
            var item = download(automatic: true)
            if beforeFailure { XCTAssertTrue(item.refreshSource(fresh)) }
            item.recordFailure(failure.reason, transient: failure.transient, status: 403,
                               retryAfter: failure.retryAfter, now: now)
            if !beforeFailure {
                XCTAssertFalse(item.waitingToRetry, "没有新地址时不应重试旧链接")
                XCTAssertTrue(item.refreshSource(fresh))
            }
            XCTAssertEqual(item.retryAt, deadline)
            XCTAssertFalse(item.canRetry(immediately: true, now: deadline.addingTimeInterval(-1)))
            XCTAssertTrue(item.canRetry(immediately: false, now: deadline))
        }
    }

    func testDurationCorrectionWithSameAddressKeepsResumableTransfer() {
        var item = download(duration: 120)
        let updated = download(duration: 90).episode
        var active = item
        XCTAssertTrue(active.refreshSource(updated))
        XCTAssertEqual(active.episode.duration, 90)
        XCTAssertFalse(active.waitingToRetry)
        let data = Data([1, 2, 3])
        item.recordFailure("连接中断", transient: true, resumeData: data, now: now)
        XCTAssertTrue(item.refreshSource(updated))
        XCTAssertEqual(item.episode.duration, 90)
        XCTAssertEqual(item.resumeData, data)
        XCTAssertEqual(item.retryAt, now.addingTimeInterval(3))
        XCTAssertFalse(item.refreshSource(updated))
    }

    func testRemovalOnlyPrunesVerifiedCopiesOfTheSameEpisode() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: root) }
        func save(_ record: Download, in folder: Download) throws -> URL {
            let directory = root.appendingPathComponent(folder.token.uuidString, isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("info.json"))
            return directory
        }
        var copies = DuplicateDownloads()
        var selected = download()
        selected.bytes = 100
        var old = download(created: now.addingTimeInterval(-1))
        old.bytes = 100
        let failed = download(created: now.addingTimeInterval(1))
        let changedID = download()
        let changedToken = download()
        for previous in [old, failed, changedID, changedToken] {
            XCTAssertEqual(copies.preferred(previous, selected).token, selected.token)
        }
        let current = try save(selected, in: selected)
        let prior = try save(old, in: old)
        let failedDirectory = try save(failed, in: failed)
        var renamed = changedID
        renamed.episode = download(id: "feed/another").episode
        let unrelated = try save(renamed, in: changedID)
        let replaced = try save(download(), in: changedToken)
        try copies.removeCopies(of: selected, in: root)
        XCTAssertFalse(files.fileExists(atPath: prior.path))
        XCTAssertFalse(files.fileExists(atPath: failedDirectory.path))
        for directory in [current, unrelated, replaced] {
            XCTAssertTrue(files.fileExists(atPath: directory.path))
        }
    }

    func testRetryBackoffAndManualRefresh() {
        var item = download()
        for (attempt, delay) in [3.0, 15, 60, 300].enumerated() {
            item.attempt = attempt == 0 ? nil : attempt
            item.recordFailure("临时失败", transient: true, now: now)
            XCTAssertEqual(item.retryAt, now.addingTimeInterval(delay))
            XCTAssertFalse(item.canRetry(immediately: false, now: now))
            XCTAssertTrue(item.canRetry(immediately: true, now: now))
            XCTAssertTrue(item.canRetry(immediately: false, now: now.addingTimeInterval(delay)))
        }
        XCTAssertNil(item.quickRetryDelay)
    }

    func testRetryAfterSecondsAndHTTPDateSurviveRelaunchAndNetworkChange() throws {
        let deadline = now.addingTimeInterval(120)
        for (status, value) in [(429, "120"), (503, "Wed, 21 Oct 2015 07:28:00 GMT")] {
            let failure = try XCTUnwrap(Downloads.transferFailure(
                response(status, ["Retry-After": value]), expected: 0, size: 0, now: now))
            XCTAssertTrue(failure.transient)
            XCTAssertEqual(failure.retryAfter, deadline)
            var item = download()
            item.recordFailure(failure.reason, transient: failure.transient, retryAfter: failure.retryAfter, now: now)
            let saved = try JSONDecoder().decode(Download.self, from: JSONEncoder().encode(item))
            XCTAssertEqual(saved.retryAt, deadline)
            XCTAssertFalse(saved.canRetry(immediately: true, now: deadline.addingTimeInterval(-1)))
            XCTAssertTrue(saved.canRetry(immediately: false, now: deadline))
            XCTAssertEqual(saved.retryRestriction(for: download(automatic: false), now: now), deadline)
            XCTAssertNil(saved.retryRestriction(for: download(automatic: false), now: deadline))
            XCTAssertNil(saved.retryRestriction(for: download(url: URL(string: "https://example.invalid/new.mp3")), now: now))
        }
        let invalid = response(429, ["Retry-After": "-100"])
        XCTAssertNil(Downloads.transferFailure(invalid, expected: 0, size: 0, now: now)?.retryAfter)
    }

    func testCompleteResponseAndResumedTailAreAccepted() {
        XCTAssertNil(Downloads.transferFailure(response(200), expected: 100, size: 100))
        XCTAssertNil(Downloads.transferFailure(response(200), expected: -1, size: 100))
        for range in ["bytes 0-99/100", "BYTES 40-99/100", "bytes  99-99/100"] {
            // 续传时 expected 可以只包含末段的长度，临时文件必须是完整的 100 字节。
            let partial = response(206, ["Content-Range": range])
            XCTAssertNil(Downloads.transferFailure(partial, expected: 60, size: 100), range)
        }
    }

    func testProxyReturning200ForRangesStillRequiresACompleteFile() {
        let partial = response(200, ["Content-Range": "bytes 0-99/500"])
        XCTAssertEqual(Downloads.transferFailure(partial, expected: 100, size: 100)?.transient, true)
        let complete = response(200, ["Content-Range": "bytes 40-99/100"])
        XCTAssertNil(Downloads.transferFailure(complete, expected: 60, size: 100))
        XCTAssertEqual(Downloads.transferFailure(complete, expected: 60, size: 60)?.transient, true)
    }

    func testMissingTruncatedAndMalformedRangesRetry() {
        XCTAssertEqual(Downloads.transferFailure(response(200), expected: 100, size: 90)?.transient, true)
        XCTAssertEqual(Downloads.transferFailure(response(200), expected: -1, size: 0)?.transient, true)
        XCTAssertEqual(Downloads.transferFailure(response(206), expected: 100, size: 100)?.transient, true)
        for range in ["bytes 0-99/200", "bytes 0-80/100", "bytes */100", "bytes 100-99/100",
                      "bytes +1-99/100", "bytes 0-99/*", "bytes 0-99/1000x", "items 0-99/100"] {
            let partial = response(206, ["Content-Range": range])
            XCTAssertEqual(Downloads.transferFailure(partial, expected: 100, size: 100)?.transient, true, range)
        }
        let tail = response(206, ["Content-Range": "bytes 40-99/100"])
        XCTAssertEqual(Downloads.transferFailure(tail, expected: 60, size: 60)?.transient, true)
        XCTAssertEqual(Downloads.transferFailure(response(416), expected: 0, size: 0)?.transient, true)
        XCTAssertEqual(Downloads.transferFailure(response(404), expected: 0, size: 0)?.transient, false)
    }

    func testOnlyRecoverableBackgroundCancellationsRetry() {
        func cancelled(_ reason: Int) -> URLError {
            URLError(.cancelled, userInfo: [NSURLErrorBackgroundTaskCancelledReasonKey: reason])
        }
        XCTAssertTrue(Downloads.isTransient(URLError(.networkConnectionLost)))
        XCTAssertTrue(Downloads.isTransient(cancelled(NSURLErrorCancelledReasonInsufficientSystemResources)))
        XCTAssertTrue(Downloads.isTransient(cancelled(NSURLErrorCancelledReasonUserForceQuitApplication)))
        XCTAssertFalse(Downloads.isTransient(cancelled(NSURLErrorCancelledReasonBackgroundUpdatesDisabled)))
        XCTAssertFalse(Downloads.isTransient(URLError(.cancelled)))
        XCTAssertFalse(Downloads.isTransient(URLError(.serverCertificateUntrusted)))
    }
}
