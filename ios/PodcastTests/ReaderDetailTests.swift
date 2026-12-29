import XCTest
import WebKit
@testable import Podcast

final class ReaderDetailTests: XCTestCase {
    private let feed = URL(string: "https://news.example/feeds/main.xml")!
    private let remote = URL(string: "freshrss://account/feed/1")!

    private func article(feedURL: URL, link: URL? = nil, html: String? = nil) -> ReaderArticle {
        ReaderArticle(feedURL: feedURL, guid: "1", title: "今日新闻", text: "<首段>\n末段",
                      link: link, date: nil, html: html)
    }

    // 在空白页的隔离环境运行实际渲染脚本，无需加载任何网站。
    @MainActor
    private func render(_ article: ReaderArticle, source: URL? = nil, check: String) async throws -> [String] {
        let page = ReaderArticlePage(article: article, sourceURL: source)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 720), configuration: config)
        let result = try await view.callAsyncJavaScript("""
            document.body.innerHTML = '<h1></h1><time></time><article></article>';
            \(try page.script())
            \(check)
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        return try XCTUnwrap(result as? [String])
    }

    @MainActor
    func testRelativeLinksUseOriginalArticleOrSource() async throws {
        let html = #"<a href="item?x=1&amp;y=2">正文</a><a href="https://other.example/">其他</a>"#
        let check = "return Array.from(document.querySelectorAll('a'), a => a.href);"
        let local = try await render(article(feedURL: feed, html: html), check: check)
        XCTAssertEqual(local, ["https://news.example/feeds/item?x=1&y=2", "https://other.example/"])
        var story = article(feedURL: remote, html: html)
        let fresh = try await render(story, source: feed, check: check)
        XCTAssertEqual(fresh, local)
        let unresolved = try await render(story, check: check)
        XCTAssertEqual(unresolved, ["", "https://other.example/"])
        story.contentBase = URL(string: "https://origin.example/posts/main.xml?temporary=1")
        let redirected = try await render(story, source: feed, check: check)
        XCTAssertEqual(redirected, ["https://origin.example/posts/item?x=1&y=2", "https://other.example/"])
        let original = URL(string: "https://writer.example/articles/1")!
        let linked = try await render(article(feedURL: remote, link: original, html: html), source: feed, check: check)
        XCTAssertEqual(linked, [original.absoluteString, "https://writer.example/articles/item?x=1&y=2", "https://other.example/"])
    }

    @MainActor
    func testFootnotesStayInTheArticleAndDoNotExposeFeedParameters() async throws {
        let html = """
            <a id="back" href="#%E6%B3%A8">注释</a>
            <a name="注" href="#back">返回</a>
            <a href="#missing">失效脚注</a>
            <a href="https://user@news.example/">包含账号的链接</a>
            """
        let address = URL(string: "https://news.example/feed.xml?key=sample")!
        let result = try await render(article(feedURL: address, html: html), check: """
            const visits = [];
            const anchors = Array.from(document.querySelectorAll('article a'));
            for (const a of anchors) a.scrollIntoView = () => visits.push(a.textContent);
            anchors[0].click();
            anchors[1].click();
            return [...visits, ...anchors.map(a => a.getAttribute('href') || '')];
            """)
        XCTAssertEqual(result, ["返回", "注释", "#", "#", "", ""])
    }

    @MainActor
    func testPlainTextAndReadStateDoNotChangeThePage() async throws {
        var item = article(feedURL: feed)
        let page = ReaderArticlePage(article: item, sourceURL: nil)
        item.isRead = true
        item.isStarred = true
        XCTAssertEqual(ReaderArticlePage(article: item, sourceURL: nil), page)
        let result = try await render(item, check: "return [document.querySelector('article p').innerHTML];")
        XCTAssertEqual(result, ["&lt;首段&gt;<br>末段"])
    }

    @MainActor
    func testImageDimensionsReserveSpaceWithoutCopyingInlineStyles() async throws {
        let html = """
            <img width="800" height="400" style="position:fixed">
            <img width="100%" height="80">
            <img width="1" height="999999">
            """
        let result = try await render(article(feedURL: feed, html: html), check: """
            return Array.from(document.images, image =>
                ['width', 'height', 'style'].map(name => image.getAttribute(name)).join('/'));
            """)
        XCTAssertEqual(result, ["800/400/", "//", "//"])
    }

    @MainActor
    func testVideoGeometryCoalescesImageLoadsAndCancelsPendingFrame() async throws {
        let item = article(feedURL: feed, html: "<img><video></video>")
        let result = try await render(item, check: """
            const pendingFrames = new Set();
            const requestAnimationFrame = callback => { pendingFrames.add(callback); return callback; };
            const cancelAnimationFrame = callback => pendingFrames.delete(callback);
            window.watchReaderVideo(0, false, 'current');
            window.stopWatchingReaderVideo('previous');
            const load = () => document.querySelector('img').dispatchEvent(new Event('load'));
            for (let i = 0; i < 50; i++) load();
            const before = pendingFrames.size;
            window.stopWatchingReaderVideo('current');
            load();
            return [String(before), String(pendingFrames.size)];
            """)
        XCTAssertEqual(result, ["1", "0"])
    }
}
