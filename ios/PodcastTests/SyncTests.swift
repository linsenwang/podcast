import XCTest
@testable import Podcast

final class SyncTests: XCTestCase {
    @MainActor
    func testOfflineTestHost() {
        XCTAssertTrue(AppDelegate.runningUnitTests)
    }

    func testLamportOrderAndTombstonesSurviveRoundTrip() throws {
        var local = SyncDocument(device: "dev-aaa")
        local.update("a/1", position: 90, duration: 100, finished: true, version: 1)
        local.pin("a/1", version: 2)
        var peer = try JSONDecoder().decode(SyncDocument.self, from: JSONEncoder().encode(local))
        peer.device = "dev-bbb"
        peer.pin("a/1", version: 3)
        peer.update("a/1", position: 0, duration: 100, finished: false, version: 4)
        peer.progress["a/1"]?.u = 1
        let changes = local.merge(peer)
        XCTAssertTrue(changes.completion)
        XCTAssertTrue(changes.pins)
        XCTAssertEqual(local.progress["a/1"]?.c, 0)
        XCTAssertEqual(local.pins?["a/1"]?.on, 0)
        XCTAssertEqual(local.maxVersion, 4)
        XCTAssertFalse(local.merge(peer).any)
        XCTAssertFalse(peer.merge(local).any)
    }

    func testConcurrentProgressUsesSameTieBreakerAsWeb() {
        var a = SyncDocument(device: "dev-xyz")
        var b = SyncDocument(device: "dev-abc")
        a.update("a/1", position: 12, duration: 20, finished: false, version: 10)
        b.update("a/1", position: 15, duration: 20, finished: false, version: 10)
        XCTAssertFalse(a.merge(b).any)
        XCTAssertTrue(b.merge(a).progress)
        XCTAssertEqual(b.progress["a/1"]?.p, 12)
        XCTAssertEqual(b.progress["a/1"]?.dv, "xyz")
    }

    func testLegacyBookmarksAreReadableAndCannotUndoNewerProgress() throws {
        let json = #"{"progress":{"a/1":{"p":98,"d":100},"a/2":{"f":1}}}"#
        let legacy = try JSONDecoder().decode(SyncDocument.self, from: Data(json.utf8))
        var current = SyncDocument()
        current.update("a/2", position: 3, duration: 10, finished: false, version: 1)
        XCTAssertTrue(current.merge(legacy).completion)
        XCTAssertEqual(current.progress["a/1"]?.finished, true)
        XCTAssertEqual(current.progress["a/2"]?.finished, false)
    }

    func testInvalidRemoteRecordsCannotDisableFutureLocalEdits() {
        var current = SyncDocument()
        current.pin("a", version: 1)
        current.update("a", position: 10, duration: 100, finished: false, version: 2)
        var bad = SyncDocument(settingsV: .max)
        bad.pins = ["a": ListeningRecord(on: 2, v: 200)]
        bad.progress = [
            "a": ListeningRecord(p: 50, v: .max),
            "b": ListeningRecord(p: -3, v: 8),
            "c": ListeningRecord(v: 5),
            "d": ListeningRecord(p: 1, v: -1, dv: "z"),
            "e": ListeningRecord(p: 1e30, v: 9),
            "f": ListeningRecord(p: 1, f: 2, v: 7),
            "g": ListeningRecord(p: 1, v: 9_007_199_254_740_991)
        ]
        XCTAssertFalse(current.merge(bad).any)
        XCTAssertEqual(current.maxVersion, 2)
        XCTAssertEqual(current.progress["a"]?.p, 10)
        XCTAssertEqual(current.pins?["a"]?.on, 1)
    }

    func testInvalidCachedTimesDoNotOverflowLabels() {
        for invalid in [Double.infinity, .nan, -.infinity, 1e30] {
            XCTAssertEqual(clockText(invalid), "0:00")
            XCTAssertEqual(length(invalid), "1 秒")
        }
        XCTAssertEqual(clockText(3719.9), "1:01:59")
        XCTAssertEqual(length(3719.9), "1 小时 1 分")
    }

