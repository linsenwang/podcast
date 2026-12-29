import XCTest
@testable import Podcast

final class FinishedItemCleanupTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86400

    private func item(_ id: String, age: TimeInterval, ready: Bool = true) -> Download {
        let episode = Episode(id: id, url: URL(string: "https://example.org/item.mp3")!, title: id, artist: "节目",
                              artwork: nil, duration: 60, published: 0, position: 0)
        return Download(episode: episode, token: UUID(), created: now.addingTimeInterval(-age), bytes: ready ? 1 : 0)
    }

    private func history(_ ids: [String]) -> SyncDocument {
        let old = now.addingTimeInterval(-4 * day).timeIntervalSince1970 * 1000
        var history = SyncDocument()
        for id in ids {
            history.progress[id] = ListeningRecord(p: 60, d: 60, f: 1, c: old, v: 1)
            history.pins?[id] = ListeningRecord(u: old, on: 1, v: 2)
        }
        return history
    }

    func testRecheckAfterSyncKeepsRevertedCompletion() {
        var local = history(["one"])
        let files = ["one": item("one", age: 2 * day)]
        func plan() -> FinishedItemCleanup {
            FinishedItemCleanup(history: local, downloads: files, active: nil, now: now,
                                unpinDays: 3, keepFinishedHours: 24)
        }
        let pending = plan()
        XCTAssertTrue(pending.hasExpiredItems)
        XCTAssertEqual(pending.pins, ["one"])
        XCTAssertEqual(pending.downloads.map(\.id), ["one"])
        var other = SyncDocument()
        other.update("one", position: 0, duration: 60, finished: false, version: 3)
        local.merge(other)
        let updated = plan()
        XCTAssertFalse(updated.hasExpiredItems)
        XCTAssertNil(updated.next)
        XCTAssertEqual(local.pins?["one"]?.on, 1)
    }

    func testNewPinAndNewDownloadHaveIndependentDeadlines() {
        var saved = history(["one"])
        saved.pins?["one"]?.u = now.addingTimeInterval(-2 * day).timeIntervalSince1970 * 1000
        let files = ["one": item("one", age: day / 2)]
        func plan(at time: Date) -> FinishedItemCleanup {
            FinishedItemCleanup(history: saved, downloads: files, active: nil, now: time,
                                unpinDays: 3, keepFinishedHours: 24)
        }
        XCTAssertFalse(plan(at: now).hasExpiredItems)
        XCTAssertEqual(plan(at: now).next, now.addingTimeInterval(day / 2))
        let first = plan(at: now.addingTimeInterval(day / 2))
        XCTAssertEqual(first.downloads.map(\.id), ["one"])
        XCTAssertTrue(first.pins.isEmpty)
        XCTAssertEqual(first.next, now.addingTimeInterval(day))
        let both = plan(at: now.addingTimeInterval(day))
        XCTAssertEqual(both.pins, ["one"])
        XCTAssertNil(both.next)
    }

    func testKeepActiveOrIncompleteAudioAndSkipDisabledRules() {
        var saved = history(["ready", "playing", "partial", "unknown"])
        saved.progress["unknown"]?.c = nil
        saved.pins?["playing"]?.on = 0
        let files = ["ready": item("ready", age: day), "playing": item("playing", age: day),
                     "partial": item("partial", age: day, ready: false), "unknown": item("unknown", age: day)]
        let plan = FinishedItemCleanup(history: saved, downloads: files, active: "playing", now: now,
                                       unpinDays: 3, keepFinishedHours: 24)
        XCTAssertEqual(plan.downloads.map(\.id), ["ready"])
        XCTAssertEqual(Set(plan.pins), ["ready", "partial"])
        let disabled = FinishedItemCleanup(history: saved, downloads: files, active: nil, now: now,
                                           unpinDays: 0, keepFinishedHours: 0)
        XCTAssertFalse(disabled.hasExpiredItems)
        XCTAssertNil(disabled.next)
    }
}
