import XCTest
@testable import Podcast

final class SMBTests: XCTestCase {
    private func file(_ name: String, size: Int64 = 8) -> SMBEntry {
        SMBEntry(name: name, path: "/" + name, directory: false, size: size)
    }

    private func temporaryURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testCachedFileKindsRespectCaseAndDoNotClassifyDirectoriesAsPhotos() {
        for name in ["image.JPG", "photo.jpg", "image.avif", "image.WeBp"] {
            XCTAssertTrue(file(name).photo)
        }
        XCTAssertTrue(file("clip.MKV").movie)
        XCTAssertTrue(file("sound.mp3").sound)
        XCTAssertTrue(file("book.PDF").visibleByDefault)
        XCTAssertFalse(file("readme").visibleByDefault)
        let directory = SMBEntry(name: "album.jpg", path: "/album.jpg", directory: true)
        XCTAssertFalse(directory.photo)
        XCTAssertFalse(directory.sound)
        XCTAssertEqual(directory.symbol, "folder.fill")
    }

    func testPrefetchFollowsColumnAndReusesThumbnails() async throws {
        let login = SMBLogin(host: "offline.invalid", share: "fixture", user: "", password: "", guest: true)
        let folder = try login.connect(cache: false)
        let items = [file("0.jpg"), file("1.jpg"), file("2.jpg"), file("3.txt"), file("4.jpg"),
                     file("5.pdf"), file("6.jpg"), file("7.mov"), file("8.jpg"), file("9.jpg")]
        let cache = SMBThumbnails { _, _, key, _ in SMBThumbnail(key, nil) }
        await cache.prefetch(folder, in: items, after: 1, columns: 2, rows: 3)
        let keys = items.map { folder.thumbnailKey($0) }
        XCTAssertEqual(keys.indices.filter { folder.thumbnails.get(keys[$0]) != nil }, [5, 7])
        let hit = try XCTUnwrap(folder.thumbnails.get(keys[5]))
        let visible = await cache.image(folder, items[5], key: keys[5])
        XCTAssertTrue(visible === hit)

        await cache.prefetch(folder, in: items, after: 7, columns: 1, rows: 10)
        XCTAssertEqual(keys.indices.filter { folder.thumbnails.get(keys[$0]) != nil }, [5, 7, 8, 9])
    }

    func testPrefetchLeavesRoomForVisibleThumbnails() async throws {
        let login = SMBLogin(host: "offline.invalid", share: "fixture", user: "", password: "", guest: true)
        let folder = try login.connect(cache: false)
        let items = (0...4).map { file("\($0).jpg") }
        let started = expectation(description: "Two prefetches running")
        started.expectedFulfillmentCount = 2
        let visible = expectation(description: "Visible image loads before blocked prefetches finish")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let cache = SMBThumbnails { _, item, key, _ in
            if item.id == items[4].id {
                visible.fulfill()
            } else {
                if item.id != items[3].id { started.fulfill() }
                for await _ in gate { break }
            }
            return SMBThumbnail(key, nil)
        }
        let tasks = (0...1).map { index in
            Task { await cache.prefetch(folder, in: items, after: index, columns: 1, rows: 1) }
        }
        await fulfillment(of: [started], timeout: 3)
        let queued = Task { await cache.prefetch(folder, in: items, after: 2, columns: 1, rows: 1) }
        let display = Task { await cache.image(folder, items[4], key: folder.thumbnailKey(items[4])) }
        await fulfillment(of: [visible], timeout: 3)
        release.finish()
        for task in tasks { await task.value }
        await queued.value
        _ = await display.value
    }

    func testRefreshingFolderRejectsInFlightCover() async throws {
        // connect 只创建未连接的句柄。注入生成器以便精确控制返回时间，全程不发起网络请求。
        let login = SMBLogin(host: "offline.invalid", share: "fixture", user: "", password: "", guest: true)
        let folder = try login.connect(cache: false)
        let item = SMBEntry(name: "album", path: "/album", directory: true)
        let key = folder.thumbnailKey(item)
        let started = expectation(description: "Started generating cover")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let cache = SMBThumbnails { _, _, key, _ in
            started.fulfill()
            for await _ in gate { break }
            return SMBThumbnail(key, nil)
        }
        let task = Task { await cache.image(folder, item, key: key) }
        await fulfillment(of: [started], timeout: 3)
        await cache.refreshCovers(folder, [item])
        release.finish()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertNil(folder.thumbnails.get(key))
    }

    func testPlaceholderAndOversizedFilesDoNotCrowdOutValidFolderCovers() {
        let huge = SMBPreviewTransfer.maxPhotoSize + 1
        let entries = [file("empty.jpg", size: 0), file("big.png", size: huge),
                       file("movie.mov"), file("book.pdf")]
        XCTAssertEqual(SMBThumbnails.coverCandidates(entries).map(\.name), ["movie.mov"])
        let withJPEG = entries + [file("big.jpeg", size: huge)]
        XCTAssertEqual(SMBThumbnails.coverCandidates(withJPEG).map(\.name), ["big.jpeg"])
        let photos = [4, 2, 5, 1, 3].map { file("photo-\($0).png") }
        XCTAssertEqual(SMBThumbnails.coverCandidates(entries + photos).map(\.name),
                       ["photo-1.png", "photo-2.png", "photo-3.png", "photo-4.png"])
    }

    func testPlayerResumesWithinRequestedWindow() throws {
        let movie = file("clip.mov", size: 1_000)
        XCTAssertEqual(try movie.streamRange(requested: 100, current: 150, length: 300, toEnd: false), 150..<400)
        XCTAssertEqual(try movie.streamRange(requested: 100, current: 0, length: 10, toEnd: true), 100..<1_000)
        XCTAssertTrue(try movie.streamRange(requested: 500, current: 600, length: 30, toEnd: false).isEmpty)
        XCTAssertTrue(try movie.streamRange(requested: 1_200, current: 0, length: 30, toEnd: false).isEmpty)
    }