    func testCorruptLocalRecordDoesNotEraseOtherOfflineChangesOrOverwriteBackup() throws {
        for bad in [#"{"p":"oops","v":90}"#, #"{"p":-1,"v":90}"#, "false"] {
            let data = Data("""
              {"device":"dev-local","progress":{"good":{"p":12,"v":7},"bad":\(bad)},
               "pins":{"good":{"on":1,"v":8},"bad":{"on":3,"v":13}},
               "settingsV":9,"settings":{"speed":1.5,"speeds":[1,1.5],"speedsRev":2}}
              """.utf8)
            var restored = SyncDocument.restoreLocal(data)
            XCTAssertFalse(restored.intact)
            XCTAssertNotEqual(try XCTUnwrap(restored.history.device), "dev-local")
            XCTAssertEqual(restored.history.maxVersion, 9)
            XCTAssertEqual(restored.history.progress["good"]?.p, 12)
            XCTAssertEqual(restored.history.pins?["good"]?.on, 1)
            XCTAssertNil(restored.history.pins?["bad"])
            XCTAssertNil(restored.history.progress["bad"])
            XCTAssertEqual(restored.history.playback.speeds, [1, 1.5])
            let backup = SyncDocument(device: "dev-local", progress: [
                "good": ListeningRecord(p: 1, v: 1), "bad": ListeningRecord(p: 35, v: 6)
            ])
            restored.history.merge(backup)
            XCTAssertEqual(restored.history.progress["good"]?.p, 12)
            XCTAssertEqual(restored.history.progress["bad"]?.p, 35)
            let relaunched = SyncDocument.restoreLocal(try JSONEncoder().encode(restored.history))
            XCTAssertTrue(relaunched.intact)
            XCTAssertEqual(relaunched.history.device, restored.history.device)
        }
    }

