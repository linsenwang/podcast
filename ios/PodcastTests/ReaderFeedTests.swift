import XCTest
@testable import Podcast

final class ReaderFeedTests: XCTestCase {
    private let source = URL(string: "https://example.org/feed")!
    private let page = URL(string: "https://example.org/topic/index.html")!

    private func parse(_ content: String, base: URL? = nil) async throws -> ReaderFeed {
        try await ReaderSource.fetch(source, discover: false) { _ in (Data(content.utf8), base ?? self.source) }
    }

    func testSubscriptionAddressPreservesQueryAndRejectsNonWebURLs() throws {
        XCTAssertEqual(try ReaderSource.address("  Example.Org/feed?site=https://abc.example/a#top\n").absoluteString,
                       "https://example.org/feed?site=https://abc.example/a")
        XCTAssertEqual(try ReaderSource.address("//EXAMPLE.ORG/feed"), source)
        XCTAssertEqual(try ReaderSource.address("feed://example.org/feed"), source)
        XCTAssertEqual(try ReaderSource.address("feed:https://example.org/feed"), source)
        XCTAssertEqual(try ReaderSource.address("feed:8080/rss").absoluteString, "https://feed:8080/rss")
        XCTAssertEqual(try ReaderSource.address("localhost:8080/a%2Fb?token=a%2B1").absoluteString,
                       "https://localhost:8080/a%2Fb?token=a%2B1")
        for invalid in ["", "file:///tmp/test.xml", "ftp://example.org", "https://user:pass@example.org/",
                        "https://example.org:70000/", "https://example.org:0/"] {
            XCTAssertThrowsError(try ReaderSource.address(invalid), invalid)
        }
        XCTAssertNil(ReaderSource.webURL("file:///tmp/file", relativeTo: page))
        XCTAssertNil(ReaderSource.webURL("javascript:alert(1)", relativeTo: page))
    }

    func testDiscoveryPrefersSyndicationOverGenericJSONAndIgnoresSelfLinks() async throws {
        let html = """
            <!DOCTYPE html><html><head><title>海岸日报</title>
            <link rel="alternate" type="application/json" href="/api">
            <link rel="alternate" type="application/rss+xml" href="#same-page">
            <link rel="alternate" type="application/rss+xml" href="https://user:pass@example.org/private">
            <link rel="home  ALTERNATE" type=" Application/Atom+XML ; charset=utf-8" href="news.atom?x=1&amp;y=2#top">
            </head><body><feed-list></feed-list></body></html>
            """
        let expected = URL(string: "https://example.org/topic/news.atom?x=1&y=2")!
        var requested = [URL]()
        let result = try await ReaderSource.fetch(source, discover: true) { url in
            requested.append(url)
            if url == self.source { return (Data(html.utf8), self.page) }
            return (Data("<rss><channel><title>海岸日报</title></channel></rss>".utf8), url)
        }
        XCTAssertEqual(requested, [source, expected])
        XCTAssertEqual(result.url, expected)
        XCTAssertEqual(result.title, "海岸日报")
    }

    func testDiscoveryRespectsHTMLBaseAndUTF8WithoutCharset() async throws {
        let html = """
            <html><head><base href="/博客/"><link rel="alternate" type="application/feed+json" href="文章.json"></head></html>
            """
        for prefix in ["", "\u{FEFF}"] {
            let result = try await ReaderSource.fetch(page, discover: true) { url in
                if url == self.page { return (Data((prefix + html).utf8), url) }
                let body = #"{"version":"https://jsonfeed.org/version/1.1","title":"博客","items":[]}"#
                return (Data(body.utf8), url)
            }
            XCTAssertEqual(result.url.path, "/博客/文章.json")
        }
    }

    func testDiscoveryStopsAfterOneHopAndIsDisabledOnRefresh() async {
        for discover in [true, false] {
            var requested = [URL]()
            do {
                _ = try await ReaderSource.fetch(page, discover: discover) { url in
                    requested.append(url)
                    let next = url == self.page ? "/feed" : "/nested"
                    let html = """
                        <html><head><title>网页</title><link rel="alternate" type="application/json" href="\(next)">
                        </head><body><feed-list></feed-list></body></html>
                        """
                    return (Data(html.utf8), url)
                }
                XCTFail("网页不能保存成空订阅")
            } catch {
                XCTAssertEqual(requested, discover ? [page, source] : [page])
            }
        }
    }