    func testPlayerClipsLargeLengthsBeforeAddingOffsets() throws {
        let movie = file("huge.mov", size: Int64.max)
        let start = Int64.max - 10
        XCTAssertEqual(try movie.streamRange(requested: start, current: 0, length: Int.max, toEnd: false),
                       start..<Int64.max)
        XCTAssertThrowsError(try movie.streamRange(requested: -1, current: 0, length: 3, toEnd: false))
        XCTAssertThrowsError(try movie.streamRange(requested: 0, current: 0, length: -1, toEnd: false))
    }

    func testPhotoCombinesExistingHeaderAndOrderedChunks() throws {
        let reader = try SMBPreviewTransfer(photoSize: 6, prefix: Data([1, 2]))
        XCTAssertEqual(reader.offset, 2)
        XCTAssertTrue(reader.append(Data([3, 4]), at: 2, total: 6))
        XCTAssertFalse(reader.append(Data([5, 6]), at: 4, total: 6))
        XCTAssertEqual(try reader.finish(), Data([1, 2, 3, 4, 5, 6]))
    }

    func testIncompleteOrChangedPhotoDoesNotReachDecoder() throws {
        let short = try SMBPreviewTransfer(photoSize: 6, prefix: Data([1, 2]))
        XCTAssertTrue(short.append(Data([3]), at: 2, total: 6))
        XCTAssertThrowsError(try short.finish())
        for (offset, total, bytes) in [(1, 6, 2), (3, 6, 3), (2, 5, 3), (2, 7, 4), (2, 6, 5), (2, 6, 0)] {
            let reader = try SMBPreviewTransfer(photoSize: 6, prefix: Data([1, 2]))
            XCTAssertFalse(reader.append(Data(repeating: 3, count: bytes), at: Int64(offset), total: Int64(total)))
            XCTAssertThrowsError(try reader.finish())
        }
    }

    func testLimitsApplyBeforeCreatingOutputAndWhenSizeIsInitiallyUnknown() throws {
        let url = temporaryURL()
        XCTAssertThrowsError(try SMBPreviewTransfer(photoSize: 64 * 1024 * 1024 + 1, prefix: Data()))
        XCTAssertThrowsError(try SMBPreviewTransfer(photoSize: 0, prefix: Data()))
        XCTAssertThrowsError(try SMBPreviewTransfer(photoSize: 1, prefix: Data([1, 2])))
        XCTAssertThrowsError(try SMBPreviewTransfer(documentSize: 128 * 1024 * 1024, to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let writer = try SMBPreviewTransfer(documentSize: 0, to: url)
        XCTAssertFalse(writer.append(Data([1]), at: 0, total: 128 * 1024 * 1024))
        XCTAssertThrowsError(try writer.finish())
        XCTAssertTrue(try Data(contentsOf: url).isEmpty)
    }

    func testPickedDocumentStreamsMultipleChunksToDisk() throws {
        let source = temporaryURL(), target = temporaryURL()
        let contents = Data(repeating: 4, count: 1_048_576) + Data([1, 2, 3])
        try contents.write(to: source)
        let writer = try SMBPreviewTransfer(documentSize: 0, to: target)
        try writer.copy(from: source, progress: Progress(totalUnitCount: 1))
        XCTAssertTrue(try writer.finish().isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), contents)
    }

    func testPickedFileWithStaleDirectorySizeIsRejectedBeforeCopying() throws {
        let source = temporaryURL(), target = temporaryURL()
        try Data([1, 2, 3, 4]).write(to: source)
        let writer = try SMBPreviewTransfer(documentSize: 3, to: target)
        XCTAssertThrowsError(try writer.copy(from: source, progress: Progress(totalUnitCount: 1)))
        XCTAssertEqual(writer.offset, 0)
        XCTAssertTrue(try Data(contentsOf: target).isEmpty)
    }

    func testCancelledPickedFileStopsBeforeConsumingNextChunk() throws {
        let source = temporaryURL()
        try Data([1, 2, 3, 4]).write(to: source)
        let reader = try SMBPreviewTransfer(photoSize: 4, prefix: Data([1]))
        let progress = Progress(totalUnitCount: 1)
        progress.cancel()
        XCTAssertThrowsError(try reader.copy(from: source, progress: progress)) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(reader.offset, 1)
    }

    func testDocumentLivesUntilLastPreviewReferenceIsReleased() async throws {
        var opened: SMBPreviewDocument? = try await SMBPreviewDocument(file("文档.txt")) { url in
            try Data("内容".utf8).write(to: url)
        }
        let url = try XCTUnwrap(opened?.url)
        XCTAssertEqual(try Data(contentsOf: url), Data("内容".utf8))
        opened = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    func testInterruptedDocumentRemovesTemporaryDirectory() async throws {
        var directory: URL?
        do {
            _ = try await SMBPreviewDocument(file("partial.pdf")) { url in
                directory = url.deletingLastPathComponent()
                try Data([1]).write(to: url)
                throw CancellationError()
            }
            XCTFail("Cancelled document was published")
        } catch is CancellationError {}
        let url = try XCTUnwrap(directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testInvalidDocumentNameCannotLeavePreviewDirectory() async throws {
        for name in ["", ".", "..", "../file.txt", "a/b", "a\0b"] {
            do {
                _ = try await SMBPreviewDocument(file(name)) { _ in XCTFail("Unexpected download") }
                XCTFail("Invalid name was accepted")
            } catch SMBError.unreadable {}
        }
    }
}
