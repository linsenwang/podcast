import XCTest
@testable import Podcast

@MainActor
final class CoverRequestsTests: XCTestCase {
    func testTwoRowsShareOneRequestEvenAfterTheFirstDisappears() async {
        let pool = CoverRequests<String, Int>()
        let started = expectation(description: "开始加载")
        let joined = expectation(description: "另一个可见行使用同一张图")
        let (stream, gate) = AsyncStream<Int>.makeStream()
        defer { gate.finish() }
        let first = Task {
            await pool.load("image") {
                started.fulfill()
                var iterator = stream.makeAsyncIterator()
                return await iterator.next()
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let second = Task {
            joined.fulfill()
            return await pool.load("image") {
                XCTFail("同图不应重复加载")
                return nil
            }
        }
        await fulfillment(of: [joined], timeout: 2)
        first.cancel()
        gate.yield(42)
        let secondResult = await second.value
        let firstResult = await first.value
        XCTAssertEqual(secondResult, 42)
        XCTAssertNil(firstResult)
    }

    func testLastSubscriberCancelsWorkerAndNewRowCanRetry() async {
        let pool = CoverRequests<String, Int>(graceMilliseconds: 10)
        let started = expectation(description: "工作已开始")
        let cancelled = expectation(description: "最后一个订阅者离开时停止读取")
        let (stream, gate) = AsyncStream<Int>.makeStream()
        let row = Task {
            await pool.load("image") {
                started.fulfill()
                var iterator = stream.makeAsyncIterator()
                let value = await iterator.next()
                if Task.isCancelled { cancelled.fulfill() }
                return value
            }
        }
        await fulfillment(of: [started], timeout: 2)
        row.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        gate.finish()
        _ = await row.value
        let retry = await pool.load("image") { 10 }
        XCTAssertEqual(retry, 10)
    }
}

final class CoverDiskCacheTests: XCTestCase {
    private var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func testExpiredAndEmptyImagesAreNotUsed() async throws {
        let folder = directory
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = CoverDiskCache(directory: folder, maxAge: 60)
        let data = Data([1, 2, 3])
        await cache.store(data, for: "cover")
        let hit = await cache.data(for: "cover")
        XCTAssertEqual(hit, data)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
        let expired = await cache.data(for: "cover")
        XCTAssertNil(expired)
        await cache.store(Data(), for: "empty")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testReaderAndPodcastShareOneBudgetAndEvictOldestFirst() async throws {
        let folder = directory
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = CoverDiskCache(directory: folder, capacity: 80)
        let data = Data(repeating: 42, count: 8)
        await cache.store(data, for: "podcast:old")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
        for i in 1...10 { await cache.store(data, for: "reader:\(i)") }
        let old = await cache.data(for: "podcast:old")
        let latest = await cache.data(for: "reader:10")
        XCTAssertNil(old)
        XCTAssertEqual(latest, data)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        let total = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        XCTAssertLessThanOrEqual(total, 80)
        XCTAssertGreaterThan(total, 0)
    }

    func testNoStoreMayDisplayButPartialAndOversizedResponsesAreRejected() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoverProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for path in ["ok", "private", "partial", "range", "large"] {
            let url = try XCTUnwrap(URL(string: "https://example.invalid/" + path))
            let result = await CoverResponse.fetch(URLRequest(url: url), session: session)
            if path == "ok" || path == "private" {
                XCTAssertEqual(result?.data, Data([1, 2, 3]))
                XCTAssertEqual(result?.cacheable, path == "ok")
            } else { XCTAssertNil(result, path) }
        }
    }
}

private final class CoverProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.lastPathComponent
        var headers: [String: String] = [:]
        if path == "private" { headers["Cache-Control"] = "private, NO-STORE" }
        if path == "large" { headers["Content-Length"] = "8388609" }
        if path == "range" { headers["Content-Range"] = "bytes 0-2/10" }
        let response = HTTPURLResponse(url: url, statusCode: path == "partial" ? 206 : 200,
                                       httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([1, 2, 3]))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