    func testRSSUsesDeclaredHomepageForLinksAndArticleForMedia() async throws {
        let feed = try await parse("""
            <rss version="2.0"><channel><title>海岸周刊</title><link>https://coast.example.org/?ref=1</link>
            <item><guid isPermaLink="false">story</guid><title>灯塔</title><link>stories/entry</link>
            <description><![CDATA[<p>晨光</p><p>潮汐</p><img data-src="picture.jpg">]]></description>
            </item></channel></rss>
            """, base: page)
        let article = try XCTUnwrap(feed.articles.first)
        XCTAssertEqual(feed.url, source)
        XCTAssertEqual(feed.iconURL?.absoluteString, "https://coast.example.org/favicon.ico")
        XCTAssertEqual(article.feedURL, source)
        XCTAssertEqual(article.link?.absoluteString, "https://coast.example.org/stories/entry")
        XCTAssertEqual(article.thumbnail?.absoluteString, "https://coast.example.org/stories/picture.jpg")
        XCTAssertEqual(article.text, "晨光\n\n潮汐")
    }

    func testRedirectKeepsOriginalSubscriptionURLAndUsesFinalURLForRelativeLinks() async throws {
        let feed = try await parse("""
            {"version":"https://jsonfeed.org/version/1.1","title":"每日阅读","items":[
              {"id":"a","url":"stories/entry","content_html":"<img src='photo.jpg'>"}
            ]}
            """, base: page)
        let article = try XCTUnwrap(feed.articles.first)
        XCTAssertEqual(feed.url, source)
        XCTAssertEqual(article.feedURL, source)
        XCTAssertEqual(article.link?.absoluteString, "https://example.org/topic/stories/entry")
        XCTAssertEqual(article.thumbnail?.absoluteString, "https://example.org/topic/stories/photo.jpg")
        XCTAssertNil(article.contentBase)
    }

    func testArticleWithoutLinkKeepsOnlyRedirectPath() async throws {
        let location = URL(string: "https://cdn.example.org/folder%2Fseries/view.xml?temporary=1#section")!
        let feed = try await parse("""
            {"version":"https://jsonfeed.org/version/1.1","title":"周刊","items":[
              {"id":"entry","content_html":"<a href='next'>下一篇</a><img src='photo.jpg'>"}
            ]}
            """, base: location)
        let article = try XCTUnwrap(feed.articles.first)
        XCTAssertNil(article.link)
        XCTAssertEqual(article.contentBase?.absoluteString, "https://cdn.example.org/folder%2Fseries/view.xml")
        XCTAssertEqual(article.thumbnail?.absoluteString, "https://cdn.example.org/folder%2Fseries/photo.jpg")
        XCTAssertNil(ReaderSource.contentBase(URL(string: "https://user:pass@example.org/")))
        XCTAssertNil(ReaderSource.contentBase(URL(string: "freshrss://account/feed/1")))
    }

    func testIconUsesDeclaredHomepageWithoutCarryingItsQuery() {
        let home = "https://news.example.org/site/index.html?ref=weekly#recent"
        XCTAssertEqual(ReaderSource.siteIcon(nil, homepage: home)?.absoluteString,
                       "https://news.example.org/favicon.ico")
        XCTAssertEqual(ReaderSource.siteIcon("icons/site.png", homepage: home)?.absoluteString,
                       "https://news.example.org/site/icons/site.png")
        XCTAssertNil(ReaderSource.siteIcon("/icon.png", homepage: nil))
    }

    func testAtomKeepsMostRecentlyUpdatedCopyOfSameID() async throws {
        let feed = try await parse("""
            <feed xmlns="http://www.w3.org/2005/Atom"><title>潮汐</title>
              <entry><id>same</id><title>初稿</title><updated>2026-02-01T11:00:00Z</updated></entry>
              <entry><id>same</id><title>修订稿</title><updated>2026-02-01T12:00:00Z</updated>
                <content type="html">&lt;p&gt;更正时间&lt;/p&gt;</content>
              </entry>
            </feed>
            """)
        XCTAssertEqual(feed.articles.map(\.title), ["修订稿"])
        XCTAssertEqual(feed.articles.first?.text, "更正时间")
    }

