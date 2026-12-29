import XCTest
import Combine
@testable import Podcast

final class ReaderModelTests: XCTestCase {
    private let local = URL(string: "https://reader.invalid/one")!
    private let remote = URL(string: "freshrss://account/feed/7")!

    private func article(_ guid: String, source: URL? = nil, at date: Date? = nil) -> ReaderArticle {
        ReaderArticle(feedURL: source ?? local, guid: guid, title: guid, text: "", link: nil, date: date,
                      html: "", authors: [], received: Date(timeIntervalSince1970: 100))
    }

    private func guid(_ number: Int) -> String {
        "tag:google.com,2005:reader/item/" + String(format: "%016llx", number)
    }

    // 每个用例仅使用自己的临时目录和偏好域。默认隐藏本机订阅，打开后再显示，避免触发网络刷新。
    private func cache(_ feeds: [ReaderFeed]) throws -> (files: ReaderFiles, defaults: UserDefaults, directory: URL) {
        let name = "ReaderTests-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try FileManager.default.removeItem(at: directory)
        }
        for feed in feeds {
            let path = directory.appendingPathComponent(feed.fileID.uuidString + ".json")
            try JSONEncoder().encode(feed).write(to: path, options: .atomic)
        }
        return (ReaderFiles(directory: directory), defaults, directory)
    }

    func testMergePreservesReadStateAndArchivedStarsWithDuplicateIDs() {
        var current = article("updated")
        current.isRead = true
        var archived = article("old")
        archived.isStarred = true
        var feed = ReaderFeed(url: local, title: "原刊名", articles: [current, current, archived, article("drop")])
        let published = Date(timeIntervalSince1970: 200)
        var replacement = article("updated", at: published)
        replacement.html = "<b>更新</b>"
        replacement.received = published
        let new = (0..<199).map { article(String($0), at: published) }
        feed.merge(ReaderFeed(url: local, title: "新刊名", articles: [replacement, replacement] + new))
        XCTAssertEqual(feed.articles.count, 201)
        XCTAssertEqual(feed.title, "新刊名")
        XCTAssertEqual(feed.articles.last, archived)
        XCTAssertEqual(feed.articles.prefix(200).map(\.guid), (new + [replacement]).map(\.guid).sorted())
        XCTAssertEqual(feed.articles[199].html, replacement.html)
        XCTAssertTrue(feed.articles[199].isRead)
        XCTAssertEqual(feed.articles[199].received, current.received)
    }

    func testBadFilesDoNotBlockGoodSubscriptionsOrOverwriteOriginals() async throws {
        let another = URL(string: "https://reader.invalid/another")!
        let rows = [article("one"), article("one"), article("two", source: another)]
        let feed = ReaderFeed(url: local, title: "保留", articles: rows)
        var copy = feed
        copy.fileID = UUID()
        copy.title = "陈旧副本"
        let db = try cache([feed, copy])
        let original = db.directory.appendingPathComponent(feed.fileID.uuidString + ".json")
        let duplicate = db.directory.appendingPathComponent(copy.fileID.uuidString + ".json")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: duplicate.path)
        let invalid = db.directory.appendingPathComponent("broken.json")
        try Data("{".utf8).write(to: invalid)
        let snapshot = try await db.files.load()
        XCTAssertEqual(snapshot.skipped, 2)
        XCTAssertEqual(snapshot.feeds.count, 1)
        XCTAssertEqual(snapshot.feeds.first?.fileID, feed.fileID)
        XCTAssertEqual(snapshot.feeds.first?.articles, [rows[0]])
        XCTAssertEqual(try Data(contentsOf: invalid), Data("{".utf8))
        XCTAssertEqual(try JSONDecoder().decode(ReaderFeed.self, from: Data(contentsOf: original)), feed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: duplicate.path))
        db.files.save(feed, deleting: true) { XCTFail("取消订阅失败") }
        await db.files.flush()
        let reopened = try await db.files.load()
        XCTAssertTrue(reopened.feeds.isEmpty)
        XCTAssertEqual(reopened.skipped, 1)
        XCTAssertEqual(try Data(contentsOf: invalid), Data("{".utf8))
    }

    func testInvalidAccountIDsCannotCollideWithLocalSubscriptionAddresses() async throws {
        let cases = [
            ReaderFeed(url: remote, title: "缺少远程 ID", articles: []),
            ReaderFeed(url: remote, title: "远程 ID 错配", articles: [], remoteID: "feed/8"),
            ReaderFeed(url: local, title: "本机源错配", articles: [], remoteID: "feed/7")
        ]
        let db = try cache(cases)
        let loaded = try await db.files.load()
        XCTAssertEqual(loaded.skipped, cases.count)
        XCTAssertTrue(loaded.feeds.isEmpty)
    }

    @MainActor
    private func withoutWritableDirectory(_ directory: URL, perform: () async -> Void) async throws {
        let files = FileManager.default
        let alternate = directory.appendingPathExtension("backup")
        let blocker = URL(fileURLWithPath: directory.path, isDirectory: false)
        try files.moveItem(at: directory, to: alternate)
        defer {
            try? files.removeItem(at: blocker)
            try? files.moveItem(at: alternate, to: directory)
        }
        try Data([0]).write(to: blocker)
        await perform()
    }

    @MainActor
    func testRefreshRetriesLastFailedEditAndDeletionEvenWithNoVisibleFeeds() async throws {
        let row = article("one")
        let feed = ReaderFeed(url: local, title: "订阅", articles: [row])
        let db = try cache([feed])
        let store = ReaderStore(files: db.files, defaults: db.defaults)
        await store.open()
        store.showLocal = true
        try await withoutWritableDirectory(db.directory) {
            store.toggleStar(row)
            let saved = await db.files.flush()
            XCTAssertFalse(saved)
            store.markRead([row])
            let latest = await db.files.flush()
            XCTAssertFalse(latest)
            XCTAssertNotNil(store.notice)
        }
        store.showLocal = false
        await store.refresh()
        XCTAssertNil(store.notice)
        let restored = try await db.files.load()
        XCTAssertEqual(restored.feeds.first?.articles.first?.isRead, true)
        XCTAssertEqual(restored.feeds.first?.articles.first?.isStarred, true)
        store.showLocal = true
        try await withoutWritableDirectory(db.directory) {
            store.toggleRead(row)
            await db.files.flush()
            store.remove(feed)
            let deleted = await db.files.flush()
            XCTAssertFalse(deleted)
            XCTAssertNotNil(store.notice)
        }
        await store.open()
        XCTAssertNil(store.notice)
        let reopened = try await db.files.load()
        XCTAssertTrue(reopened.feeds.isEmpty)
    }

    func testQueuedWritesKeepLastStateAndDeletionWins() async throws {
        let db = try cache([])
        var feed = ReaderFeed(url: local, title: "初始", articles: [article("one")])
        for i in 0..<100 {
            feed.title = String(i)
            db.files.save(feed) { XCTFail("写入失败") }
        }
        await db.files.flush()
        let loaded = try await db.files.load()
        XCTAssertEqual(loaded.feeds, [feed])
        db.files.save(feed) { XCTFail("写入失败") }
        db.files.save(feed, deleting: true) { XCTFail("取消订阅失败") }
        await db.files.flush()
        db.files.save(feed, deleting: true) { XCTFail("重复取消不应报错") }
        await db.files.flush()
        let removed = try await db.files.load()
        XCTAssertTrue(removed.feeds.isEmpty)
    }

    @MainActor
    func testReadAndStarUseCurrentStateAndDoNotInvalidateSearch() async throws {
        let second = URL(string: "https://reader.invalid/two")!
        let a = ReaderFeed(url: local, title: "B", articles: [article("shared")])
        let b = ReaderFeed(url: second, title: "A", articles: [article("shared", source: second)])
        let db = try cache([a, b])
        let store = ReaderStore(files: db.files, defaults: db.defaults)
        await store.open()
        XCTAssertTrue(store.articles.isEmpty)
        store.showLocal = true
        let revision = store.contentRevision
        let snapshot = try XCTUnwrap(store.articles.first)
        XCTAssertEqual(snapshot.feedURL, local)
        store.toggleStar(snapshot)
        store.markRead([snapshot, snapshot])
        XCTAssertEqual(store.articles.map(\.isStarred), [true, false])
        XCTAssertEqual(store.articles.map(\.isRead), [true, false])
        XCTAssertEqual(store.feeds.map(\.unreadCount), [1, 0])
        store.toggleStar(snapshot)
        store.toggleRead(snapshot)
        XCTAssertEqual(store.articles, [a.articles[0], b.articles[0]])
        store.markRead(store.articles)
        XCTAssertTrue(store.articles.allSatisfy(\.isRead))
        XCTAssertEqual(store.contentRevision, revision)
        await db.files.flush()
        let saved = try await db.files.load()
        XCTAssertTrue(saved.feeds.flatMap(\.articles).allSatisfy(\.isRead))
        store.showLocal = false
        XCTAssertTrue(store.articles.isEmpty)
        XCTAssertGreaterThan(store.contentRevision, revision)
    }

    @MainActor
    func testHomeShowsRolling24HoursAcrossMidnightAndDST() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 10, hour: 10)))
        let start = now.addingTimeInterval(-86_400)
        XCTAssertEqual(calendar.component(.hour, from: start), 9)
        var undated = article("received")
        undated.received = now.addingTimeInterval(-12 * 3600)
        let rows = [article("before", at: start.addingTimeInterval(-1)),
                    article("start", at: start), undated,
                    article("now", at: now), article("future", at: now.addingTimeInterval(1))]
        let db = try cache([ReaderFeed(url: local, title: "日期", articles: rows)])
        let store = ReaderStore(files: db.files, defaults: db.defaults)
        await store.open()
        store.showLocal = true
        XCTAssertEqual(store.recentArticles(endingAt: now).map(\.guid), ["now", "received", "start"])
        XCTAssertEqual(store.recentArticles(endingAt: now.addingTimeInterval(1)).map(\.guid), ["future", "now", "received"])
        XCTAssertTrue(store.recentArticles(endingAt: now.addingTimeInterval(86_402)).isEmpty)
    }

    @MainActor
    func testFirstCachedPageIsReadableBeforeFullLoadAndOfflineRefresh() async throws {
        let lastNight = Date().addingTimeInterval(-23 * 3600)
        let rows = (1...8).map { article(String($0), at: lastNight) }
        let first = ReaderFeed(url: local, title: "首批", articles: rows)
        let otherURL = URL(string: "https://reader.invalid/other")!
        let other = ReaderFeed(url: otherURL, title: "历史", articles: [article("old", source: otherURL)])
        let db = try cache([first, other])
        let path = db.directory.appendingPathComponent(other.fileID.uuidString + ".json")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: path.path)
        db.defaults.set(true, forKey: db.files.namespace + ".showLocal")
        let store = ReaderStore(files: db.files, defaults: db.defaults) { _, _ in throw URLError(.notConnectedToInternet) }
        var publishedEarly = false
        let observer = store.$feeds.sink { feeds in
            if !store.loaded && !feeds.isEmpty {
                XCTAssertEqual(feeds, [first])
                XCTAssertEqual(store.recentArticles().count, rows.count)
                publishedEarly = true
            }
        }
        await store.open()
        observer.cancel()
        XCTAssertTrue(publishedEarly)
        XCTAssertNotNil(store.notice)
        XCTAssertEqual(store.recentArticles().count, rows.count)
        XCTAssertEqual(store.articles.count, rows.count + 1)
    }

    @MainActor
    func testFreshRSSFollowsEncodedCursorAndFetchesOnlyMissingOrLegacyContents() async throws {
        let api = FreshFixture()
        api.ids = { query in
            if query["xt"] != nil {
                if query["c"] != nil { return #"{"itemRefs":[{"id":"3"}]}"# }
                return #"{"itemRefs":[{"id":"1"}],"continuation":"9+ab/xy=="}"#
            }
            if query["s"]?.hasSuffix("/starred") == true { return #"{"itemRefs":[{"id":"2"}]}"# }
            return #"{"itemRefs":[{"id":"4"}]}"#
        }
        var legacy = article(guid(2), source: remote)
        legacy.authors = nil
        var previous = article(guid(5), source: remote)
        previous.isStarred = true
        let cached = ReaderFeed(url: remote, title: "旧刊名", articles: [article(guid(1), source: remote), legacy, previous],
                                remoteID: "feed/7")
        let earliest = Int(Date().timeIntervalSince1970) - 86_400
        let feeds = try await api.client.sync(cached: [cached])
        let since = try XCTUnwrap(api.requests.compactMap { request in
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "ot" }?.value.flatMap(Int.init)
        }.first)
        XCTAssertTrue((earliest...(Int(Date().timeIntervalSince1970) - 86_400)).contains(since))
        let feed = try XCTUnwrap(feeds.first)
        XCTAssertEqual(feed.fileID, cached.fileID)
        XCTAssertEqual(feed.title, "海岸")
        XCTAssertEqual(feed.folder, "本地")
        XCTAssertEqual(Set(feed.articles.filter { !$0.isRead }.map(\.guid)), [guid(1), guid(3)])
        XCTAssertEqual(feed.articles.filter(\.isStarred).map(\.guid), [guid(2)])
        XCTAssertEqual(feed.articles.first { $0.guid == legacy.guid }?.received, legacy.received)
        XCTAssertEqual(feed.articles.first { $0.guid == legacy.guid }?.authors, ["甲", "乙"])
        XCTAssertEqual(feed.articles.first { $0.guid == legacy.guid }?.contentBase?.absoluteString,
                       "https://reader.invalid/home/")
        XCTAssertEqual(feed.articles.first { $0.guid == guid(1) }?.contentBase?.absoluteString,
                       "https://reader.invalid/site/")
        XCTAssertEqual(Set(api.contents.flatMap { $0 }), [guid(2), guid(3), guid(4)])
        XCTAssertTrue(api.requests.contains { $0.url?.absoluteString.contains("c=9%2Bab") == true })
    }

    @MainActor
    func testDamagedPendingEntryDoesNotPreventRecoveryOfOtherEdits() async throws {
        let row = article(guid(1), source: remote)
        let feed = ReaderFeed(url: remote, title: "海岸", articles: [row], remoteID: "feed/7")
        let db = try cache([feed])
        let api = FreshFixture()
        let key = db.files.namespace + ".freshChanges"
        let payload = Data(#"{"\#(row.guid)":{"guid":"\#(row.guid)","starred":true},"bad":{"read":"unknown"}}"#.utf8)
        db.defaults.set(payload, forKey: key)
        api.ids = { query in query["s"]?.hasSuffix("/starred") == true ? #"{"itemRefs":[{"id":"1"}]}"# : #"{"itemRefs":[]}"# }
        let store = ReaderStore(files: db.files, defaults: db.defaults, client: api.client)
        await store.open()
        await db.files.flush()
        XCTAssertEqual(api.edits.count, 1)
        XCTAssertEqual(store.articles.first?.isStarred, true)
        XCTAssertNil(db.defaults.data(forKey: key))
        XCTAssertEqual(db.defaults.data(forKey: key + ".unreadable"), payload)
        XCTAssertNotNil(store.notice)
    }

    @MainActor
    func testRecoveredEditRemainsOnDiskWhenPullFailsAfterCommit() async throws {
        let row = article(guid(1), source: remote)
        let feed = ReaderFeed(url: remote, title: "海岸", articles: [row], remoteID: "feed/7")
        let db = try cache([feed])
        let api = FreshFixture()
        let key = db.files.namespace + ".freshChanges"
        let pending = [row.guid: FreshChange(guid: row.guid, starred: true)]
        db.defaults.set(try JSONEncoder().encode(pending), forKey: key)
        api.ids = { _ in #"{"itemRefs":[],"continuation":"loop"}"# }
        let store = ReaderStore(files: db.files, defaults: db.defaults, client: api.client)
        let success = await store.refreshInBackground()
        XCTAssertFalse(success)
        XCTAssertNil(db.defaults.data(forKey: key))
        XCTAssertEqual(api.edits.count, 1)
        let restored = try await db.files.load()
        XCTAssertEqual(restored.feeds.first?.articles.first?.isStarred, true)
    }

    @MainActor
    func testPendingEditsRestoreBeforeSessionWithoutExposingRemoteRows() async throws {
        let row = article(guid(1), source: remote)
        let feed = ReaderFeed(url: remote, title: "海岸", articles: [row], remoteID: "feed/7")
        let db = try cache([feed])
        let key = db.files.namespace + ".freshChanges"
        let payload = try JSONEncoder().encode([row.guid: FreshChange(guid: row.guid, read: true)])
        db.defaults.set(payload, forKey: key)
        let store = ReaderStore(files: db.files, defaults: db.defaults)
        await store.open()
        XCTAssertFalse(store.connected)
        XCTAssertTrue(store.articles.isEmpty)
        XCTAssertEqual(db.defaults.data(forKey: key), payload)
        let saved = try await db.files.load()
        XCTAssertEqual(saved.feeds.first?.articles.first?.isRead, true)
    }

    @MainActor
    func testLoginRenewalKeepsPendingEditsAndExplicitLogoutClearsAccountOnly() async throws {
        let row = article(guid(1), source: remote)
        let account = ReaderFeed(url: remote, title: "海岸", articles: [row], remoteID: "feed/7")
        let onDevice = ReaderFeed(url: local, title: "本机", articles: [article("one")])
        let db = try cache([account, onDevice])
        let key = db.files.namespace + ".freshChanges"
        let payload = try JSONEncoder().encode([row.guid: FreshChange(guid: row.guid, starred: true)])
        db.defaults.set(payload, forKey: key)
        let api = FreshFixture()
        api.rejectEdits = true
        let store = ReaderStore(files: db.files, defaults: db.defaults, client: api.client)
        await store.open()
        XCTAssertNotNil(db.defaults.data(forKey: key))
        api.rejectEdits = false
        api.ids = { query in query["s"]?.hasSuffix("/starred") == true ? #"{"itemRefs":[{"id":"1"}]}"# : #"{"itemRefs":[]}"# }
        try await store.login(password: "test-only")
        await store.refresh()
        let limit = Date(timeIntervalSinceNow: 3)
        while store.busy && Date() < limit { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(store.busy)
        XCTAssertNil(db.defaults.data(forKey: key))
        XCTAssertTrue(store.connected)
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.articles.first?.isStarred, true)
        XCTAssertTrue(api.requests.contains { $0.value(forHTTPHeaderField: "Authorization") == "GoogleLogin auth=renewed" })
        store.logout()
        XCTAssertFalse(store.connected)
        await db.files.flush()
        let saved = try await db.files.load()
        XCTAssertEqual(saved.feeds, [onDevice])
    }

    @MainActor
    func testNewStarSurvivesPruningWhenUploadFails() async throws {
        let rows = (1...201).map { index in
            var item = article(guid(index), source: remote, at: Date(timeIntervalSince1970: Double(index)))
            item.isRead = true
            return item
        }
        let feed = ReaderFeed(url: remote, title: "海岸", articles: rows.reversed(), remoteID: "feed/7")
        let db = try cache([feed])
        let api = FreshFixture()
        api.rejectEdits = true
        let store = ReaderStore(files: db.files, defaults: db.defaults, client: api.client)
        api.onList = { [weak store] in store?.toggleStar(rows[0]) }
        let success = await store.refreshInBackground()
        XCTAssertFalse(success)
        XCTAssertEqual(store.articles.count, 201)
        XCTAssertEqual(store.articles.last?.isStarred, true)
        let saved = try await db.files.load()
        XCTAssertEqual(saved.feeds.first?.articles.last?.isStarred, true)
    }

    @MainActor
    func testFreshRSSBatchesBodiesAndKeepsEveryRequestedID() async throws {
        let api = FreshFixture()
        let items = (1...102).map { #"{"id":"\#($0)"}"# }.joined(separator: ",")
        api.ids = { _ in #"{"itemRefs":[\#(items)]}"# }
        let feeds = try await api.client.sync(cached: [])
        XCTAssertEqual(api.contents.map(\.count).sorted(), [2, 50, 50])
        XCTAssertEqual(Set(feeds.flatMap(\.articles).map(\.guid)), Set((1...102).map(guid)))
    }

    @MainActor
    func testFreshRSSUsesSummaryWhenContentIsEmptyAndSkipsInvalidLinks() async throws {
        let api = FreshFixture()
        api.ids = { _ in #"{"itemRefs":[{"id":"1"}]}"# }
        api.item = { id in
            """
            {"id":"\(id)","origin":{"streamId":"feed/7"},
             "canonical":[{"href":"javascript:void(0)"},{"href":"article/index.html"}],
             "content":{"content":"<!-- hidden -->"},"summary":{"content":"<p>海边</p>"}}
            """
        }
        let feeds = try await api.client.sync(cached: [])
        let row = try XCTUnwrap(feeds.first?.articles.first)
        XCTAssertEqual(row.link?.absoluteString, "https://reader.invalid/site/article/index.html")
        XCTAssertNil(row.contentBase)
        XCTAssertEqual(row.text, "海边")
        XCTAssertEqual(row.html, "<p>海边</p>")
    }

    func testPartialSubscriptionListDoesNotLookLikeAnEmptyAccount() async throws {
        let url = try XCTUnwrap(URL(string: "https://reader.invalid/api/greader.php"))
        for status in [200, 206] {
            let client = FreshRSS(endpoint: url, auth: "test") { request in
                let headers = status == 200 ? ["Content-Range": "bytes 0-19/500"] : [:]
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                             headerFields: headers))
                return (Data(#"{"subscriptions":[]}"#.utf8), response)
            }
            do {
                _ = try await client.sync(cached: [])
                XCTFail("不完整的清单不能用来删除已有订阅")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("不完整"))
            }
        }
    }

    func testFreshLoginEscapesFormAndDoesNotPutCredentialsInURL() async throws {
        let url = URL(string: "https://reader.invalid/api/greader.php")!
        let password = "测试 +&=?"
        let token = try await FreshRSS.login(endpoint: url, username: "user", password: password) { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.url?.query)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            var components = URLComponents()
            components.percentEncodedQuery = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertEqual(components.queryItems?.first { $0.name == "Passwd" }?.value, password)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data("SID=ignored\nAuth=user/test\n".utf8), response)
        }
        XCTAssertEqual(token, "user/test")
    }

    @MainActor
    func testFreshEditBatchesAndMergesReadAndStarIndependently() async throws {
        let api = FreshFixture()
        var changes = (1...202).map { FreshChange(guid: guid($0), read: true) }
        changes.append(FreshChange(guid: guid(1), read: false, starred: true))
        changes.append(FreshChange(guid: guid(1), starred: false))
        try await api.client.send(changes)
        XCTAssertEqual(api.edits.count, 4)
        var read: [String] = []
        var removed = Set<String>()
        for form in api.edits {
            let ids = form.filter { $0.name == "i" }.compactMap(\.value)
            XCTAssertLessThanOrEqual(ids.count, 200)
            XCTAssertEqual(form.first { $0.name == "T" }?.value, "session+token")
            if let action = form.first(where: { $0.name == "r" })?.value {
                XCTAssertEqual(ids, [guid(1)])
                removed.insert(action)
            } else {
                XCTAssertEqual(form.first { $0.name == "a" }?.value, "user/-/state/com.google/read")
                read += ids
            }
        }
        XCTAssertEqual(Set(read), Set((2...202).map(guid)))
        XCTAssertEqual(removed, ["user/-/state/com.google/read", "user/-/state/com.google/starred"])
    }

    @MainActor
    func testEditsDuringSyncSurviveTheSnapshotAndAnOfflineRetry() async throws {
        let row = article(guid(1), source: remote)
        let feed = ReaderFeed(url: remote, title: "海岸", articles: [row], remoteID: "feed/7")
        let db = try cache([feed])
        let api = FreshFixture()
        api.ids = { query in query["xt"] == nil ? #"{"itemRefs":[]}"# : #"{"itemRefs":[{"id":"1"}]}"# }
        api.rejectEdits = true
        let first = ReaderStore(files: db.files, defaults: db.defaults, client: api.client)
        api.onList = { [weak first] in
            first?.toggleStar(row)
            first?.markRead([row])
        }
        let failed = await first.refreshInBackground()
        XCTAssertFalse(failed)
        XCTAssertNotNil(first.notice)
        XCTAssertEqual(first.articles.first?.isRead, true)
        XCTAssertEqual(first.articles.first?.isStarred, true)
        let key = db.files.namespace + ".freshChanges"
        XCTAssertNotNil(db.defaults.data(forKey: key))

        let retry = FreshFixture()
        retry.ids = { query in query["xt"] == nil ? #"{"itemRefs":[{"id":"1"}]}"# : #"{"itemRefs":[]}"# }
        let second = ReaderStore(files: db.files, defaults: db.defaults, client: retry.client)
        let success = await second.refreshInBackground()
        XCTAssertTrue(success)
        XCTAssertNil(second.notice)
        XCTAssertNil(db.defaults.data(forKey: key))
        XCTAssertEqual(retry.requests.first?.url?.lastPathComponent, "token")
        XCTAssertEqual(retry.edits.map { $0.first { $0.name == "a" }?.value?.components(separatedBy: "/").last },
                       ["read", "starred"])
        XCTAssertEqual(second.articles, first.articles)
    }

    @MainActor
    func testEditsDuringLocalRefreshAreKeptAndSentBeforeBackgroundCompletion() async throws {
        @MainActor final class Interaction {
            var onFetch: () -> Void = {}
            func perform() { onFetch() }
        }
        let interaction = Interaction()
        let localRow = article("local")
        let remoteRow = article(guid(1), source: remote)
        let onDevice = ReaderFeed(url: local, title: "本机", articles: [localRow])
        let account = ReaderFeed(url: remote, title: "海岸", articles: [remoteRow], remoteID: "feed/7")
        let db = try cache([onDevice, account])
        let api = FreshFixture()
        let store = ReaderStore(files: db.files, defaults: db.defaults, client: api.client) { url, discover in
            XCTAssertFalse(discover)
            XCTAssertEqual(url, onDevice.url)
            await interaction.perform()
            return onDevice
        }
        await store.open()
        store.showLocal = true
        let revision = store.contentRevision
        interaction.onFetch = { [weak store] in
            store?.markRead([localRow])
            store?.toggleStar(remoteRow)
        }
        let success = await store.refreshInBackground()
        XCTAssertTrue(success)
        XCTAssertEqual(api.edits.count, 1)
        XCTAssertEqual(store.contentRevision, revision)
        XCTAssertEqual(store.articles.first { $0.id == remoteRow.id }?.isStarred, true)
        XCTAssertEqual(store.articles.first { $0.id == localRow.id }?.isRead, true)
        let saved = try await db.files.load()
        XCTAssertTrue(saved.feeds.flatMap(\.articles).allSatisfy(\.isRead))
    }

    @MainActor
    func testCancelledAddDoesNotLeaveAnEmptySubscription() async throws {
        let db = try cache([])
        let feed = ReaderFeed(url: local, title: "取消", articles: [article("cancelled")])
        let store = ReaderStore(files: db.files, defaults: db.defaults) { _, discover in
            XCTAssertTrue(discover)
            withUnsafeCurrentTask { $0?.cancel() }
            return feed
        }
        await store.open()
        let address = local.absoluteString
        let add = Task { try await store.add(address) }
        do { try await add.value; XCTFail("取消后的订阅不应写入") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(store.busy)
        XCTAssertTrue(store.feeds.isEmpty)
        let saved = try await db.files.load()
        XCTAssertTrue(saved.feeds.isEmpty)
    }

    @MainActor
    func testBackgroundExpiryCancelsInFlightPushWithoutLosingTheEdit() async throws {
        let row = article(guid(1), source: remote)
        let feed = ReaderFeed(url: remote, title: "海岸", articles: [row], remoteID: "feed/7")
        let db = try cache([feed])
        let api = FreshFixture()
        let store = ReaderStore(files: db.files, defaults: db.defaults, client: api.client)
        await store.open()
        store.toggleStar(row)
        let refresh = Task { await store.refreshInBackground() }
        api.beforeToken = { [weak store] in
            let limit = Date(timeIntervalSinceNow: 3)
            while store?.busy == false && Date() < limit { await Task.yield() }
            refresh.cancel()
            try await Task.sleep(nanoseconds: 2_000_000_000)
            XCTFail("后台任务取消时还在等待自动发送")
        }
        let cancelled = await refresh.value
        XCTAssertFalse(cancelled)
        let key = db.files.namespace + ".freshChanges"
        XCTAssertNotNil(db.defaults.data(forKey: key))
        XCTAssertTrue(api.edits.isEmpty)
        api.beforeToken = nil
        api.ids = { query in query["s"]?.hasSuffix("/starred") == true ? #"{"itemRefs":[{"id":"1"}]}"# : #"{"itemRefs":[]}"# }
        let recovered = await store.refreshInBackground()
        XCTAssertTrue(recovered)
        XCTAssertEqual(api.edits.count, 1)
        XCTAssertNil(db.defaults.data(forKey: key))
    }

    @MainActor
    func testRepeatingPaginationCursorDoesNotReplaceCachedArticles() async throws {
        let feed = ReaderFeed(url: remote, title: "原刊名", articles: [article(guid(1), source: remote)], remoteID: "feed/7")
        let db = try cache([feed])
        let api = FreshFixture()
        api.ids = { _ in #"{"itemRefs":[],"continuation":"loop"}"# }
        let store = ReaderStore(files: db.files, defaults: db.defaults, client: api.client)
        await store.open()
        XCTAssertNotNil(store.notice)
        XCTAssertEqual(store.feeds, [feed])
        XCTAssertLessThanOrEqual(api.requests.count, 9)
    }
}

// 只接收内存中的请求，不启动服务器或访问用户的 FreshRSS 实例。
@MainActor
private final class FreshFixture {
    private(set) var requests: [URLRequest] = []
    private(set) var contents: [[String]] = []
    private(set) var edits: [[URLQueryItem]] = []
    var ids: ([String: String]) -> String = { _ in #"{"itemRefs":[]}"# }
    var item: (String) -> String = { id in
        #"{"id":"\#(id)","origin":{"streamId":"feed/7","htmlUrl":"https://reader.invalid/home/?temp=secret#top"},"author":"甲; 乙"}"#
    }
    var rejectEdits = false
    var onList: (() -> Void)?
    var beforeToken: (() async throws -> Void)?
    private var token = "test"

    var client: FreshRSS {
        FreshRSS(endpoint: URL(string: "https://reader.invalid/api/greader.php")!, auth: "test") {
            try await self.respond(to: $0)
        }
    }

    private func respond(to request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = try XCTUnwrap(request.url)
        if url.lastPathComponent != "ClientLogin" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "GoogleLogin auth=" + token)
        }
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var body = URLComponents()
        body.percentEncodedQuery = request.httpBody.map { String(decoding: $0, as: UTF8.self) }
        let form = body.queryItems ?? []
        let value: String
        var status = 200
        switch url.lastPathComponent {
        case "ClientLogin":
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            token = "renewed"
            value = "Auth=" + token
        case "list":
            onList?()
            value = #"{"subscriptions":[{"id":"feed/7","title":"海岸","htmlUrl":"https://reader.invalid/site/?temp=1#top","categories":[{"label":"本地"}]}]}"#
        case "ids":
            value = ids(Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") }))
        case "contents":
            let batch = form.filter { $0.name == "i" }.compactMap(\.value)
            contents.append(batch)
            let items = batch.map(item)
            value = #"{"items":[\#(items.joined(separator: ","))]}"#
        case "token":
            try await beforeToken?()
            value = "session+token"
        case "edit-tag":
            edits.append(form)
            if rejectEdits { status = 503 }
            value = "OK"
        default:
            XCTFail("未预期的 FreshRSS 请求 \(url.lastPathComponent)")
            throw URLError(.badURL)
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(value.utf8), response)
    }
}
