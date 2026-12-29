import XCTest
@testable import Podcast

final class ArticleSearchTests: XCTestCase {
    private func article(_ id: String, title: String = "", text: String = "") -> ReaderArticle {
        ReaderArticle(feedURL: URL(string: "https://example.org/rss")!, guid: id,
                      title: title, text: text, link: nil, date: nil)
    }

    func testTitleAndBodyMatchesRespectSourceOrder() async throws {
        let articles = [article("b", text: "这是一篇关于 RSS 的文章"),
                        article("a", title: "与主题无关"),
                        article("c", title: "FreshRSS", text: "rss")]
        let result = try await ArticleSearch(text: "rss", revision: 1).offsets(in: articles)
        XCTAssertEqual(result, [0, 2])
    }

    @MainActor
    func testSearchIsCancelledBeforeScanningOutdatedText() async {
        let task = Task { @MainActor in
            try await ArticleSearch(text: "旧查询", revision: 1)
                .offsets(in: [article("1", text: "旧查询")])
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("已取消的查询不能返回旧结果")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRefreshingOrChangingSourceInvalidatesTheQuery() {
        let first = ArticleSearch(text: "测试", revision: 1)
        XCTAssertNotEqual(first, ArticleSearch(text: first.text, revision: 2))
        XCTAssertNotEqual(first, ArticleSearch(text: first.text, revision: 1, feedURL: URL(string: "https://example.org")))
        XCTAssertNotEqual(first, ArticleSearch(text: first.text, revision: 1, author: "另一位作者"))
    }
}

final class EpisodeSearchTests: XCTestCase {
    private func episode(_ id: String, _ title: String) -> Episode {
        Episode(id: id, url: URL(string: "https://example.org/audio")!, title: title, artist: "作者",
                artwork: nil, duration: 100, published: 0, position: 0)
    }

    func testGlobalSearchUsesTitleAndPreservesPinnedOrder() async throws {
        let items = [episode("pin", "Book Review"), episode("show", "无关内容"),
                     episode("last", "好书分享 BOOK")]
        let search = EpisodeSearch(text: "book", revision: 5)
        let result = try await search.matches(in: items)
        XCTAssertEqual(result.map(\.id), ["pin", "last"])
        let author = try await EpisodeSearch(text: "作者", revision: 5).matches(in: items)
        XCTAssertTrue(author.isEmpty)
        XCTAssertNotEqual(search, EpisodeSearch(text: "书", revision: 5))
        XCTAssertNotEqual(search, EpisodeSearch(text: "book", revision: 6))
    }

    @MainActor
    func testCancelledEpisodeSearchStopsBeforeReturningOldResults() async {
        let task = Task { @MainActor in
            try await EpisodeSearch(text: "旧", revision: 1).matches(in: [episode("one", "旧标题")])
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后不应显示旧的单集标题")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