    func testJSONFeedWithoutDatesHasStableOrderAndPlainText() async throws {
        let update = try await parse("""
            {"version":"https://jsonfeed.org/version/1.1","title":"每日阅读","authors":[{"name":"读者"}],"items":[
              {"id":"b","content_text":"A < B & C","external_url":"/original"},
              {"id":"a","content_text":"短"},
              {"id":"a","content_text":"较完整的文章"}
            ]}
            """)
        var feed = ReaderFeed(url: source, title: "", articles: [])
        feed.merge(update)
        XCTAssertEqual(feed.articles.map(\.guid), ["a", "b"])
        XCTAssertEqual(Set(feed.articles.map(\.received)).count, 1)
        XCTAssertEqual(feed.articles.first?.title, "较完整的文章")
        XCTAssertEqual(feed.articles.last?.text, "A < B & C")
        XCTAssertEqual(feed.articles.last?.link?.path, "/original")
        XCTAssertEqual(feed.articles.last?.authors, ["读者"])
    }

    func testInvalidOrOversizedDocumentsAreRejectedBeforeParsing() async {
        for (data, failure) in [(Data(), "没有可读取的内容。"), (Data("abc\0".utf8), "不支持这种文件格式或编码。"),
                                (Data("<!ENTITY test 'value'>".utf8), "不支持这种文件格式或编码。"),
                                (Data(repeating: 32, count: 8 * 1024 * 1024 + 1), "文件超过 8 MB。")] {
            do {
                _ = try await ReaderSource.fetch(source, discover: false) { url in (data, url) }
                XCTFail("不应接受无效或过大的文件")
            } catch {
                XCTAssertEqual(error.localizedDescription, failure)
            }
        }
    }

    func testCancellationAfterLoadingStopsParsing() async {
        let request = Task {
            try await ReaderSource.fetch(page, discover: true) { url in
                withUnsafeCurrentTask { $0?.cancel() }
                return (Data("<rss><channel><title>测试</title></channel></rss>".utf8), url)
            }
        }
        do {
            _ = try await request.value
            XCTFail("取消后不应交付新的订阅快照")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testHTTPRejectsPartialAndOversizedResponsesWithoutRelyingOnContentLength() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeedFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await ReaderSource.download(source.appendingPathComponent("complete"), using: session)
        XCTAssertEqual(data.count, 8 * 1024 * 1024)
        XCTAssertEqual(data.first, 0)
        XCTAssertEqual(data.last, 127)
        for (mode, reason) in [("partial", "HTTP 206"), ("range", "不完整"), ("error", "HTTP 429"),
                               ("over", "超过 8 MB"), ("declaredOver", "超过 8 MB")] {
            do {
                _ = try await ReaderSource.download(source.appendingPathComponent(mode), using: session)
                XCTFail("不应接受不完整或超大的订阅响应")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
            }
        }
    }

    func testByteLimitCanBeSmallerThanOneBlockAndCancellationStopsReading() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeedFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let url = source.appendingPathComponent("small")
        let (exact, _) = try await session.bytes(from: url)
        let data = try await exact.read(upTo: 3)
        XCTAssertEqual(data, Data([1, 2, 3]))
        let (over, _) = try await session.bytes(from: url)
        do {
            _ = try await over.read(upTo: 2)
            XCTFail("未知长度的响应仍应受实际字节上限约束")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        }
        let cancelled = Task {
            let (bytes, _) = try await session.bytes(from: url)
            withUnsafeCurrentTask { $0?.cancel() }
            return try await bytes.read(upTo: 3)
        }
        do {
            _ = try await cancelled.value
            XCTFail("已取消的读取不应返回内容")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testNestedOPMLSkipsDuplicatesAndInvalidSubscriptions() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".opml")
        defer { try? FileManager.default.removeItem(at: file) }
        let data = """
            <opml version="2.0"><body><outline text="分组">
              <outline xmlUrl="https://EXAMPLE.org/feed#top"/>
              <outline xmlUrl="https://example.org/feed"/>
              <outline xmlUrl="file:///tmp/not-a-feed"/>
              <outline xmlUrl="example.org/other?x=1&amp;y=2"/>
            </outline></body></opml>
            """
        try Data(data.utf8).write(to: file)
        let urls = try await ReaderSource.importOPML(file)
        XCTAssertEqual(urls.map(\.absoluteString), [source.absoluteString, "https://example.org/other?x=1&y=2"])
    }

