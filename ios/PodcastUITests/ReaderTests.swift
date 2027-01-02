#if targetEnvironment(simulator)
import XCTest
import Network
import UIKit

final class ReaderTests: XCTestCase {
    private func server(feedTitle: String, media: (image: XCTestExpectation, frame: XCTestExpectation)? = nil,
                        extraHTML: String = "", video: Data? = nil, cover: XCTestExpectation? = nil,
                        repeatedCover: XCTestExpectation? = nil, articleBase: String = "https://example.org",
                        extraArticles: Int = 0, articleAge: TimeInterval = 0) throws -> NWListener {
        // 列表只取 src，正文使用 srcset，避免缩略图请求误报为网页中的图片。
        let markup = media == nil ? extraHTML : """
            <img src="/thumb.png" srcset="/coast.png 1x" alt="海边日出">
            <iframe src="/tides" title="潮汐预报"></iframe>
            """
        let image = UIGraphicsImageRenderer(size: CGSize(width: 360, height: 150)).pngData { context in
            UIColor(red: 1, green: 0.81, blue: 0.68, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 360, height: 150))
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 215, y: 48, width: 55, height: 55))
            UIColor(red: 0.16, green: 0.49, blue: 0.62, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 90, width: 360, height: 60))
        }
        let strip = UIGraphicsImageRenderer(size: CGSize(width: 1080, height: 100)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1080, height: 100))
        }
        let frame = Data("""
            <!doctype html><meta charset="utf-8">
            <body style="background:#113551;color:white;text-align:center;font:20px 'PingFang SC', sans-serif;padding:30px">
            <p>今日潮汐</p><p>06:24 满潮 ・ 12:41 低潮</p></body>
            """.utf8)
        let now = Date().addingTimeInterval(-articleAge)
        let dates = ISO8601DateFormatter()
        let articles = (0..<extraArticles).map { index in
            let date = dates.string(from: now.addingTimeInterval(Double(index - extraArticles) - 2))
            return """
                <item><guid isPermaLink="false">extra-\(index)</guid>
                  <title>沿岸记录第\(index)篇</title><pubDate>\(date)</pubDate>
                  <link>\(articleBase)/extra/\(index)</link><description>沿岸记录</description>
                </item>
                """
        }.joined()
        let feed = """
            <?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0"><channel>
              <title>\(feedTitle)</title><link>https://example.org/</link>
              <description>本地阅读测试</description>
              <item>
                <guid isPermaLink="false">story-1</guid>
                <title>海边的灯塔</title><author>岸边观察</author><link>\(articleBase)/story</link>
                <pubDate>\(dates.string(from: now))</pubDate>
                <description><![CDATA[<p>清晨，灯塔熄灭了。</p>\(markup)]]></description>
              </item>
              <item>
                <guid isPermaLink="false">story-2</guid>
                <title>潮汐表里的时间</title><author>海洋气象台</author><link>\(articleBase)/tides</link>
                <pubDate>\(dates.string(from: now.addingTimeInterval(-1)))</pubDate>
                <description>昨天的潮水比今天早到了五十分钟。</description>
              </item>
              <item>
                <guid isPermaLink="false">story-3</guid>
                <title>远航的渔船</title><author>岸边观察</author><link>\(articleBase)/boats</link>
                <pubDate>\(dates.string(from: now.addingTimeInterval(-25 * 3600)))</pubDate>
                <description><![CDATA[<p>夜里，渔船陆续离港。</p>]]></description>
              </item>
              \(articles)
            </channel></rss>
            """
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "本地订阅服务已启动")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        let queue = DispatchQueue(label: "PodcastUITests.Reader")
        // 所有连接的回调都在上面的串行队列运行。
        final class Requests { var servedCover = false }
        let requests = Requests()
        listener.newConnectionHandler = { [weak listener] connection in
            guard let port = listener?.port else { return }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                if let video, request.hasPrefix("GET /test.mp4 ") || request.hasPrefix("HEAD /test.mp4 ") {
                    let response = MediaFixture.response(video, type: "video/mp4", request: request)
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                let body: Data
                let mime: String
                let isCover = request.hasPrefix("GET /cover.png ") || request.hasPrefix("GET /cover.png?")
                if request.hasPrefix("GET /rss ") {
                    let xml = feed.replacingOccurrences(of: "https://example.org", with: "http://127.0.0.1:\(port)")
                    body = Data(xml.utf8)
                    mime = "application/rss+xml"
                } else if request.hasPrefix("GET /strip.png ") {
                    body = strip
                    mime = "image/png"
                } else if isCover {
                    (requests.servedCover ? repeatedCover : cover)?.fulfill()
                    requests.servedCover = true
                    body = image
                    mime = "image/png"
                } else if request.hasPrefix("GET /coast.png ") || request.hasPrefix("GET /thumb.png ") {
                    if request.hasPrefix("GET /coast.png ") { media?.image.fulfill() }
                    body = image
                    mime = "image/png"
                } else if request.hasPrefix("GET /tides ") {
                    media?.frame.fulfill()
                    body = frame
                    mime = "text/html; charset=utf-8"
                } else if video != nil, request.hasPrefix("GET /inline-player ") {
                    // 模拟自建播放器，故意不设置 playsinline。
                    body = Data("""
                        <!doctype html><meta charset="utf-8">
                        <style>html,body,video{margin:0;width:100%;height:100%;display:block;background:#111}</style>
                        <video controls preload="metadata" src="/test.mp4"></video>
                        """.utf8)
                    mime = "text/html; charset=utf-8"
                } else {
                    body = Data((request.hasPrefix("GET /api/") ? #"{"feeds":[]}"# : "[]").utf8)
                    mime = "application/json"
                }
                let cache = isCover ? "max-age=3600" : "no-store"
                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\nCache-Control: \(cache)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        return listener
    }

    @MainActor
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func launchReader(_ app: XCUIApplication) {
        app.launch()
        let tab = app.tabBars.buttons["阅读"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        XCTAssertTrue(tab.isSelected)
        XCTAssertTrue(app.navigationBars["阅读"].waitForExistence(timeout: 5))
        let markAll = app.navigationBars.buttons["reader.markAll"]
        XCTAssertTrue(markAll.waitForExistence(timeout: 4))
        XCTAssertLessThan(markAll.frame.midX, app.frame.width * 0.25)
        XCTAssertFalse(app.buttons["下一篇未读"].exists)
        let filter = app.navigationBars.buttons["reader.todayFilter"]
        XCTAssertTrue(filter.exists)
        XCTAssertGreaterThan(filter.frame.midX, app.frame.width * 0.75)
        XCTAssertFalse(app.buttons["reader.scope"].exists)
        XCTAssertFalse(app.buttons["reader.unread"].exists)
        XCTAssertFalse(app.buttons["待阅读"].exists)
        XCTAssertEqual(app.segmentedControls.count, 0)
        XCTAssertFalse(app.navigationBars.buttons["返回"].exists)
        XCTAssertFalse(app.navigationBars.buttons["阅读"].exists)
        XCTAssertFalse(app.buttons["reader.add"].exists)
    }

    @MainActor
    private func openReaderLibrary(_ app: XCUIApplication) {
        app.tabBars.buttons["资料库"].tap()
        XCTAssertTrue(app.buttons["reader.sources"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["library.reader"].exists)
        XCTAssertTrue(app.buttons["reader.add"].exists)
        XCTAssertTrue(app.buttons["reader.starred"].exists)
        XCTAssertTrue(app.buttons["reader.all"].exists)
        XCTAssertTrue(app.buttons["reader.settings"].exists)
        XCTAssertTrue(app.buttons["节目"].exists)
        XCTAssertTrue(app.buttons["播放列表"].exists)
        XCTAssertTrue(app.buttons["收藏"].exists)
        XCTAssertFalse(app.buttons["reader.today"].exists)
        XCTAssertFalse(app.buttons["reader.unread"].exists)
        XCTAssertFalse(app.buttons["待阅读"].exists)
    }

    @MainActor
    private func subscribe(_ listener: NWListener, title: String) throws -> (XCUIApplication, XCUIElement, XCUIElement) {
        let base = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = base
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
        let feed = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        let article = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "海边的灯塔")).firstMatch
        launchReader(app)
        openReaderLibrary(app)
        XCTAssertFalse(app.staticTexts["在我的 iPhone 上"].exists)
        app.buttons["reader.add"].tap()
        let field = app.textFields["reader.url"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(base + "rss")
        app.buttons["reader.subscribe"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 8))
        app.buttons["reader.sources"].tap()
        XCTAssertFalse(app.staticTexts["在我的 iPhone 上"].exists)
        XCTAssertTrue(feed.waitForExistence(timeout: 8))
        return (app, feed, article)
    }

    @MainActor
    func testReaderScrollIndicatorReachesOldestArticle() throws {
        continueAfterFailure = false
        let title = "沿岸周刊"
        let listener = try server(feedTitle: title, extraArticles: 158)
        defer { listener.cancel() }
        let (app, _, _) = try subscribe(listener, title: title)
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(app.navigationBars["阅读"].waitForExistence(timeout: 5))
        app.dragScrollIndicatorToBottom(title: "阅读")
        let last = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "沿岸记录第0篇")).firstMatch
        XCTAssertTrue(last.isHittable)
        let y = last.frame.minY
        last.swipeRow(right: false)
        let action = app.buttons["已读"]
        XCTAssertTrue(action.waitForExistence(timeout: 3))
        XCTAssertEqual(action.frame.maxX, app.frame.maxX, accuracy: 1)
        app.tabBars.buttons["播客"].tap()
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(action.waitForNonExistence(timeout: 3))
        XCTAssertEqual(last.frame.minY, y, accuracy: 2)
        last.tap()
        XCTAssertTrue(app.navigationBars.buttons["reader.read"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(last.waitForExistence(timeout: 5) && last.isHittable)
        XCTAssertEqual(last.value as? String, "已读")
        XCTAssertFalse(action.exists)
    }

    @MainActor
    func testReaderSwipeSettings() throws {
        continueAfterFailure = false
        let title = "阅读滑动测试"
        let listener = try server(feedTitle: title)
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons["资料库选项与设置"].tap()
        app.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 4))
        app.buttons["阅读滑动操作"].tap()
        app.buttons["swipe.left.1"].tap()
        app.buttons["已读"].tap()
        app.buttons["swipe.left.2"].tap()
        app.buttons["全部已读"].tap()
        app.buttons["swipe.right.1"].tap()
        app.buttons["星标"].tap()
        let color = app.buttons["swipe.left.0.color"]
        color.tap()
        capture("ReaderSwipeColors")
        app.buttons["薄荷绿"].tap()
        XCTAssertEqual(color.value as? String, "薄荷绿")
        capture("ReaderSwipeSettings")
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS '潮汐表里的时间'")).firstMatch
        let position = article.frame.minY
        article.swipeRow(right: true)
        XCTAssertTrue(app.buttons["已读"].exists)
        XCTAssertTrue(app.buttons["全部已读"].exists)
        capture("ReaderSwipeMarks")
        app.tabBars.buttons["播客"].tap()
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(app.buttons["全部已读"].waitForNonExistence(timeout: 3))
        article.swipeRow(right: true, full: true)
        XCTAssertEqual(article.value as? String, "未读，已加星标")
        article.swipeRow(right: false, full: true)
        XCTAssertEqual(article.value as? String, "已读，已加星标")
        XCTAssertEqual(article.frame.minY, position, accuracy: 1)
        XCTAssertEqual(second.value as? String, "未读")
        article.swipeRow(right: true)
        XCTAssertTrue(app.buttons["全部已读"].exists)
        capture("ReaderSwipeButtons")
        app.buttons["未读"].tap()
        XCTAssertEqual(article.value as? String, "未读，已加星标")
        article.press(forDuration: 0.8)
        app.buttons["标为已读"].firstMatch.tap()
        XCTAssertEqual(article.value as? String, "已读，已加星标")
        XCTAssertEqual(article.frame.minY, position, accuracy: 1)
        let start = article.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(article.waitForNonExistence(timeout: 5))
        XCTAssertEqual(second.value as? String, "未读")
        second.swipeRow(right: true)
        app.buttons["全部已读"].tap()
        app.buttons["全部标为已读"].firstMatch.tap()
        XCTAssertEqual(second.value as? String, "已读")
        app.tabBars.buttons["资料库"].tap()
        app.buttons["恢复默认"].tap()
        XCTAssertEqual(color.value as? String, "默认颜色")
        app.navigationBars["阅读滑动操作"].buttons.firstMatch.tap()
        app.navigationBars["设置"].buttons.firstMatch.tap()
        app.buttons["reader.sources"].tap()
        feed.press(forDuration: 0.8)
        app.buttons["取消订阅"].firstMatch.tap()
        app.alerts.buttons["取消订阅"].tap()
        XCTAssertTrue(feed.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testArticleBodySearchAndReadState() throws {
        continueAfterFailure = false
        let title = "海岸周刊"
        let listener = try server(feedTitle: title)
        defer { listener.cancel() }
        let (app, _, first) = try subscribe(listener, title: title)
        app.navigationBars.buttons.firstMatch.tap()
        let search = app.searchFields["搜索资料库"]
        if !search.isHittable { app.swipeDown() }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        // 只在第二篇的正文里命中。打开后仍在同一个结果列表展示最新状态。
        search.typeText("五十分钟\n")
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "潮汐表里的时间")).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertFalse(first.exists)
        XCTAssertEqual(second.value as? String, "未读")
        second.tap()
        XCTAssertTrue(app.webViews.staticTexts["昨天的潮水比今天早到了五十分钟。"].firstMatch.waitForExistence(timeout: 6))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertEqual(second.value as? String, "已读")
        XCTAssertFalse(first.exists)
    }

    @MainActor
    func testReaderCoverCache() throws {
        continueAfterFailure = false
        let first = expectation(description: "首次加载封面")
        let repeated = expectation(description: "切换标签或重启后重复请求封面")
        repeated.isInverted = true
        let title = "海岸周刊"
        let markup = #"<img src="/cover.png?id=\#(UUID().uuidString)">"#
        let listener = try server(feedTitle: title, extraHTML: markup, cover: first, repeatedCover: repeated)
        defer { listener.cancel() }
        let (app, _, article) = try subscribe(listener, title: title)
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        wait(for: [first], timeout: 6)
        app.tabBars.buttons["播客"].tap()
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        capture("ReaderCoverAfterTabSwitch")
        app.terminate()
        launchReader(app)
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS '潮汐表里的时间'")).firstMatch.exists)
        // 等重启后的列表加载完成才结束监听，避免漏掉异步发出的第二次请求。
        wait(for: [repeated], timeout: 2)
        capture("ReaderCoverCacheAndFallback")
    }

    @MainActor
    func testListCoverSkipsDecorations() throws {
        continueAfterFailure = false
        let lead = expectation(description: "跳过小图、装饰横条，加载正文配图")
        lead.assertForOverFulfill = false
        let markup = """
            <img src="/thumb.png" width="24" height="24">
            <img src="/strip.png">
            <img src="/thumb.png" class="author-avatar">
            <img src="/cover.png">
            """
        let listener = try server(feedTitle: "海岸周刊", extraHTML: markup, cover: lead)
        defer { listener.cancel() }
        let (app, _, article) = try subscribe(listener, title: "海岸周刊")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["reader.all"].waitForExistence(timeout: 5))
        capture("ReaderIntegratedLibrary")
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        wait(for: [lead], timeout: 6)
        capture("ReaderLeadCover")
        let markAll = app.navigationBars.buttons["reader.markAll"]
        XCTAssertTrue(markAll.isEnabled)
        markAll.tap()
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertFalse(markAll.isEnabled)
        XCTAssertEqual(article.value as? String, "已读")
        app.tabBars.buttons["资料库"].tap()
        app.buttons["reader.all"].tap()
        let older = app.buttons.matching(NSPredicate(format: "label CONTAINS '远航的渔船'")).firstMatch
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        XCTAssertEqual(older.value as? String, "未读")
        XCTAssertTrue(markAll.isEnabled)
        app.tabBars.buttons["阅读"].tap()
        XCTAssertFalse(markAll.isEnabled)
        capture("ReaderTodayRead")
        article.press(forDuration: 0.8)
        app.buttons["标为未读"].firstMatch.tap()
        XCTAssertEqual(article.value as? String, "未读")
        article.press(forDuration: 0.8)
        app.buttons["加星标"].firstMatch.tap()
        XCTAssertEqual(article.value as? String, "未读，已加星标")
        capture("ReaderCoverBadges")
    }

    @MainActor
    func testArticleBrowser() throws {
        continueAfterFailure = false
        let title = "海岸周刊"
        let listener = try server(feedTitle: title, extraHTML: #"<p><a href="/tides">查看潮汐预报</a></p>"#)
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        feed.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        article.tap()
        let link = app.webViews.links["查看潮汐预报"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 6))
        link.tap()
        let done = app.buttons.matching(NSPredicate(format: "label IN %@", ["完成", "Done", "关闭", "Close"])).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 6))
        XCTAssertEqual(app.state, .runningForeground)
        let forecast = app.webViews.staticTexts["今日潮汐"].firstMatch
        XCTAssertTrue(forecast.waitForExistence(timeout: 5))
        capture("ReaderInAppBrowser")

        // 从屏幕左缘慢拖并停住，分别验证取消和完成返回。
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        let partial = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: partial, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(done.isHittable)
        let across = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: across, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(link.waitForExistence(timeout: 5))

        link.tap()
        XCTAssertTrue(forecast.waitForExistence(timeout: 5))
        XCTAssertTrue(done.waitForExistence(timeout: 6))
        done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        XCTAssertEqual(app.navigationBars.buttons["reader.read"].value as? String, "已读")
    }

    @MainActor
    func testArticleTableThumbnails() throws {
        continueAfterFailure = false
        let title = "海岸周刊"
        let rows = [("清晨出海", "渔船陆续出港。"),
                    ("环岛公路沿线的海岸风光", "从灯塔一路向北，沿途经过两处海湾和一片常年有候鸟栖息的滩涂。")]
        let markup = rows.enumerated().map { index, row in
            """
            <table><tr>
              <td><a href="/post/\(index)"><img src="/thumb.png" width="120" alt="海岸配图\(index)"></a></td>
              <td><p><a href="/post/\(index)"><strong>\(row.0)</strong></a></p><p>\(row.1)</p></td>
            </tr></table>
            """
        }.joined()
        let listener = try server(feedTitle: title, extraHTML: markup)
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        feed.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        article.tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 8))
        // WebKit 可能将仅含一张图的链接合并为单个辅助功能元素。
        let images = rows.indices.map { index in
            web.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "海岸配图\(index)")).firstMatch
        }
        for image in images { XCTAssertTrue(image.waitForExistence(timeout: 5)) }
        capture("ReaderTableThumbnails")
        let first = images[0].frame
        let second = images[1].frame
        XCTAssertGreaterThanOrEqual(first.width, 108)
        XCTAssertGreaterThanOrEqual(second.width, 108)
        XCTAssertEqual(first.minX, second.minX, accuracy: 1)
        XCTAssertEqual(first.width, second.width, accuracy: 1)
        XCTAssertEqual(first.height, second.height, accuracy: 1)
        XCTAssertLessThan(first.maxX, web.frame.midX)
        XCTAssertLessThan(first.maxY, second.minY)
    }

    private func videoFixture() throws -> Data {
        let host = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/reader-bg-video.mp4")
        let paths = [host, URL(fileURLWithPath: "/tmp/reader-bg-video.mp4")]
        guard let file = paths.first(where: { FileManager.default.isReadableFile(atPath: $0.path) }) else {
            throw XCTSkip("请在 ios/build 或模拟器 /tmp 放入可选测试视频 reader-bg-video.mp4")
        }
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }

    @MainActor
    func testArticleEmbeddedVideo() throws {
        continueAfterFailure = false
        let title = "海岸视频"
        let markup = """
            <iframe src="/inline-player" title="海岸播放器"></iframe><p>航拍海岸线</p>
            """
        let listener = try server(feedTitle: title, extraHTML: markup, video: videoFixture())
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        feed.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        article.tap()
        let web = app.webViews.firstMatch
        let before = web.staticTexts["清晨，灯塔熄灭了。"].firstMatch
        let after = web.staticTexts["航拍海岸线"].firstMatch
        XCTAssertTrue(after.waitForExistence(timeout: 8))
        let middle = (before.frame.maxY + after.frame.minY) / 2
        capture("ReaderEmbeddedVideoInline")
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: middle - web.frame.minY)).tap()
        let player = app.descendants(matching: .any)["reader.video"].firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 8))
        let frame = player.frame
        XCTAssertEqual(frame.width, web.frame.width - 40, accuracy: 4)
        XCTAssertEqual(frame.height, frame.width * 9 / 16, accuracy: 4)
        XCTAssertEqual(frame.midX, web.frame.midX, accuracy: 3)
        XCTAssertEqual(frame.midY, middle, accuracy: 5)
        XCTAssertTrue(app.navigationBars.buttons["reader.read"].isHittable)
        XCTAssertTrue(web.frame.intersects(after.frame))
        capture("ReaderEmbeddedVideoPlaying")
    }

    @MainActor
    func testArticleVideoBackground() throws {
        continueAfterFailure = false
        let video = try videoFixture()
        let title = "海岸周刊"
        let markup = """
            <video controls playsinline src="/test.mp4"></video><p>航拍海岸线</p>
            """
        let listener = try server(feedTitle: title, extraHTML: markup, video: video)
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        feed.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        article.tap()
        let web = app.webViews.firstMatch
        let before = web.staticTexts["清晨，灯塔熄灭了。"].firstMatch
        let after = web.staticTexts["航拍海岸线"].firstMatch
        XCTAssertTrue(after.waitForExistence(timeout: 8))
        let middle = (before.frame.maxY + after.frame.minY) / 2
        capture("ReaderVideoInline")
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: middle - web.frame.minY)).tap()
        let player = app.descendants(matching: .any)["reader.video"].firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 8))
        let frame = player.frame
        XCTAssertEqual(frame.width, web.frame.width - 40, accuracy: 4)
        XCTAssertEqual(frame.midX, web.frame.midX, accuracy: 3)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertLessThan(frame.height, app.frame.height / 2)
        XCTAssertGreaterThan(frame.midY, before.frame.maxY)
        XCTAssertLessThan(frame.midY, after.frame.minY)
        XCTAssertTrue(app.navigationBars.buttons["reader.read"].isHittable)
        capture("ReaderVideoPlaying")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        Thread.sleep(forTimeInterval: 4)
        app.activate()
        XCTAssertTrue(player.waitForExistence(timeout: 5))
        XCTAssertTrue(after.waitForExistence(timeout: 6))
        XCTAssertTrue(web.frame.intersects(after.frame))
        XCTAssertTrue(app.navigationBars.buttons["reader.read"].isHittable)
        capture("ReaderVideoResumed")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertTrue(player.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testArticleMediaAndReadActions() throws {
        continueAfterFailure = false
        let image = expectation(description: "正文图片请求")
        let frame = expectation(description: "内嵌网页请求")
        let title = "海岸周刊"
        let listener = try server(feedTitle: title, media: (image, frame))
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        feed.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        let markAll = app.navigationBars.buttons["reader.markAll"]
        XCTAssertTrue(markAll.waitForExistence(timeout: 4))
        XCTAssertLessThan(markAll.frame.midX, app.frame.width * 0.5)
        XCTAssertFalse(app.buttons["下一篇未读"].exists)
        article.tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 8))
        wait(for: [image, frame], timeout: 10)
        XCTAssertTrue(app.webViews.staticTexts["今日潮汐"].firstMatch.waitForExistence(timeout: 5))
        capture("ReaderMedia")
        let read = app.navigationBars.buttons["reader.read"]
        XCTAssertGreaterThan(read.frame.midX, app.frame.width * 0.75)
        for button in ["上一篇", "下一篇", "分享文章", "下一篇未读", "reader.star", "reader.markAll"] {
            XCTAssertFalse(app.buttons[button].exists)
        }
        XCTAssertEqual(read.value as? String, "已读")
        read.tap()
        XCTAssertEqual(read.value as? String, "未读")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertEqual(article.value as? String, "未读")
        markAll.tap()
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertEqual(article.value as? String, "已读")
        XCTAssertFalse(markAll.isEnabled)
    }

    @MainActor
    func testPlatformByline() throws {
        continueAfterFailure = false
        let title = "海岸公众号合集"
        let listener = try server(feedTitle: title, articleBase: "https://mp.weixin.qq.com/s")
        defer { listener.cancel() }
        let (app, _, article) = try subscribe(listener, title: title)
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        let otherAuthor = app.buttons.matching(NSPredicate(format: "label CONTAINS '潮汐表里的时间'")).firstMatch
        let older = app.buttons.matching(NSPredicate(format: "label CONTAINS '远航的渔船'")).firstMatch
        XCTAssertTrue(otherAuthor.exists)
        XCTAssertFalse(older.exists)
        article.press(forDuration: 0.8)
        let markAuthor = app.buttons["reader.markFeedRead"].firstMatch
        let markSource = app.buttons["reader.markParentRead"].firstMatch
        XCTAssertTrue(markAuthor.waitForExistence(timeout: 4))
        XCTAssertEqual(markAuthor.label, "已读「岸边观察」")
        XCTAssertEqual(markSource.label, "已读「\(title)」")
        capture("ReaderPlatformMenu")
        app.buttons["reader.viewAll"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["岸边观察"].waitForExistence(timeout: 5))
        XCTAssertTrue(article.exists)
        XCTAssertTrue(older.waitForExistence(timeout: 4))
        XCTAssertFalse(otherAuthor.exists)
        capture("ReaderPlatformByline")
        article.press(forDuration: 0.8)
        XCTAssertTrue(markAuthor.waitForExistence(timeout: 4))
        markAuthor.tap()
        XCTAssertEqual(article.value as? String, "已读")
        XCTAssertEqual(older.value as? String, "已读")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(otherAuthor.waitForExistence(timeout: 5))
        XCTAssertEqual(otherAuthor.value as? String, "未读")
        XCTAssertFalse(article.exists)
        otherAuthor.press(forDuration: 0.8)
        XCTAssertTrue(markSource.waitForExistence(timeout: 4))
        XCTAssertEqual(markAuthor.label, "已读「海洋气象台」")
        XCTAssertEqual(markSource.label, "已读「\(title)」")
        markSource.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertEqual(article.value as? String, "已读")
        XCTAssertEqual(otherAuthor.value as? String, "已读")
        XCTAssertFalse(app.buttons["reader.markAll"].isEnabled)
    }

    @MainActor
    func testSourceReadMenu() throws {
        continueAfterFailure = false
        let title = "海岸周刊"
        let listener = try server(feedTitle: title)
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        feed.press(forDuration: 0.8)
        let markFeed = app.buttons["reader.markFeedRead"].firstMatch
        XCTAssertTrue(markFeed.waitForExistence(timeout: 4))
        XCTAssertEqual(markFeed.label, "已读「\(title)」")
        XCTAssertFalse(app.buttons["reader.markParentRead"].exists)
        XCTAssertTrue(markFeed.isEnabled)
        markFeed.tap()
        XCTAssertFalse(app.sheets.firstMatch.exists)
        feed.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 4))
        XCTAssertEqual(article.value as? String, "已读")
        XCTAssertFalse(app.buttons["reader.markAll"].isEnabled)
        article.press(forDuration: 0.8)
        XCTAssertTrue(markFeed.waitForExistence(timeout: 4))
        XCTAssertEqual(markFeed.label, "已读「\(title)」")
        XCTAssertFalse(app.buttons["reader.markParentRead"].exists)
        XCTAssertTrue(markFeed.isEnabled)
        let viewAll = app.buttons["reader.viewAll"].firstMatch
        XCTAssertEqual(viewAll.label, "查看全部")
        XCTAssertTrue(viewAll.isEnabled)
        capture("ReaderAuthorMenu")
        viewAll.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS '远航的渔船'")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS '潮汐表里的时间'")).firstMatch.exists)
        capture("ReaderBySource")
        XCTAssertFalse(app.buttons["reader.markAll"].isEnabled)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 4))
        article.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).press(forDuration: 0.1, thenDragTo: article.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.5)))
        capture("ReadSwipe")
        app.buttons["未读"].firstMatch.tap()
        XCTAssertEqual(article.value as? String, "未读")
        XCTAssertTrue(app.buttons["reader.markAll"].isEnabled)
        article.press(forDuration: 0.8)
        XCTAssertTrue(markFeed.waitForExistence(timeout: 4))
        XCTAssertTrue(markFeed.isEnabled)
        markFeed.tap()
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertEqual(article.value as? String, "已读")
        XCTAssertFalse(app.buttons["reader.markAll"].isEnabled)
    }

    @MainActor
    func testOlderCacheIsAvailableFromEmptyHomeOffline() throws {
        continueAfterFailure = false
        let title = "海岸旧闻"
        let listener = try server(feedTitle: title, articleAge: 25 * 3600)
        defer { listener.cancel() }
        let (app, _, article) = try subscribe(listener, title: title)
        app.terminate()
        listener.cancel()
        launchReader(app)
        let history = app.buttons["reader.history"]
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        XCTAssertFalse(article.exists)
        history.tap()
        XCTAssertTrue(app.navigationBars["全部文章"].waitForExistence(timeout: 5))
        XCTAssertTrue(article.waitForExistence(timeout: 5))
    }

    @MainActor
    func testSubscribeReadStarAndUnsubscribeOffline() throws {
        continueAfterFailure = false
        let title = "海岸周刊"
        let listener = try server(feedTitle: title, articleAge: 23 * 3600)
        defer { listener.cancel() }
        let (app, feed, article) = try subscribe(listener, title: title)
        capture("ReaderFeeds")
        app.navigationBars.buttons.firstMatch.tap()
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "潮汐表里的时间")).firstMatch
        let older = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "远航的渔船")).firstMatch
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertTrue(second.exists)
        XCTAssertFalse(older.exists)
        capture("ReaderTimeline")
        app.tabBars.buttons["资料库"].tap()
        let all = app.buttons["reader.all"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        all.tap()
        XCTAssertTrue(app.navigationBars["全部文章"].waitForExistence(timeout: 5))
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        XCTAssertTrue(article.exists)
        XCTAssertTrue(second.exists)
        capture("ReaderAll")
        app.tabBars.buttons["阅读"].tap()
        XCTAssertTrue(app.navigationBars["阅读"].waitForExistence(timeout: 5))
        XCTAssertFalse(older.exists)
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        article.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).press(
            forDuration: 0.1, thenDragTo: article.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.5)))
        capture("StarSwipe")
        app.buttons["星标"].firstMatch.tap()
        XCTAssertEqual(article.value as? String, "未读，已加星标")
        article.tap()
        XCTAssertTrue(app.staticTexts["清晨，灯塔熄灭了。"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.navigationBars.buttons["reader.read"].value as? String, "已读")
        XCTAssertFalse(app.buttons["reader.star"].exists)
        capture("ReaderArticle")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertEqual(article.value as? String, "已读，已加星标")
        XCTAssertLessThan(article.frame.minY, second.frame.minY)
        let start = article.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(article.waitForNonExistence(timeout: 5))
        XCTAssertEqual(second.value as? String, "未读")
        second.tap()
        XCTAssertTrue(app.webViews.staticTexts["昨天的潮水比今天早到了五十分钟。"].firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons["reader.read"].value as? String, "已读")
        capture("ReaderPlainText")
        app.buttons["reader.read"].tap()
        XCTAssertEqual(app.buttons["reader.read"].value as? String, "未读")

        // 关闭订阅服务，确保文章和状态来自本地缓存。
        app.terminate()
        listener.cancel()
        launchReader(app)
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertEqual(second.value as? String, "未读")
        XCTAssertFalse(article.exists)
        let filter = app.navigationBars.buttons["reader.todayFilter"]
        XCTAssertTrue(filter.isEnabled)
        filter.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 4))
        XCTAssertTrue(second.exists)
        XCTAssertFalse(older.exists)
        capture("ReaderTodayAll")
        filter.tap()
        XCTAssertTrue(article.waitForNonExistence(timeout: 4))
        XCTAssertTrue(second.exists)
        second.tap()
        XCTAssertTrue(app.webViews.staticTexts["昨天的潮水比今天早到了五十分钟。"].firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertEqual(second.value as? String, "已读")
        XCTAssertFalse(older.exists)
        XCTAssertTrue(filter.exists)
        XCTAssertFalse(filter.isEnabled)
        capture("TodayAfterReading")
        openReaderLibrary(app)
        all.tap()
        XCTAssertTrue(app.navigationBars["全部文章"].waitForExistence(timeout: 5))
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        XCTAssertEqual(older.value as? String, "未读")
        XCTAssertEqual(article.value as? String, "已读，已加星标")
        XCTAssertEqual(second.value as? String, "已读")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["reader.starred"].waitForExistence(timeout: 5))
        app.buttons["reader.starred"].tap()
        XCTAssertTrue(article.waitForExistence(timeout: 5))
        XCTAssertEqual(article.value as? String, "已读，已加星标")
        article.tap()
        XCTAssertTrue(app.staticTexts["清晨，灯塔熄灭了。"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["reader.sources"].tap()
        XCTAssertTrue(feed.waitForExistence(timeout: 5))
        feed.press(forDuration: 0.8)
        app.buttons["取消订阅"].firstMatch.tap()
        let confirm = app.alerts.buttons["取消订阅"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(feed.waitForNonExistence(timeout: 5))
    }
}
#endif
