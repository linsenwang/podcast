import XCTest
@testable import Podcast

final class CatalogTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("feeds.json") }
    private let body = Data("""
    {"feeds":[{"id":"show","title":"散步","episodes":[
        {"g":"a","p":1,"t":"第一期","u":"one.mp3"},
        {"g":"b","p":2,"t":"第二期","u":"two.mp3"}]}]}
    """.utf8)
    private let tag = #""feeds-v1""#

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func fresh(_ request: URLRequest) throws -> (Data, URLResponse) {
        XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
        let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200,
                                       httpVersion: nil, headerFields: ["ETag": tag])
        return (body, try XCTUnwrap(response))
    }

    func testRelaunchRevalidatesWithoutRewritingOrDecodingAnEmptyBody() async throws {
        let loaded = try await Catalog.load(force: false, previous: CatalogIndex(), at: file, fetch: fresh)
        let initial = try XCTUnwrap(loaded)
        XCTAssertEqual(initial.newest.map(\.id), ["show/b", "show/a"])
        let cached = await Catalog.cached(at: file)
        XCTAssertEqual(initial.feeds, cached.feeds)
        XCTAssertEqual(cached.etag, tag)
        let modified = Date(timeIntervalSince1970: 123456)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        for force in [true, false] {
            let unchanged = try await Catalog.load(force: force, previous: cached, at: file) { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), self.tag)
                XCTAssertEqual(request.url?.query, force ? "refresh=1" : nil)
                return (Data(), HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 304,
                                                httpVersion: nil, headerFields: nil)!)
            }
            XCTAssertNil(unchanged)
        }
        XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified)
    }

    func testLegacyCacheDoesNotSendAValidatorAndRecoversDuplicateFeeds() async throws {
        let loaded = try await Catalog.load(force: false, previous: CatalogIndex(), at: file, fetch: fresh)
        let feeds = try XCTUnwrap(loaded?.feeds)
        try JSONEncoder().encode(feeds + feeds).write(to: file)
        let cached = await Catalog.cached(at: file)
        XCTAssertEqual(cached.feeds, feeds)
        XCTAssertNil(cached.etag)
        let refreshed = try await Catalog.load(force: false, previous: cached, at: file, fetch: fresh)
        XCTAssertEqual(refreshed?.etag, tag)
    }

    func testCorruptCacheCannotAcceptNotModified() async throws {
        try Data("{".utf8).write(to: file)
        let cached = await Catalog.cached(at: file)
        XCTAssertTrue(cached.feeds.isEmpty)
        do {
            _ = try await Catalog.load(force: false, previous: cached, at: file) { request in
                (Data(), HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 304,
                                         httpVersion: nil, headerFields: nil)!)
            }
            XCTFail("缺少本地副本时不应接受 304")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
    }

    func testCatalogWithNoPlayableEpisodesCannotReplaceWorkingOfflineCopy() async throws {
        let loaded = try await Catalog.load(force: false, previous: CatalogIndex(), at: file, fetch: fresh)
        let working = try XCTUnwrap(loaded)
        let raw = Data("""
        {"feeds":[{"id":"broken","episodes":[{"u":" "},{"u":"file:///broken.wav"}]}]}
        """.utf8)
        do {
            _ = try await Catalog.load(force: true, previous: working, at: file) { request in
                (raw, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200,
                                      httpVersion: nil, headerFields: ["ETag": "invalid"])!)
            }
            XCTFail("异常空目录不能覆盖原订阅")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotParseResponse)
        }
        let recovered = await Catalog.cached(at: file)
        XCTAssertEqual(recovered.etag, tag)
        XCTAssertEqual(recovered.feeds, working.feeds)
    }

    func testPartiallyInvalidLocalEpisodesAreFilteredBeforeRevalidation() async throws {
        let loaded = try await Catalog.load(force: false, previous: CatalogIndex(), at: file, fetch: fresh)
        let show = try XCTUnwrap(loaded?.feeds.first)
        let invalid = Episode(id: "show/c", url: URL(fileURLWithPath: "/invalid.wav"),
                              title: "占位", artist: "", artwork: nil, duration: 0, published: 0, position: 0)
        let damaged = Feed(id: show.id, title: show.title, episodes: show.episodes + [invalid] + show.episodes, err: nil)
        struct Cache: Encodable {
            let server: URL
            let etag: String
            let feeds: [Feed]
        }
        let cache = Cache(server: Server.base, etag: tag, feeds: [damaged])
        try JSONEncoder().encode(cache).write(to: file)
        let recovered = await Catalog.cached(at: file)
        XCTAssertEqual(recovered.feeds, [show])
        XCTAssertNil(recovered.etag)
        _ = try await Catalog.load(force: false, previous: recovered, at: file, fetch: fresh)
    }

    func testNoStoreOnlyUpdatesInMemoryAndLeavesOfflineSnapshotAlone() async throws {
        let loaded = try await Catalog.load(force: false, previous: CatalogIndex(), at: file, fetch: fresh)
        let working = try XCTUnwrap(loaded)
        let old = try Data(contentsOf: file)
        let temporary = try await Catalog.load(force: true, previous: working, at: file) { request in
            let data = Data(#"{"feeds":[{"id":"new","episodes":[{"u":"new.mp3"}]}]}"#.utf8)
            return (data, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                          headerFields: ["Cache-Control": "private, No-Store", "ETag": "new"])!)
        }
        let inMemory = try XCTUnwrap(temporary)
        XCTAssertEqual(inMemory.feeds.first?.id, "new")
        XCTAssertNil(inMemory.etag)
        XCTAssertNil(inMemory.notice)
        XCTAssertEqual(try Data(contentsOf: file), old)
        let mixed = try await Catalog.load(force: false, previous: inMemory, at: file) { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            let data = Data(#"{"feeds":[{"id":"new","episodes":[]},{"id":"show","episodes":[]}]}"#.utf8)
            return (data, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                          headerFields: ["ETag": "fallback"])!)
        }
        XCTAssertNil(mixed?.etag)
        let saved = await Catalog.cached(at: file)
        XCTAssertTrue(saved.byFeed["new"]?.episodes.isEmpty == true)
        XCTAssertEqual(saved.byFeed["show"]?.episodes, working.byFeed["show"]?.episodes)
        let next = try await Catalog.load(force: false, previous: saved, at: file, fetch: fresh)
        XCTAssertEqual(next?.feeds, working.feeds)
    }

    func testInvalidURLsCannotHideAPlayableDuplicateOrKeepAValidator() async throws {
        let raw = Data("""
        {"feeds":[{"id":"show","episodes":[{"g":"a","u":"https:///bad.mp3"},
          {"g":"a","u":"HTTPS://example.org/a.mp3"},{"g":"b","u":"https://example.org:65536/b.mp3"},
          {"g":"b","u":"good.mp3"}]}]}
        """.utf8)
        let loaded = try await Catalog.load(force: false, previous: CatalogIndex(), at: file) { request in
            (raw, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                   headerFields: ["ETag": "damaged"])!)
        }
        let index = try XCTUnwrap(loaded)
        XCTAssertEqual(index.byID["show/a"]?.url.host, "example.org")
        XCTAssertEqual(index.byID["show/b"]?.url.lastPathComponent, "good.mp3")
        XCTAssertNil(index.etag)
        let restored = await Catalog.cached(at: file)
        XCTAssertEqual(restored.byID, index.byID)
        XCTAssertNil(restored.etag)
    }

    func testWriteFailureKeepsNewFeedsAndRetriesSaving() async throws {
        // 普通文件无法充当父目录。不依赖沙盒的读写权限或真实磁盘容量。
        try Data().write(to: file)
        let blocked = file.appendingPathComponent("cache")
        let loaded = try await Catalog.load(force: false, previous: CatalogIndex(), at: blocked, fetch: fresh)
        let memory = try XCTUnwrap(loaded)
        XCTAssertNotNil(memory.notice)
        XCTAssertEqual(memory.feeds.first?.title, "散步")
        let saved = try await Catalog.load(force: false, previous: memory, at: file, fetch: fresh)
        XCTAssertNil(saved?.notice)
        let recovered = await Catalog.cached(at: file)
        XCTAssertEqual(recovered.feeds, memory.feeds)
        XCTAssertEqual(recovered.etag, tag)
    }
}