    func testMediaResolvesAudioSourcesAndAvoidsDuplicateEnclosures() {
        let body = ReaderBody(html: #"<audio src="voice.mp3"></audio><audio><source src="../song.m4a"></audio>"#,
                              base: page, image: "cover.jpg", enclosures: [("voice.mp3", "audio/mpeg"), ("/song.m4a", "audio/mp4"),
                                                       ("extra.ogg", nil)])
        XCTAssertFalse(body.hasVideo)
        XCTAssertEqual(body.thumbnail?.lastPathComponent, "cover.jpg")
        XCTAssertTrue(body.html.contains(#"<img src="https://example.org/topic/cover.jpg">"#))
        XCTAssertEqual(body.html.components(separatedBy: "https://example.org/topic/voice.mp3").count, 2)
        XCTAssertEqual(body.html.components(separatedBy: "https://example.org/song.m4a").count, 2)
        XCTAssertTrue(body.html.contains(#"<audio controls preload="metadata" src="https://example.org/topic/extra.ogg">"#))
    }

    func testEnclosuresUseDeclaredMediaTypeBeforeFileExtension() {
        let audio = ReaderBody(html: nil, plain: "访谈", base: page, enclosures: [("talk.mp4", "audio/mp4")])
        XCTAssertFalse(audio.hasVideo)
        XCTAssertTrue(audio.html.hasPrefix("<p>访谈</p><audio "))
        let video = ReaderBody(html: nil, base: page, enclosures: [("movie.ogg", "video/ogg")])
        XCTAssertTrue(video.hasVideo)
        XCTAssertTrue(video.html.hasPrefix("<video "))
    }

    func testResponsiveImagesPreserveCommasInURLsAndSkipDataPlaceholders() throws {
        let body = ReaderBody(html: """
            <img class="author-avatar" src="/avatar.png">
            <img data-srcset="data:image/gif;base64,AAAA 1x, https://cdn.example.org/w_640,q_80.jpg 2x, /hero.jpg 3x">
            """, base: page)
        let thumbnail = try XCTUnwrap(body.thumbnail)
        XCTAssertEqual(ReaderBody.coverCandidates(preferred: thumbnail, html: body.html).first?.absoluteString,
                       "https://cdn.example.org/w_640,q_80.jpg")
        XCTAssertTrue(body.html.contains(#"srcset="https://cdn.example.org/w_640,q_80.jpg 2x, https://example.org/hero.jpg 3x""#))
        XCTAssertTrue(body.html.contains(#"<img src="https://cdn.example.org/w_640,q_80.jpg" srcset="#))
        XCTAssertFalse(body.html.contains("/topic/q_80.jpg"))
    }

    func testHiddenMarkupDoesNotBecomeThumbnailOrVideo() throws {
        let body = ReaderBody(html: """
            <noscript><img src="/fallback.jpg"></noscript>
            <template><video src="/hidden.mp4"></video></template>
            <script>var tag = '<img src="script.jpg">'</script>
            <p>潮汐 &amp; 风</p><img data-original="pic.jpg?a=1&amp;b=2">
            """, base: page)
        XCTAssertEqual(body.text, "潮汐 & 风")
        XCTAssertFalse(body.hasVideo)
        let url = try XCTUnwrap(body.thumbnail)
        XCTAssertEqual(url.absoluteString, "https://example.org/topic/pic.jpg?a=1&b=2")
        XCTAssertEqual(ReaderBody.coverCandidates(preferred: url, html: body.html), [url])
        XCTAssertTrue(body.html.contains(#"src="https://example.org/topic/pic.jpg?a=1&amp;b=2""#))
    }

    func testHiddenOnlyMarkupDoesNotSuppressPlainFallback() {
        for markup in ["<!--more-->", "<p>  </p>", "<script>hidden()</script>", "<template><img src='a.jpg'></template>",
                       "<form>订阅<img src='ad.jpg'></form>", "<object>备用内容</object>"] {
            let body = ReaderBody(html: markup, plain: "完整备用正文", base: page)
            XCTAssertEqual(body.text, "完整备用正文")
            XCTAssertTrue(body.html.isEmpty)
        }
        let photo = ReaderBody(html: "<img src='/full.jpg'>", plain: "图片说明", base: page)
        XCTAssertTrue(photo.html.contains("https://example.org/full.jpg"))
    }

    func testCoverSelectionHandlesOldCachedImagesAndRepeatedThumbnails() {
        let avatar = URL(string: "https://img.example.org/avatar.jpg")!
        let photo = URL(string: "https://img.example.org/photo.jpg")!
        let html = """
            <img src="\(avatar)" width=" 24px ">
            <img src="\(photo)" class="author-avatar">
            <img srcset="\(photo) 1x, https://img.example.org/photo-2x.jpg 2x">
            """
        XCTAssertEqual(ReaderBody.coverCandidates(preferred: avatar, html: html), [photo])
        let body = ReaderBody(html: html, base: page)
        XCTAssertEqual(body.thumbnail, photo)
    }

    func testCoverSkipsInlineHiddenImagesAndSizingPixels() {
        let body = ReaderBody(html: """
            <svg/><img src="/tracker.gif" style="height: 1px !important; width: 1px">
            <img src="/placeholder.jpg" style="display: none">
            <img src="/hero.jpg" style="width: 100%">
            """, base: page)
        XCTAssertEqual(body.thumbnail?.lastPathComponent, "hero.jpg")
        let previous = URL(string: "https://example.org/tracker.gif")!
        let covers = ReaderBody.coverCandidates(preferred: previous, html: body.html)
        XCTAssertEqual(covers.map(\.lastPathComponent), ["hero.jpg"])
    }

    func testCoverSelectionPrioritizesVideoPosterThenStaticPhotos() throws {
        let body = ReaderBody(html: """
            <img src="banner.gif"><img src="photo.jpg"><video poster="poster.jpg" src="movie.mp4"></video>
            """, base: page)
        let preferred = try XCTUnwrap(body.thumbnail)
        let covers = ReaderBody.coverCandidates(preferred: preferred, html: body.html)
        XCTAssertEqual(covers.map(\.lastPathComponent), ["poster.jpg", "photo.jpg", "banner.gif"])
    }

    func testBodyKeepsPlainComparisonsAndEscapesLineBreaks() {
        let text = "比较 1 < 2 &amp; 3 > 2"
        XCTAssertEqual(ReaderText.plain(text), "比较 1 < 2 & 3 > 2")
        XCTAssertEqual(ReaderText.plain("<p>\(text)</p>"), "比较 1 < 2 & 3 > 2")
        XCTAssertEqual(ReaderText.plain("<https://example.org/>"), "<https://example.org/>")
        XCTAssertEqual(ReaderBody(html: text, base: page).text, "比较 1 < 2 & 3 > 2")
        XCTAssertEqual(ReaderBody.plainHTML("<例>\r\nA&B\r标题"), "<p>&lt;例&gt;<br>A&amp;B<br>标题</p>")
    }
}

// 所有请求都由该 URLProtocol 在进程内响应，不连接真实服务器。
private final class FeedFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let mode = url.lastPathComponent
        let status = mode == "partial" ? 206 : (mode == "error" ? 429 : 200)
        var headers = mode == "declaredOver" ? ["Content-Length": "8388609"] : [:]
        if mode == "range" { headers["Content-Range"] = "bytes 0-2/10" }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if mode == "small" {
            client?.urlProtocol(self, didLoad: Data([1, 2, 3]))
        } else if mode == "complete" || mode == "over" {
            for index in 0..<128 {
                client?.urlProtocol(self, didLoad: Data(repeating: UInt8(index), count: 64 * 1024))
            }
            if mode == "over" { client?.urlProtocol(self, didLoad: Data([1])) }
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