    func testLocalRecoveryFixesMissingDeviceAndResetsOnlyInvalidSettingsRank() throws {
        let missing = SyncDocument.restoreLocal(Data(#"{"progress":{"item":{"p":12}}}"#.utf8))
        XCTAssertFalse(missing.intact)
        XCTAssertTrue(try XCTUnwrap(missing.history.device).hasPrefix("dev-"))
        XCTAssertEqual(missing.history.progress["item"]?.p, 12)
        for settings in [#"{"speed":-2}"#, #"{"speed":1,"speeds":[]}"#, #"{"speed":2,"speedsRev":0}"#, "null"] {
            var restored = SyncDocument.restoreLocal(Data("""
              {"device":"dev-local","progress":{},"settingsV":9,"settings":\(settings)}
              """.utf8))
            XCTAssertFalse(restored.intact)
            XCTAssertEqual(restored.history.maxVersion, 0)
            let backup = SyncDocument(settingsV: 8, settings: Speeds(speed: 1, speeds: [1, 2], speedsRev: 2))
            XCTAssertTrue(restored.history.merge(backup).settings)
            XCTAssertEqual(restored.history.playback.speeds, [1, 2])
        }
        var history = SyncDocument(device: "dev-legacy")
        history.changeSpeed(1.75, presets: nil, version: 19)
        history.settings?.speeds = nil
        let saved = SyncDocument.restoreLocal(try JSONEncoder().encode(history))
        XCTAssertTrue(saved.intact)
        XCTAssertEqual(saved.history.device, "dev-legacy")
        XCTAssertEqual(saved.history.maxVersion, 19)
    }

    func testDamagedSettingClockCannotOutrankRecoverableBackup() {
        for clock in [#""settingsV":"bad","settingsAt":999"#, #""settingsV":999,"settingsAt":"bad""#] {
            var local = SyncDocument.restoreLocal(Data("""
              {"device":"dev-abc","progress":{"one":{"p":8,"v":4}},\(clock),"settings":{"speed":3}}
              """.utf8))
            XCTAssertFalse(local.intact)
            XCTAssertEqual(local.history.maxVersion, 4)
            XCTAssertEqual(local.history.progress["one"]?.p, 8)
            let backup = SyncDocument(settingsAt: 10, settings: Speeds(speed: 1.25))
            XCTAssertTrue(local.history.merge(backup).settings)
            XCTAssertEqual(local.history.playback.speed, 1.25)
        }
    }

    func testBatchDoesNotResetCustomPresetsFromLegacyDevice() {
        let valid = SyncDocument(settingsV: 1, settings: Speeds(speed: 1.25, speeds: [1, 1.25], speedsRev: 2))
        let legacy = SyncDocument(settingsV: 3, settings: Speeds(speed: 2, speeds: [1, 2], speedsRev: 1))
        for devices in [[valid, legacy], [legacy, valid]] {
            var batch = SyncDocument()
            for remote in devices { batch.merge(remote, fallbackPresets: nil) }
            var current = SyncDocument()
            current.changeSpeed(1.5, presets: [1, 1.5, 2.5], version: 2)
            XCTAssertTrue(current.merge(batch).settings)
            XCTAssertEqual(current.playback.speed, 2)
            XCTAssertEqual(current.playback.speeds, [1, 1.5, 2.5])
        }
    }

    @MainActor
    func testDirectoryListingRechecksFilesWrittenInSameSecond() async throws {
        let modified = "Fri, 18 Dec 2026 00:00:00 GMT"
        let list = Data("""
        [{"name":"folder","type":"directory","mtime":"\(modified)"},
         {"name":"dev-local.json","type":"file","mtime":"\(modified)","size":20},
         {"name":"dev-remote.json","type":"file","mtime":"\(modified)","size":43}]
        """.utf8)
        var seen: [String: String] = [:]
        var history = SyncDocument()
        for round in 0...2 {
            let serverDate = round == 0 ? modified : "Fri, 18 Dec 2026 00:01:00 GMT"
            try await Server.pull(seen: seen, device: "dev-local", fetch: { path in
                let response = HTTPURLResponse(url: URL(string: "https://example.org/")!, statusCode: 200,
                                               httpVersion: nil, headerFields: ["Date": serverDate])!
                if path == "sync/" { return (list, response) }
                XCTAssertEqual(path, "sync/dev-remote.json")
                XCTAssertLessThan(round, 2, "确定已稳定的文件不必重复下载")
                let data = Data(#"{"progress":{"episode":{"p":\#(round),"v":\#(round + 1)}}}"#.utf8)
                return (data, response)
            }) { batch, version, stamps in
                history.merge(batch)
                XCTAssertEqual(version, round + 1)
                seen.merge(stamps) { _, value in value }
            }
            XCTAssertEqual(history.progress["episode"]?.p, Double(min(round, 1)))
        }
    }

    @MainActor
    func testTiedSettingsDoNotDependOnResponseOrder() async throws {
        let list = Data("""
        [{"name":"dev-b.json","mtime":"Fri, 18 Dec 2026 00:00:00 GMT","size":128},
         {"name":"dev-a.json","mtime":"Fri, 18 Dec 2026 00:00:00 GMT","size":128}]
        """.utf8)
        var history = SyncDocument()
        try await Server.pull(seen: [:], device: "dev-local", fetch: { path in
            let response = HTTPURLResponse(url: URL(string: "https://example.org/")!, statusCode: 200,
                                           httpVersion: nil, headerFields: nil)!
            if path == "sync/" { return (list, response) }
            let first = path == "sync/dev-a.json"
            if first { try await Task.sleep(nanoseconds: 20_000_000) }
            let speed = first ? 1.5 : 2.5
            return (Data("""
            {"progress":{},"settingsV":15,"settingsAt":123,"settings":{"speed":\(speed)}}
            """.utf8), response)
        }) { batch, _, _ in history.merge(batch) }
        XCTAssertEqual(history.playback.speed, 1.5)
    }

    @MainActor
    func testMultipleBatchesApplyOnlyFinalProgressAndUseCurrentPresets() async throws {
        let files = (0..<7).map { ["name": "dev-\($0).json", "mtime": "Fri, 18 Dec 2026 00:00:00 GMT"] }
        let listing = try JSONSerialization.data(withJSONObject: files)
        for edit in [false, true] {
            var history = SyncDocument()
            history.changeSpeed(1, presets: [1, 1.5], version: 1)
            var commits = 0
            try await Server.pull(seen: [:], device: "dev-local", fetch: { path in
                let response = HTTPURLResponse(url: URL(string: "https://example.org/")!, statusCode: 200,
                                               httpVersion: nil, headerFields: nil)!
                if path == "sync/" { return (listing, response) }
                var doc = SyncDocument()
                if path == "sync/dev-0.json" {
                    doc.changeSpeed(2, presets: [2, 3], version: 2)
                    doc.update("x", position: 100, duration: 100, finished: true, version: 3)
                    doc.update("y", position: 100, duration: 100, finished: true, version: 4)
                } else if path == "sync/dev-6.json" {
                    doc = SyncDocument(settingsV: 7, settings: Speeds(speed: 3, speedsRev: 1))
                    doc.update("x", position: 80, duration: 100, finished: false, version: 8)
                    doc.update("y", position: 0, duration: 100, finished: false, version: 9)
                }
                return (try JSONEncoder().encode(doc), response)
            }, observeVersion: { version in
                XCTAssertEqual(version, 4)
                XCTAssertEqual(commits, 0)
                if edit { history.changeSpeed(2, presets: [1, 2], version: version + 1) }
            }) { batch, version, stamps in
                commits += 1
                XCTAssertEqual(stamps.count, 7)
                XCTAssertEqual(version, 9)
                history.merge(batch)
                XCTAssertEqual(history.progress["x"]?.p, 80)
                XCTAssertEqual(history.progress["x"]?.finished, false)
                XCTAssertEqual(history.progress["y"]?.finished, false)
            }
            XCTAssertEqual(commits, 1)
            XCTAssertEqual(history.playback.speed, 3)
            XCTAssertEqual(history.playback.speeds, edit ? [1, 2] : [1, 1.5])
        }
    }

    func testClockNeverEmitsAnInvalidVersionAtSharedIntegerLimit() {
        XCTAssertEqual(SyncDocument.nextVersion(after: 17), 18)
        for clock in [9_007_199_254_740_989, 9_007_199_254_740_990, Int.max] {
            var history = SyncDocument()
            history.pin("a", version: SyncDocument.nextVersion(after: clock))
            XCTAssertEqual(history.maxVersion, 9_007_199_254_740_990)
            XCTAssertEqual(history.pins?["a"]?.valid, true)
        }
    }

    @MainActor
    func testPartialListingIsNotAnEmptyDirectory() async throws {
        do {
            try await Server.pull(seen: [:], device: "dev-local", fetch: { _ in
                (Data("[]".utf8), HTTPURLResponse(url: URL(string: "https://example.org/")!, statusCode: 206,
                                                  httpVersion: nil, headerFields: nil)!)
            }) { _, _, _ in XCTFail("不能使用不完整的响应") }
            XCTFail("不能接受部分文件列表")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
    }

    @MainActor
    func testPartialPullOnlyRemembersSuccessfulFiles() async throws {
        var seen: [String: String] = [:]
        do {
            try await Server.pull(seen: [:], device: "dev-local", fetch: { path in
                let response = HTTPURLResponse(url: URL(string: "https://example.org/")!, statusCode: 200,
                                               httpVersion: nil, headerFields: nil)!
                switch path {
                case "sync/":
                    return (Data("""
                    [{"name":"dev-ok.json","size":10,"mtime":"Fri, 18 Dec 2026 00:00:00 GMT"},
                     {"name":"dev-bad.json","size":10,"mtime":"Fri, 18 Dec 2026 00:00:00 GMT"}]
                    """.utf8), response)
                case "sync/dev-ok.json":
                    return (Data(#"{"progress":{"a":{"p":1,"v":8}}}"#.utf8), response)
                default: return (Data("{".utf8), response)
                }
            }) { batch, version, stamps in
                XCTAssertEqual(version, 8)
                XCTAssertEqual(batch.progress["a"]?.p, 1)
                seen = stamps
            }
            XCTFail("坏文件应提示稍后重试")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotParseResponse)
        }
        XCTAssertEqual(Array(seen.keys), ["dev-ok.json"])
    }
}

final class HistoryWriterTests: XCTestCase {
    @MainActor
    func testSynchronousSaveSupersedesPendingBookmarkWithoutLosingAcknowledgement() async throws {
        var writes = [(Data, Int?)]()
        let writer = HistoryWriter { writes.append(($0, $1)) }
        var history = SyncDocument()
        history.update("a", position: 25, duration: 100, finished: false, version: 1)
        writer.save(history, through: 5, deferred: true)
        XCTAssertEqual(writer.pendingRevision, 5)
        history.pin("a", version: 2)
        writer.save(history)
        await Task.yield()
        XCTAssertNil(writer.pendingRevision)
        XCTAssertEqual(writes.count, 1)
        let write = try XCTUnwrap(writes.first)
        XCTAssertEqual(write.1, 5)
        let saved = try JSONDecoder().decode(SyncDocument.self, from: write.0)
        XCTAssertEqual(saved.pins?["a"]?.on, 1)
        XCTAssertEqual(saved.progress["a"]?.p, 25)
    }

    @MainActor
    func testOnlyLatestScheduledBookmarkIsSaved() async throws {
        let done = expectation(description: "写入最新书签")
        var writes = [(Data, Int?)]()
        let writer = HistoryWriter { data, revision in
            writes.append((data, revision))
            done.fulfill()
        }
        var history = SyncDocument()
        for i in 1...30 {
            history.update("a", position: Double(i), duration: 100, finished: false, version: i)
            writer.save(history, through: i, deferred: true)
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertNil(writer.pendingRevision)
        XCTAssertEqual(writes.count, 1)
        let write = try XCTUnwrap(writes.first)
        XCTAssertEqual(write.1, 30)
        XCTAssertEqual(try JSONDecoder().decode(SyncDocument.self, from: write.0).progress["a"]?.p, 30)
    }
}
