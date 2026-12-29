import XCTest
import Network

extension XCUIApplication {
    @MainActor
    func dragScrollIndicatorToBottom(title: String) {
        // 先短滑让系统滚动条出现，马上按住滑块往下拖。普通列表拖动方向相反。
        let origin = coordinate(withNormalizedOffset: .zero)
        let bounds = frame
        let top = navigationBars[title].frame.maxY
        let start = origin.withOffset(CGVector(dx: bounds.midX, dy: bounds.midY))
        let thumb = origin.withOffset(CGVector(dx: bounds.width - 4, dy: top + 32))
        let end = origin.withOffset(CGVector(dx: bounds.width - 4, dy: bounds.height - 32))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -130)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        thumb.press(forDuration: 0.55, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.3)
    }
}

extension XCUIElement {
    // 固定拖动距离，区分只展开按钮和滑到底直接执行。
    @MainActor
    func swipeRow(right: Bool, full: Bool = false) {
        let start = coordinate(withNormalizedOffset: CGVector(dx: right ? 0.08 : 0.92, dy: 0.5))
        let endX: CGFloat = full ? 0.96 : 0.44
        let end = coordinate(withNormalizedOffset: CGVector(dx: right ? endX : 1 - endX, dy: 0.5))
        start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.12)
    }
}

enum MediaFixture {
    // AVPlayer 会先请求文件开头的几个字节，再按需读取元数据和媒体区间。
    static func response(_ media: Data, type: String, request: String) -> Data {
        var status = "200 OK"
        var bytes = media.startIndex..<media.endIndex
        var contentRange = ""
        let prefix = "range: bytes="
        if let header = request.lowercased().components(separatedBy: "\r\n").first(where: { $0.hasPrefix(prefix) }) {
            let parts = header.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2, let start = Int(parts[0]), media.indices.contains(start),
                  let end = parts[1].isEmpty ? media.indices.last : Int(parts[1]), end >= start else {
                return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(media.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            status = "206 Partial Content"
            bytes = start..<(min(end, media.count - 1) + 1)
            contentRange = "Content-Range: bytes \(start)-\(bytes.upperBound - 1)/\(media.count)\r\n"
        }
        let header = "HTTP/1.1 \(status)\r\nAccept-Ranges: bytes\r\n\(contentRange)Content-Type: \(type)\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        if !request.hasPrefix("HEAD ") { response.append(media[bytes]) }
        return response
    }
}

final class OfflineTests: XCTestCase {
    // 生成单声道静音，避免测试依赖服务或播放真实声音。
    private func wave(seconds: Int) -> Data {
        let size = seconds * 8000
        var data = Data("RIFF".utf8)
        func append(_ n: Int) {
            var value = UInt32(n).littleEndian
            data.append(Data(bytes: &value, count: 4))
        }
        append(size + 36)
        data.append(Data("WAVEfmt ".utf8))
        append(16)
        append(0x00010001)
        append(8000)
        append(8000)
        append(0x00080001)
        data.append(Data("data".utf8))
        append(size)
        data.append(Data(repeating: 128, count: size))
        return data
    }

    private func server(title: String, feed: String = "test") throws -> NWListener {
        let catalog = Data("""
          {"feeds":[{"id":"\(feed)","title":"测试节目","episodes":[
            {"g":"previous","t":"上一集","d":60,"p":1500,"u":"sample.wav"},
            {"g":"\(title)","t":"\(title)","d":60,"p":2000,"u":"sample.wav"},
            {"g":"bad","t":"无效文件","d":90,"p":1000,"u":"bad.mp3"}]}]}
          """.utf8)
        return try server(catalog: catalog)
    }

    private func server(catalog: Data, seconds: Int = 60, unavailableOnce: XCTestExpectation? = nil,
                        history: Data? = nil, cover: Data? = nil,
                        rangeRetry: XCTestExpectation? = nil, managedCatalog: Data? = nil) throws -> NWListener {
        let listener = try NWListener(using: .tcp)
        let ready = expectation(description: "HTTP server")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        // 所有连接共用同一串行队列，仅第一次请求音频时返回 503。
        let queue = DispatchQueue(label: "PodcastUITests.HTTP")
        var pendingFailure = unavailableOnce
        var rangeRequests = 0
        var accepted = false
        let audio = wave(seconds: seconds)
        let remote = "dev-" + UUID().uuidString.prefix(8).lowercased() + ".json"
        let dashboard = Data("""
          {"Capacity":1000000000,"Free":800000000,"Paused":false,
           "Channels":[{"ID":"test","Title":"测试节目","Provider":"rss","Ready":3,"Total":3,"Pending":0,"Failed":0}],
           "State":{"test":{"Enabled":true,"Busy":false}}}
          """.utf8)
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { request, _, _, _ in
                let line = String(decoding: request ?? Data(), as: UTF8.self)
                let sound = line.hasPrefix("GET /sample.wav ")
                let artwork = line.hasPrefix("GET /cover.png ")
                let manage = line.hasPrefix("POST /feeds/api/dashboard ")
                let status: String
                let body: Data
                var rangeHeader = ""
                if sound, let failure = pendingFailure {
                    pendingFailure = nil
                    failure.fulfill()
                    status = "503 Service Unavailable"
                    body = Data("Unavailable".utf8)
                } else if sound, let rangeRetry {
                    // 两次都返回能播放的音频，第一次的范围只覆盖文件的一部分。
                    rangeRequests += 1
                    if rangeRequests == 2 { rangeRetry.fulfill() }
                    let total = rangeRequests == 1 ? audio.count * 2 : audio.count
                    status = "206 Partial Content"
                    rangeHeader = "Content-Range: bytes 0-\(audio.count - 1)/\(total)\r\n"
                    body = audio
                } else {
                    status = "200 OK"
                    if sound || line.hasPrefix("HEAD /sample.wav ") {
                        let response = MediaFixture.response(audio, type: "audio/wav", request: line)
                        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                    if artwork, let cover { body = cover }
                    else if manage {
                        accepted = true
                        body = Data(#"{"accepted":1}"#.utf8)
                    } else if accepted, let managedCatalog, line.hasPrefix("GET /api/feeds.json?refresh=1 ") {
                        body = managedCatalog
                    } else if line.hasPrefix("GET /api/") { body = catalog }
                    else if line.hasPrefix("GET /feeds/api/dashboard ") { body = dashboard }
                    else if let history, line.hasPrefix("GET /sync/ ") {
                        body = Data("""
                            [{"name":"\(remote)","mtime":"Fri, 18 Dec 2026 00:00:00 GMT","size":\(history.count)}]
                            """.utf8)
                    } else if let history, line.hasPrefix("GET /sync/" + remote + " ") { body = history }
                    else { body = Data("[]".utf8) }
                }
                let mime = sound ? "audio/wav" : artwork ? "image/png" : "application/json"
                let header = "HTTP/1.1 \(status)\r\n\(rangeHeader)Content-Type: \(mime)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                let response = Data(header.utf8) + body
                if manage {
                    queue.asyncAfter(deadline: .now() + 2) {
                        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                    }
                } else {
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        return listener
    }

    #if targetEnvironment(simulator)
    @MainActor
    private func launchPodcasts(_ app: XCUIApplication) {
        app.launch()
        app.tabBars.buttons["播客"].tap()
    }

    @MainActor
    private func removeDownload(_ row: XCUIElement, in app: XCUIApplication) {
        row.press(forDuration: 0.8)
        app.buttons["移除下载"].tap()
    }

    @MainActor
    private func launchSeries(downloads: Int = 0, seconds: Int = 60, unavailableOnce: XCTestExpectation? = nil,
                              rangeRetry: XCTestExpectation? = nil, automatic: Bool = false,
                              unlockFilesOnce: Bool = false) throws
        -> (app: XCUIApplication, rows: [XCUIElement]) {
        continueAfterFailure = false
        let feed = UUID().uuidString
        let catalog = Data("""
          {"feeds":[{"id":"\(feed)","title":"连播测试","episodes":[
            {"g":"1","t":"第一集","d":\(seconds),"p":3000,"u":"sample.wav"},
            {"g":"2","t":"第二集","d":\(seconds),"p":2000,"u":"sample.wav"},
            {"g":"3","t":"第三集","d":\(seconds),"p":1000,"u":"sample.wav"}]}]}
          """.utf8)
        let listener = try server(catalog: catalog, seconds: seconds, unavailableOnce: unavailableOnce, rangeRetry: rangeRetry)
        addTeardownBlock { listener.cancel() }
        let app = XCUIApplication()
        if unlockFilesOnce { app.launchEnvironment["PODCAST_TEST_SMB_AUTH"] = "once" }
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-downloadLatest", downloads == 0 ? "NO" : "YES", "-latestCount", String(max(1, downloads)),
                               "-automaticDownload", automatic ? "YES" : "NO",
                               "-oldestFirst", "NO", "-hideFinished", downloads == 0 ? "YES" : "NO"]
        launchPodcasts(app)
        let rows = (1...3).map { app.buttons["episode.\(feed)/\($0)"] }
        XCTAssertTrue(rows[0].waitForExistence(timeout: 15))
        if let unavailableOnce { wait(for: [unavailableOnce], timeout: 10) }
        if let rangeRetry { wait(for: [rangeRetry], timeout: 20) }
        let ready = NSPredicate(format: "label CONTAINS '已下载'")
        let expectations = rows.prefix(downloads).map { XCTNSPredicateExpectation(predicate: ready, object: $0) }
        if !expectations.isEmpty { wait(for: expectations, timeout: 30) }
        return (app, rows)
    }

    @MainActor
    private func unifiedSettingsButton(_ app: XCUIApplication) -> XCUIElement {
        let entries = app.buttons.matching(NSPredicate(format: "label == %@", "设置"))
        XCTAssertTrue(entries.firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(app.buttons["设置与管理"].exists)
        XCTAssertFalse(app.buttons["管理"].exists)
        return entries.firstMatch
    }

    @MainActor
    func testPodcastToolbarPlacement() throws {
        let listener = try server(title: "测试单集")
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        // 让筛选开关读写自己的偏好，启动参数中的 -hideFinished 会覆盖点按后的值。
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
        launchPodcasts(app)
        let menu = app.navigationBars.buttons["筛选与设置"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        let show = app.navigationBars.buttons["显示已完播"]
        let hide = app.navigationBars.buttons["隐藏已完播"]
        let filters = show.exists ? [show, hide] : [hide, show]
        for filter in filters {
            XCTAssertTrue(filter.waitForExistence(timeout: 4))
            XCTAssertLessThan(menu.frame.midX, app.frame.midX)
            XCTAssertGreaterThan(filter.frame.midX, app.frame.midX)
            filter.tap()
        }
        XCTAssertTrue(filters[0].waitForExistence(timeout: 4))
        menu.tap()
        XCTAssertTrue(unifiedSettingsButton(app).isHittable)
    }

    @MainActor
    func testHomeMenuSharesMixingSetting() throws {
        let (app, rows) = try launchSeries()
        let menu = app.navigationBars.buttons["筛选与设置"]
        let label = "同时播放"
        let setting = app.switches[label].firstMatch
        menu.tap()
        XCTAssertFalse(app.buttons["最近完播"].exists)
        XCTAssertFalse(app.buttons["最新在前"].exists)
        app.buttons["最早在前"].tap()
        XCTAssertLessThan(rows[2].frame.minY, rows[0].frame.minY)
        menu.tap()
        XCTAssertFalse(app.buttons["最早在前"].exists)
        app.buttons["最新在前"].tap()
        XCTAssertLessThan(rows[0].frame.minY, rows[2].frame.minY)
        menu.tap()
        unifiedSettingsButton(app).tap()
        let managementBar = app.navigationBars["设置"]
        XCTAssertTrue(managementBar.waitForExistence(timeout: 5))
        XCTAssertTrue(setting.waitForExistence(timeout: 5))
        let initial = try XCTUnwrap(setting.value as? String)
        managementBar.buttons.firstMatch.tap()
        menu.tap()
        let mixing = app.buttons[label]
        XCTAssertTrue(mixing.waitForExistence(timeout: 5))
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "HomeMenu"
        capture.lifetime = .keepAlways
        add(capture)
        mixing.tap()
        menu.tap()
        app.buttons["设置"].tap()
        XCTAssertFalse(app.tabBars.buttons["管理"].exists)
        XCTAssertTrue(setting.waitForExistence(timeout: 5))
        XCTAssertTrue(setting.isHittable)
        XCTAssertEqual(setting.value as? String, initial == "1" ? "0" : "1")
        let management = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        management.name = "Management"
        management.lifetime = .keepAlways
        add(management)
        setting.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(setting.value as? String, initial)
        managementBar.buttons.firstMatch.tap()
        rows[0].tap()
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 5))
        let current = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        current.name = "HomePlaying"
        current.lifetime = .keepAlways
        add(current)
        app.buttons["暂停"].tap()
    }

    @MainActor
    func testVolumeBoostRequiresMixing() throws {
        let (app, _) = try launchSeries()
        XCTAssertFalse(app.tabBars.buttons["管理"].exists)
        app.navigationBars.buttons["筛选与设置"].tap()
        app.buttons["设置"].tap()
        let mixing = app.switches["同时播放"].firstMatch
        let volume = app.sliders["播客音量"]
        let reset = app.buttons["重设播客音量为 100%"]
        XCTAssertTrue(mixing.waitForExistence(timeout: 5))
        let initial = try XCTUnwrap(mixing.value as? String)
        let toggle = mixing.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5))
        if initial != "1" { toggle.tap() }
        volume.adjust(toNormalizedSliderPosition: 1)
        XCTAssertEqual(volume.value as? String, "300%")
        XCTAssertTrue(reset.isHittable)
        toggle.tap()
        XCTAssertEqual(volume.value as? String, "100%")
        XCTAssertFalse(reset.exists)
        volume.adjust(toNormalizedSliderPosition: 0.5)
        let lower = try XCTUnwrap(volume.value as? String)
        XCTAssertNotEqual(lower, "100%")
        XCTAssertFalse(reset.exists)
        toggle.tap()
        XCTAssertEqual(volume.value as? String, lower)
        XCTAssertTrue(reset.isHittable)
        toggle.tap()
        XCTAssertEqual(volume.value as? String, lower)
        volume.adjust(toNormalizedSliderPosition: 1)
        XCTAssertEqual(volume.value as? String, "100%")
        if initial == "1" { toggle.tap() }
    }

    @MainActor
    func testCompactEpisodeMetadata() throws {
        let (app, rows) = try launchSeries()
        let row = rows[0]
        let date = Date(timeIntervalSince1970: 3).formatted(
            .dateTime.year().month().day().locale(Locale(identifier: "zh_CN")))
        func capture(_ name: String) {
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }

        XCTAssertTrue(row.label.contains("连播测试"))
        XCTAssertTrue(row.label.contains(date))
        capture("EpisodeBeforePlaying")
        row.tap()
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 5))
        XCTAssertFalse(row.label.contains("连播测试"))
        XCTAssertTrue(row.label.contains(date))
        XCTAssertTrue(rows[1].label.contains("连播测试"))
        capture("EpisodePlaying")
    }

    @MainActor
    private func launchLongSeries(count: Int) throws -> (XCUIApplication, String) {
        continueAfterFailure = false
        let feed = UUID().uuidString
        let items = (0..<count).map { n in
            #"{"g":"\#(n)","t":"海边散步第\#(n)集","d":60,"p":\#(1000-n),"u":"sample.wav"}"#
        }
        let catalog = Data("""
          {"feeds":[{"id":"\(feed)","title":"海边散步","episodes":[\(items.joined(separator: ","))]}]}
          """.utf8)
        let listener = try server(catalog: catalog)
        addTeardownBlock { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-downloadLatest", "NO", "-oldestFirst", "NO"]
        launchPodcasts(app)
        XCTAssertTrue(app.buttons["episode.\(feed)/0"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["播客"].exists)
        return (app, feed)
    }

    @MainActor
    func testScrollIndicatorReachesPastFirstPage() throws {
        let (app, feed) = try launchLongSeries(count: 160)
        app.dragScrollIndicatorToBottom(title: "播客")
        let last = app.buttons["episode.\(feed)/159"]
        XCTAssertTrue(last.isHittable)
        let y = last.frame.minY
        last.swipeRow(right: false)
        XCTAssertTrue(app.buttons["已听"].waitForExistence(timeout: 3))
        app.tabBars.buttons["阅读"].tap()
        app.tabBars.buttons["播客"].tap()
        XCTAssertFalse(app.buttons["已听"].exists)
        XCTAssertTrue(last.isHittable)
        XCTAssertEqual(last.frame.minY, y, accuracy: 2)
    }

    @MainActor
    func testPagingAndSharedMiniPlayer() throws {
        let (app, feed) = try launchLongSeries(count: 55)
        let first = app.buttons["episode.\(feed)/0"]
        first.tap()
        app.buttons["暂停"].tap()
        let player = app.buttons["展开播放器，海边散步第0集"]
        let frame = player.frame
        for tab in ["资料库", "阅读", "资料库", "文件", "播客"] {
            app.tabBars.buttons[tab].tap()
            if tab != "播客" {
                XCTAssertTrue(player.waitForNonExistence(timeout: 4))
            } else {
                XCTAssertTrue(player.waitForExistence(timeout: 4))
                XCTAssertTrue(player.isHittable)
                XCTAssertEqual(player.frame, frame)
            }
        }
        let last = app.buttons["episode.\(feed)/54"]
        XCTAssertFalse(last.exists)
        for _ in 0..<12 {
            // 行边缘露出时也可能可点，等最后一行完整滚到播放栏上方。
            if last.exists && last.isHittable && last.frame.maxY <= player.frame.minY + 1 { break }
            app.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(last.isHittable)
        XCTAssertLessThanOrEqual(last.frame.maxY, player.frame.minY + 1)
        last.tap()
        XCTAssertTrue(app.buttons["展开播放器，海边散步第54集"].waitForExistence(timeout: 4))
    }

    @MainActor
    private func librarySearch(_ app: XCUIApplication) -> XCUIElement {
        let search = app.searchFields["搜索资料库"]
        for _ in 0..<3 {
            if search.exists && search.isHittable { break }
            app.swipeDown()
        }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertTrue(search.isHittable)
        return search
    }

    @MainActor
    func testMiniPlayerSearchKeyboard() throws {
        let (app, rows) = try launchSeries()
        rows[0].tap()
        app.buttons["暂停"].tap()
        app.tabBars.buttons["资料库"].tap()
        let player = app.buttons["展开播放器，第一集"]
        XCTAssertTrue(player.waitForNonExistence(timeout: 4))
        let search = librarySearch(app)
        search.tap()
        let keyboard = app.keyboards.firstMatch
        try XCTSkipUnless(keyboard.waitForExistence(timeout: 4), "需要屏幕键盘")
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "SearchKeyboard"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertFalse(player.exists)
        if !app.buttons["节目"].isHittable { app.swipeUp() }
        XCTAssertTrue(app.buttons["节目"].isHittable)
        app.buttons["取消"].tap()
        XCTAssertFalse(player.exists)
        librarySearch(app).tap()
        search.typeText("第一集")
        XCTAssertTrue(rows[0].waitForExistence(timeout: 5))
        XCTAssertFalse(player.exists)
        search.typeText("\n")
        XCTAssertFalse(player.exists)
    }

    @MainActor
    func testMiniPlayerOverScrollingLibrary() throws {
        continueAfterFailure = false
        let shows = ["海边散步", "周末书房", "远方来信", "落日飞车", "城市漫游", "深夜电台",
                     "公园一角", "明日清晨", "设计之外", "奇妙故事", "数字生活", "昨日电影"]
        let feeds = shows.enumerated().map { i, name in
            """
            {"id":"cover\(i)","title":"\(name)","episodes":[
              {"g":"sample","t":"走过海岸线，听一场冬日的雨","d":60,"p":\(1_797_599_000_000 - i * 3600000),"u":"sample.wav"}]}
            """
        }
        let listener = try server(catalog: Data("{\"feeds\":[\(feeds.joined(separator: ","))]}".utf8))
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-downloadLatest", "NO", "-oldestFirst", "NO", "-libraryOldest", "NO"]
        launchPodcasts(app)
        let first = app.buttons["episode.cover0/sample"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()
        XCTAssertTrue(app.buttons["暂停"].waitForExistence(timeout: 5))
        app.buttons["暂停"].tap()
        app.tabBars.buttons["资料库"].tap()
        XCTAssertTrue(app.buttons["节目"].waitForExistence(timeout: 5))
        func capture(_ name: String) {
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        capture("LibraryTop")
        let title = app.navigationBars["资料库"]
        let expandedHeight = title.frame.height
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.66))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.48))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        capture("LibraryScrolled")
        let player = app.buttons["展开播放器，走过海岸线，听一场冬日的雨"]
        let last = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "昨日电影")).firstMatch
        app.swipeUp(velocity: .fast)
        app.swipeUp()
        capture("LibraryBottom")
        XCTAssertLessThan(title.frame.height, expandedHeight)
        XCTAssertTrue(last.waitForExistence(timeout: 4))
        XCTAssertFalse(player.exists)
        XCTAssertLessThanOrEqual(last.frame.maxY, app.tabBars.firstMatch.frame.minY)
        XCTAssertGreaterThan(last.frame.maxY, app.tabBars.firstMatch.frame.minY - 48)
        app.tabBars.buttons["播客"].tap()
        XCTAssertTrue(player.waitForExistence(timeout: 4))
        player.tap()
        app.buttons["更多操作"].tap()
        app.buttons["关闭播放器"].tap()
        XCTAssertTrue(app.buttons["下一集"].waitForNonExistence(timeout: 4))
        app.tabBars.buttons["资料库"].tap()
        app.swipeUp()
        capture("LibraryWithoutPlayer")
        XCTAssertLessThanOrEqual(last.frame.maxY, app.tabBars.firstMatch.frame.minY - 8)
        XCTAssertGreaterThan(last.frame.maxY, app.tabBars.firstMatch.frame.minY - 40)
    }

    @MainActor
    func testUnpinOnlyExpiredCompletions() throws {
        continueAfterFailure = false
        let feed = UUID().uuidString
        let catalog = Data("""
            {"feeds":[{"id":"\(feed)","title":"置顶期限","episodes":[
            {"g":"old","t":"四天前听完","u":"sample.wav"},
            {"g":"new","t":"昨天听完","u":"sample.wav"},
            {"g":"pending","t":"未完播","u":"sample.wav"}]}]}
            """.utf8)
        let today = Date().timeIntervalSince1970 * 1000
        let day = 86_400_000.0
        let history = Data("""
            {"progress":{"\(feed)/old":{"f":1,"v":1,"c":\(today - 4 * day)},
                         "\(feed)/new":{"f":1,"v":2,"c":\(today - day)}},
             "pins":{"\(feed)/old":{"on":1,"v":3},"\(feed)/new":{"on":1,"v":4},
                     "\(feed)/pending":{"on":1,"v":5}}}
            """.utf8)
        let listener = try server(catalog: catalog, history: history)
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
        launchPodcasts(app)
        XCTAssertTrue(app.navigationBars.buttons["togglePins"].waitForExistence(timeout: 10))
        app.tabBars.buttons["资料库"].tap()
        app.buttons["置顶"].tap()
        let recent = app.buttons["episode.\(feed)/new"]
        let pending = app.buttons["episode.\(feed)/pending"]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertTrue(pending.exists)
        XCTAssertFalse(app.buttons["episode.\(feed)/old"].exists)
        for row in [recent, pending] {
            row.swipeRow(right: true)
            app.buttons["取消置顶"].tap()
        }
    }

    @MainActor
    func testExpiredPinWaitsForSyncAfterRelaunch() throws {
        continueAfterFailure = false
        let feed = UUID().uuidString
        let id = feed + "/one"
        let catalog = Data("""
            {"feeds":[{"id":"\(feed)","title":"离线置顶","episodes":[
            {"g":"one","t":"重启前已听完","d":60,"u":"sample.wav"}]}]}
            """.utf8)
        let old = Date().addingTimeInterval(-4 * 86400).timeIntervalSince1970 * 1000
        let finished = Data("""
            {"progress":{"\(id)":{"f":1,"v":1,"c":\(old)}},"pins":{"\(id)":{"on":1,"v":2}}}
            """.utf8)
        let reverted = Data("""
            {"progress":{"\(id)":{"f":0,"p":0,"c":0,"v":3}}}
            """.utf8)
        let app = XCUIApplication()
        let row = app.buttons["episode." + id]
        func launch(history: Data, days: Int) throws {
            let listener = try server(catalog: catalog, history: history)
            addTeardownBlock { listener.cancel() }
            app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
            app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                                   "-downloadLatest", "NO", "-hideFinished", "NO", "-unpinDays", String(days)]
            launchPodcasts(app)
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            app.tabBars.buttons["资料库"].tap()
            app.buttons["置顶"].tap()
            XCTAssertTrue(app.navigationBars["置顶"].waitForExistence(timeout: 5))
            XCTAssertTrue(row.waitForExistence(timeout: 5))
        }
        try launch(history: finished, days: 0)
        XCTAssertTrue(row.label.contains("已完播"))
        app.terminate()
        // 启用三天期限，但本次同步文件不完整。应保留已知的置顶，等下一次核对。
        try launch(history: Data("{".utf8), days: 3)
        XCTAssertTrue(row.label.contains("已完播"))
        app.terminate()
        try launch(history: reverted, days: 3)
        XCTAssertFalse(row.label.contains("已完播"))
        row.swipeRow(right: true)
        app.buttons["取消置顶"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testFavoriteSurvivesUnpinAndRelaunch() throws {
        let (app, rows) = try launchSeries()
        let row = rows[0]
        let timeline = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        timeline.name = "PodcastTimeline"
        timeline.lifetime = .keepAlways
        add(timeline)
        row.press(forDuration: 0.8)
        app.buttons["收藏"].tap()
        row.press(forDuration: 0.8)
        app.buttons["置顶"].tap()
        let pins = app.navigationBars.buttons["togglePins"]
        XCTAssertTrue(pins.waitForExistence(timeout: 5))
        let badges = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        badges.name = "PodcastCoverBadges"
        badges.lifetime = .keepAlways
        add(badges)
        row.swipeRow(right: true)
        app.buttons["取消置顶"].tap()
        XCTAssertTrue(pins.waitForNonExistence(timeout: 5))

        app.terminate()
        app.launch()
        app.tabBars.buttons["资料库"].tap()
        app.buttons["收藏"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["置顶"].waitForExistence(timeout: 5))
        app.buttons["取消收藏"].tap()
        XCTAssertTrue(app.staticTexts["还没有收藏单集"].waitForExistence(timeout: 5))
        XCTAssertFalse(row.exists)
    }

    @MainActor
    func testPlaylistPersistsAcrossRelaunchAndCanBeDeleted() throws {
        let (app, rows) = try launchSeries()
        let name = "通勤" + String(UUID().uuidString.prefix(6))
        rows[1].press(forDuration: 0.8)
        app.buttons["添加到播放列表"].tap()
        let field = app.textFields["名称"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        app.buttons["新建并添加"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))

        app.terminate()
        app.launch()
        app.tabBars.buttons["资料库"].tap()
        app.buttons["播放列表"].tap()
        let playlist = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        playlist.tap()
        let track = app.buttons.matching(NSPredicate(format: "label CONTAINS '第二集' AND label CONTAINS '连播测试'")).firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 5))
        app.navigationBars[name].buttons.firstMatch.tap()
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        playlist.swipeLeft()
        app.buttons["删除"].tap()
        app.buttons["删除播放列表"].tap()
        XCTAssertTrue(playlist.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testMarkPlayingEpisodeAdvancesAndStopsAtEnd() throws {
        let (app, rows) = try launchSeries(downloads: 3)
        func markDone(_ row: XCUIElement) {
            row.press(forDuration: 0.8)
            app.buttons["标为已完播"].tap()
        }
        rows[0].tap()
        XCTAssertTrue(app.buttons["展开播放器，第一集"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["暂停"].exists)
        markDone(rows[1])
        XCTAssertTrue(app.buttons["展开播放器，第一集"].exists)
        markDone(rows[0])
        let last = app.buttons["展开播放器，第三集"]
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["暂停"].exists)
        markDone(rows[2])
        XCTAssertTrue(last.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["暂停"].exists)
        for row in rows {
            removeDownload(row, in: app)
        }
    }

    @MainActor
    func testNearEndBookmarkDoesNotAdvanceUntilPlaybackEnds() throws {
        let (app, rows) = try launchSeries(downloads: 2)
        rows[0].tap()
        app.buttons["展开播放器，第一集"].tap()
        let toggle = app.buttons["fullPlaybackToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        // 暂停时快进到 59.5 秒，触发 98% 完播书签，但音频还有半秒。
        let forward = app.buttons["前进 30 秒"]
        forward.tap()
        forward.tap()
        XCTAssertTrue(app.staticTexts["第一集"].exists)
        XCTAssertEqual(toggle.label, "播放")
        let timeline = app.descendants(matching: .any)["播放进度"].firstMatch
        XCTAssertEqual(timeline.value as? String, "0:59")
        toggle.tap()
        XCTAssertTrue(app.staticTexts["第二集"].waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "暂停")
        toggle.tap()
        app.buttons["收起播放器"].tap()
        for row in rows.prefix(2) {
            removeDownload(row, in: app)
        }
    }

    @MainActor
    func testNaturalEndStaysInOfflineQueue() throws {
        let (app, rows) = try launchSeries(downloads: 2, seconds: 8)
        app.tabBars.buttons["资料库"].tap()
        app.buttons["已下载"].tap()
        XCTAssertTrue(rows[1].waitForExistence(timeout: 5))
        XCTAssertFalse(rows[2].exists)
        // 已下载按任务创建时间倒序排列，第三集不在离线队列里。
        rows[1].tap()
        XCTAssertFalse(app.buttons["展开播放器，第二集"].exists)
        app.tabBars.buttons["播客"].tap()
        XCTAssertTrue(app.buttons["展开播放器，第二集"].waitForExistence(timeout: 3))
        let last = app.buttons["展开播放器，第一集"]
        XCTAssertTrue(last.waitForExistence(timeout: 8))
        XCTAssertTrue(last.waitForNonExistence(timeout: 8))
        XCTAssertFalse(app.buttons["暂停"].exists)
        app.tabBars.buttons["资料库"].tap()
        for row in rows.prefix(2) {
            XCTAssertTrue(row.label.contains("已完播"))
            row.swipeRow(right: true)
            app.buttons["移除下载"].tap()
        }
    }

    @MainActor
    func testResumeCurrentEpisodeFromDownloadsSwitchesToOfflineQueue() throws {
        let (app, rows) = try launchSeries(downloads: 2, seconds: 14)
        rows[1].tap()
        let pause = app.buttons["暂停"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        app.tabBars.buttons["资料库"].tap()
        app.buttons["已下载"].tap()
        XCTAssertTrue(rows[1].waitForExistence(timeout: 5))
        rows[1].tap()
        app.tabBars.buttons["播客"].tap()
        // 在线列表的下一集是第三集（未下载），离线列表下一集是第一集。
        XCTAssertTrue(app.buttons["展开播放器，第一集"].waitForExistence(timeout: 18))
        XCTAssertFalse(app.buttons["展开播放器，第三集"].exists)
        pause.tap()
        app.tabBars.buttons["资料库"].tap()
        for row in rows.prefix(2) {
            row.swipeRow(right: true)
            app.buttons["移除下载"].tap()
        }
    }

    @MainActor
    func testMiniPlayerSwipeToExpand() throws {
        let (app, rows) = try launchSeries()
        rows[0].tap()
        app.buttons["暂停"].tap()
        let mini = app.buttons["展开播放器，第一集"]
        XCTAssertTrue(mini.waitForExistence(timeout: 4))
        let start = mini.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.08, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -110)))
        let toggle = app.buttons["fullPlaybackToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        XCTAssertEqual(toggle.label, "播放")
        app.buttons["收起播放器"].tap()
        XCTAssertTrue(mini.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["播放"].isHittable)
    }

    @MainActor
    func testFullPlayerControls() throws {
        continueAfterFailure = false
        let title = "走过海岸线，听一场冬日的雨，和久别的朋友重回故乡，在熟悉的小巷里寻找记忆中的书店与老唱片，聊聊这些年错过的风景"
        let feed = UUID().uuidString
        let catalog = Data("""
          {"feeds":[{"id":"\(feed)","title":"海边散步","episodes":[
            {"g":"rain","t":"\(title)","d":600,"p":3000,"u":"sample.wav"}]}]}
          """.utf8)
        let listener = try server(catalog: catalog, seconds: 600)
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "YES",
                               "-podcast.native.mixWithMusic", "YES"]
        launchPodcasts(app)
        let row = app.buttons["episode.\(feed)/rain"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let ready = NSPredicate(format: "label CONTAINS '已下载'")
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: row)], timeout: 20)
        row.tap()
        let open = app.buttons["展开播放器，" + title]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        let navigationTop = app.navigationBars.firstMatch.frame.minY
        open.tap()
        let speed = app.buttons["播放倍速"]
        XCTAssertTrue(speed.waitForExistence(timeout: 5))
        // 灵动岛机型的导航栏背景可向上延伸约 6 点。
        XCTAssertEqual(app.buttons["收起播放器"].frame.minY, navigationTop, accuracy: 8,
                       "全屏播放器顶部应紧接状态栏，不留表单间隙")
        XCTAssertTrue(speed.isHittable)
        XCTAssertTrue(app.buttons["播放队列"].isHittable)
        XCTAssertEqual(app.buttons["fullPlaybackToggle"].label, "暂停")
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "FullPlayer"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let heading = app.staticTexts[title].firstMatch
        let compactHeight = heading.frame.height
        let buttonY = app.buttons["fullPlaybackToggle"].frame.midY
        heading.tap()
        XCTAssertGreaterThan(heading.frame.height, compactHeight)
        XCTAssertEqual(app.buttons["fullPlaybackToggle"].frame.midY, buttonY, accuracy: 1)
        XCTAssertTrue(speed.isHittable)
        let expanded = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        expanded.name = "ExpandedTitle"
        expanded.lifetime = .keepAlways
        add(expanded)
        heading.tap()
        XCTAssertFalse(app.buttons["收藏"].exists)
        XCTAssertFalse(app.staticTexts["本地播放"].exists)
        app.buttons["更多操作"].tap()
        app.buttons["收藏"].tap()
        app.buttons["fullPlaybackToggle"].tap()
        app.buttons["更多操作"].tap()
        app.buttons["取消收藏"].tap()
        app.buttons["更多操作"].tap()
        app.buttons["添加到播放列表"].tap()
        XCTAssertTrue(app.navigationBars["添加到播放列表"].waitForExistence(timeout: 4))
        app.buttons["取消"].tap()
        let timeline = app.descendants(matching: .any)["播放进度"].firstMatch
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        XCTAssertFalse(app.sliders["播放进度"].exists)
        let pausedAt = try XCTUnwrap(timeline.value as? String)
        let bar = timeline.frame
        XCTAssertGreaterThan(bar.width, 100)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: bar.minX + 16, dy: bar.midY))
        let end = origin.withOffset(CGVector(dx: bar.midX, dy: bar.midY))
        start.press(forDuration: 0.1, thenDragTo: end)
        end.tap()
        XCTAssertEqual(timeline.value as? String, pausedAt)
        let volume = app.sliders["播客音量"]
        volume.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        XCTAssertNotEqual(volume.value as? String, "100%")
        app.buttons["重设播客音量为 100%"].tap()
        XCTAssertEqual(volume.value as? String, "100%")
        XCTAssertTrue(app.buttons["重设播客音量为 100%"].waitForNonExistence(timeout: 2))
        speed.tap()
        app.buttons["1.5×"].tap()
        XCTAssertEqual(speed.value as? String, "1.5×")
        speed.tap()
        app.buttons["2×"].tap()
        let artwork = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        // 慢拖过半屏再停住，松手仍应收起全屏播放器。
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88))
        artwork.press(forDuration: 0.1, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 2)
        XCTAssertTrue(speed.waitForNonExistence(timeout: 4))
        open.tap()
        XCTAssertTrue(speed.waitForExistence(timeout: 5))
        // 小屏全屏模式下从按钮下半部起拖，避开顶部的系统通知中心手势。
        let grabber = app.buttons["收起播放器"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        grabber.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)),
                      withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(speed.waitForNonExistence(timeout: 4))
        XCTAssertTrue(open.isHittable)
        open.tap()
        let close = app.buttons["收起播放器"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(close.frame.height, 50)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 4))
        removeDownload(row, in: app)
    }

    @MainActor
    func testPausedCompletionAndPlaybackQueue() throws {
        let (app, rows) = try launchSeries(downloads: 3)
        let third = app.buttons[rows[2].identifier.replacingOccurrences(of: "episode.", with: "upcoming.")]
        rows[0].tap()
        let expand = app.buttons["展开播放器，第一集"]
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        expand.tap()
        let toggle = app.buttons["fullPlaybackToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        let queue = app.buttons["播放队列"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "PlayerWithQueue"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["更多操作"].tap()
        app.buttons["标为已完播"].tap()
        XCTAssertTrue(app.staticTexts["第二集"].waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "播放")
        if !queue.isHittable { app.swipeUp() }
        queue.tap()
        XCTAssertTrue(third.waitForExistence(timeout: 5))
        third.tap()
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        XCTAssertEqual(queue.value as? String, "本集播完后停止")
        XCTAssertEqual(toggle.label, "暂停")
        app.buttons["收起播放器"].tap()
        let last = app.buttons["展开播放器，第三集"]
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        last.tap()
        let forward = app.buttons["前进 30 秒"]
        XCTAssertTrue(forward.waitForExistence(timeout: 5))
        forward.tap()
        forward.tap()
        XCTAssertTrue(toggle.waitForNonExistence(timeout: 5))
        XCTAssertFalse(last.exists)
        for row in rows {
            removeDownload(row, in: app)
        }
    }

    @MainActor
    func testPlayerArtworkAspectRatio() throws {
        continueAfterFailure = false
        for wide in [true, false] {
            let size = wide ? CGSize(width: 240, height: 120) : CGSize(width: 120, height: 240)
            // 两端各留一条红带。方形裁切会丢掉它们，拉伸则会改变两条色带的外接矩形比例。
            let cover = UIGraphicsImageRenderer(size: size).pngData { context in
                let rect = CGRect(origin: .zero, size: size)
                UIColor.red.setFill()
                context.fill(rect)
                UIColor.white.setFill()
                context.fill(rect.insetBy(dx: wide ? 40 : 0, dy: wide ? 0 : 40))
            }
            let feed = UUID().uuidString
            let catalog = Data("""
                {"feeds":[{"id":"\(feed)","title":"测试节目","episodes":[
                  {"g":"sample","t":"比例测试","i":"cover.png","d":60,"p":2000,"u":"sample.wav"}]}]}
                """.utf8)
            let listener = try server(catalog: catalog, cover: cover)
            defer { listener.cancel() }
            let app = XCUIApplication()
            app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
            app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
            launchPodcasts(app)
            defer { app.terminate() }
            let row = app.buttons["episode.\(feed)/sample"]
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.tap()
            app.buttons["暂停"].tap()
            app.buttons["展开播放器，比例测试"].tap()
            XCTAssertTrue(app.buttons["fullPlaybackToggle"].waitForExistence(timeout: 5))
            let shot = XCUIScreen.main.screenshot()
            let capture = XCTAttachment(screenshot: shot)
            capture.name = wide ? "WideCover" : "TallCover"
            capture.lifetime = .keepAlways
            add(capture)

            // 缩小截图，忽略较暗的模糊背景，只测量原图中明亮的红色区域。
            let source = try XCTUnwrap(shot.image.cgImage)
            let w = 240, h = source.height * w / source.width
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var bounds = CGRect.null
            for i in 0..<(w * h) where bytes[i * 4] > 200 && bytes[i * 4 + 1] < 80 && bytes[i * 4 + 2] < 80 {
                bounds = bounds.union(CGRect(x: i % w, y: i / w, width: 1, height: 1))
            }
            XCTAssertGreaterThan(min(bounds.width, bounds.height), 30)
            XCTAssertEqual(bounds.width / bounds.height, size.width / size.height, accuracy: 0.05)
        }
    }

    @MainActor
    func testLongQueueScrollsUnderHeading() throws {
        continueAfterFailure = false
        let prefix = UUID().uuidString
        // 在浅色外观下用白底封面检查状态栏对比度和吸顶前后的背景。
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 240)).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 240, height: 240))
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 86, width: 240, height: 154))
        }
        let names = ["海边散步", "周末书房", "远方来信", "落日飞车", "城市漫游", "深夜电台",
                     "公园一角", "明日清晨", "设计之外", "奇妙故事", "数字生活", "昨日电影"]
        let feeds = names.enumerated().map { i, name in
            """
            {"id":"\(prefix)\(i)","title":"\(name)","episodes":[
              {"g":"sample","t":"第 \(i + 1) 集 \(name)","i":"\(i == 0 ? "cover.png" : "")","d":60,"p":\(1_797_599_000_000 - i * 3600000),"u":"sample.wav"}]}
            """
        }
        let listener = try server(catalog: Data("{\"feeds\":[\(feeds.joined(separator: ","))]}".utf8), cover: cover)
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-downloadLatest", "NO", "-oldestFirst", "NO", "-appearance", "light"]
        launchPodcasts(app)
        let first = app.buttons["episode.\(prefix)0/sample"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()
        app.buttons["暂停"].tap()
        app.buttons["展开播放器，第 1 集 海边散步"].tap()
        let playback = app.buttons["fullPlaybackToggle"]
        XCTAssertTrue(playback.waitForExistence(timeout: 5))
        let y = playback.frame.midY
        @discardableResult
        func capture(_ name: String) -> UIImage {
            let screenshot = XCUIScreen.main.screenshot()
            let shot = XCTAttachment(screenshot: screenshot)
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
            return screenshot.image
        }
        capture("Player")
        app.buttons["播放队列"].tap()
        let heading = app.staticTexts["接下来播放"]
        XCTAssertTrue(heading.waitForExistence(timeout: 4))
        let original = heading.frame.minY
        let initial = capture("QueueStart")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.55))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.28))
        let second = app.buttons["upcoming.\(prefix)1/sample"]
        let firstY = second.frame.minY
        let grabber = app.buttons["收起播放器"]
        let restingFrame = grabber.frame
        let handle = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func pullAndRelease() {
            let distance: CGFloat = 80
            handle.press(forDuration: 0.1, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: distance)),
                         withVelocity: .slow, thenHoldForDuration: 0.65)
            XCTAssertTrue(grabber.wait(for: \.frame, toEqual: restingFrame, timeout: 2))
        }
        pullAndRelease()
        XCTAssertEqual(heading.frame.minY, original, accuracy: 1)
        XCTAssertEqual(second.frame.minY, firstY, accuracy: 1)
        let smallDrag = start.withOffset(CGVector(dx: 0, dy: -48))
        start.press(forDuration: 0.05, thenDragTo: smallDrag, withVelocity: .slow, thenHoldForDuration: 0.3)
        let shift = original - heading.frame.minY
        XCTAssertGreaterThan(shift, 10)
        XCTAssertEqual(shift, firstY - second.frame.minY, accuracy: 2)
        capture("QueuePartial")
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        let scrolled = capture("QueueScrolled")
        XCTAssertLessThan(heading.frame.minY, original - 55)
        let pinnedY = heading.frame.minY
        pullAndRelease()
        XCTAssertEqual(heading.frame.minY, pinnedY, accuracy: 1)
        // 在相同屏幕坐标比较标题边缘，避开封面、文字和滚动条。
        let center = heading.frame.midY
        let width = app.frame.width
        func margin(_ image: UIImage) throws -> [UInt8] {
            let source = try XCTUnwrap(image.cgImage)
            let scale = CGFloat(source.width) / width
            let strip = CGRect(x: 8 * scale, y: (center - 22) * scale, width: 1, height: 44 * scale).integral
            let pixels = try XCTUnwrap(source.cropping(to: strip))
            var bytes = [UInt8](repeating: 0, count: pixels.height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: pixels.height,
                    bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(pixels, in: CGRect(x: 0, y: 0, width: 1, height: pixels.height))
            }
            return bytes
        }
        let changes = try zip(margin(initial), margin(scrolled)).map { abs(Int($0) - Int($1)) }
        XCTAssertLessThanOrEqual(try XCTUnwrap(changes.max()), 3, "接下来播放吸顶时应保留播放器原背景")
        XCTAssertEqual(playback.frame.midY, y, accuracy: 1)
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        capture("QueueEnd")
        XCTAssertEqual(heading.frame.minY, pinnedY, accuracy: 1)
        XCTAssertTrue(app.buttons["upcoming.\(prefix)11/sample"].isHittable)
        XCTAssertTrue(app.buttons["队列选项"].isHittable)
        app.buttons["播放队列"].tap()
        XCTAssertTrue(heading.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["第 1 集 海边散步"].exists)
        app.buttons["播放队列"].tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 3))
        XCTAssertEqual(heading.frame.minY, original, accuracy: 1)
        let expand = app.buttons["展开播放器，第 1 集 海边散步"]
        let coverButton = app.buttons["显示大封面"]
        let title = app.staticTexts["第 1 集 海边散步"].firstMatch
        func centerPoint(_ element: XCUIElement) -> XCUICoordinate {
            XCTAssertTrue(element.waitForExistence(timeout: 3))
            let frame = element.frame
            XCTAssertLessThan(frame.midY, original)
            return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY))
        }
        func dismissFromQueue(_ element: XCUIElement) {
            let point = centerPoint(element)
            let end = point.withOffset(CGVector(dx: 0, dy: app.frame.height * 0.55))
            point.press(forDuration: 0.1, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
            XCTAssertTrue(playback.waitForNonExistence(timeout: 3))
            XCTAssertTrue(expand.waitForExistence(timeout: 3))
        }
        dismissFromQueue(coverButton)
        expand.tap()
        XCTAssertTrue(playback.waitForExistence(timeout: 3))
        app.buttons["播放队列"].tap()
        centerPoint(coverButton).tap()
        XCTAssertTrue(heading.waitForNonExistence(timeout: 3))
        app.buttons["播放队列"].tap()
        centerPoint(title).tap()
        XCTAssertTrue(heading.waitForNonExistence(timeout: 3))
        app.buttons["播放队列"].tap()
        dismissFromQueue(title)
        capture("After")
    }

    @MainActor
    func testQueueEditingRemovalAndClear() throws {
        let (app, rows) = try launchSeries(downloads: 3)
        let addSecond = app.buttons[rows[1].identifier.replacingOccurrences(of: "episode.", with: "enqueue.")]
        let second = app.buttons[rows[1].identifier.replacingOccurrences(of: "episode.", with: "upcoming.")]
        let third = app.buttons[rows[2].identifier.replacingOccurrences(of: "episode.", with: "upcoming.")]
        rows[0].tap()
        let expand = app.buttons["展开播放器，第一集"]
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        app.buttons["暂停"].tap()
        XCTAssertTrue(app.buttons["播放"].waitForExistence(timeout: 3))
        expand.tap()
        let queue = app.buttons["播放队列"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        if !queue.isHittable { app.swipeUp() }
        let playback = app.buttons["fullPlaybackToggle"]
        let playbackY = playback.frame.midY
        XCTAssertEqual(playback.label, "播放")
        queue.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertTrue(third.exists)
        XCTAssertTrue(playback.isHittable)
        XCTAssertEqual(playbackY, playback.frame.midY, accuracy: 1)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "InlineQueue"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let options = app.buttons["队列选项"]
        let heading = app.staticTexts["接下来播放"]
        let headingY = heading.frame.minY
        XCTAssertFalse(app.buttons["添加单集"].exists)
        let automatic = app.buttons["自动连播"]
        options.tap()
        automatic.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 3))
        XCTAssertFalse(third.exists)
        options.tap()
        app.buttons["添加单集"].tap()
        XCTAssertTrue(addSecond.waitForExistence(timeout: 3))
        addSecond.tap()
        app.navigationBars.buttons["完成"].tap()
        XCTAssertTrue(second.waitForExistence(timeout: 3))
        XCTAssertFalse(third.exists)
        XCTAssertEqual(heading.frame.minY, headingY, accuracy: 1)
        options.tap()
        automatic.tap()
        XCTAssertTrue(third.waitForExistence(timeout: 3))
        options.tap()
        automatic.tap()
        XCTAssertTrue(third.waitForNonExistence(timeout: 3))
        XCTAssertTrue(second.exists)
        options.tap()
        automatic.tap()
        XCTAssertTrue(third.waitForExistence(timeout: 3))
        XCTAssertTrue(second.waitForExistence(timeout: 3))
        let sort = app.buttons["排序"]
        let done = app.buttons["完成"]
        options.tap()
        sort.tap()
        XCTAssertTrue(sort.waitForNonExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(options.waitForExistence(timeout: 3))
        second.swipeLeft()
        // 系统支持整行左滑直接移除，短滑则需要点按按钮。
        if app.buttons["移除"].exists { app.buttons["移除"].tap() }
        XCTAssertTrue(second.waitForNonExistence(timeout: 5))
        XCTAssertTrue(third.exists)
        XCTAssertEqual(playback.label, "播放", "左滑移除不能开始播放")
        options.tap()
        app.buttons["清空"].tap()
        app.buttons["清空队列"].tap()
        XCTAssertTrue(app.staticTexts["队列已空"].waitForExistence(timeout: 5))
        XCTAssertFalse(third.exists)
        queue.tap()
        XCTAssertTrue(app.staticTexts["队列已空"].waitForNonExistence(timeout: 3))
        XCTAssertEqual(queue.value as? String, "本集播完后停止")
        app.buttons["收起播放器"].tap()
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["下一集"].isEnabled)
        for row in rows {
            XCTAssertTrue(row.label.contains("已下载"))
            removeDownload(row, in: app)
        }
    }

    @MainActor
    func testPlayNextPrecedesAppendedEpisode() throws {
        let (app, rows) = try launchSeries(downloads: 3)
        // 从列表末尾开始，排除默认连播恰好按目标顺序播放的情况。
        rows[2].tap()
        XCTAssertTrue(app.buttons["展开播放器，第三集"].waitForExistence(timeout: 5))
        rows[0].press(forDuration: 0.8)
        app.buttons["添加到队列末尾"].tap()
        rows[1].swipeRow(right: false)
        XCTAssertFalse(app.buttons["收藏"].exists)
        XCTAssertTrue(app.buttons["已听"].exists)
        app.buttons["下一个播放"].tap()
        XCTAssertTrue(app.buttons["展开播放器，第三集"].exists)
        let next = app.buttons["下一集"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        next.tap()
        XCTAssertTrue(app.buttons["展开播放器，第二集"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["暂停"].exists)
        next.tap()
        XCTAssertTrue(app.buttons["展开播放器，第一集"].waitForExistence(timeout: 5))
        app.buttons["暂停"].tap()
        for row in rows {
            removeDownload(row, in: app)
        }
    }

    @MainActor
    func testSwipeCompletesShowAndKeepsDownload() throws {
        let (app, rows) = try launchSeries(downloads: 1)
        rows[0].swipeRow(right: true, full: true)
        XCTAssertFalse(app.buttons["移除下载"].exists)
        XCTAssertTrue(app.buttons["全部标为已完播"].waitForExistence(timeout: 4))
        app.buttons["全部标为已完播"].tap()
        let undo = app.buttons["撤销"]
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        XCTAssertTrue(rows.allSatisfy { $0.label.contains("已完播") })
        undo.tap()
        XCTAssertTrue(rows.allSatisfy { !$0.label.contains("已完播") })
        XCTAssertTrue(rows[0].label.contains("已下载"))
        removeDownload(rows[0], in: app)
    }

    @MainActor
    func testSwipeButtonsReachListEdges() throws {
        let (app, rows) = try launchSeries()
        let row = rows[1]
        for right in [true, false] {
            row.swipeRow(right: right)
            let outer = app.buttons[right ? "全部已听" : "已听"]
            XCTAssertTrue(outer.waitForExistence(timeout: 3))
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = right ? "LeadingActions" : "TrailingActions"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertEqual(right ? outer.frame.minX : outer.frame.maxX,
                           right ? app.frame.minX : app.frame.maxX, accuracy: 1)
            app.tabBars.buttons["阅读"].tap()
            app.tabBars.buttons["播客"].tap()
            XCTAssertTrue(outer.waitForNonExistence(timeout: 3))
            XCTAssertEqual(row.frame.minX, app.frame.minX, accuracy: 1)
        }
    }

    @MainActor
    func testPodcastSwipeSettingsAllowMatchingSides() throws {
        let (app, rows) = try launchSeries()
        func openSettings() {
            app.navigationBars.buttons["筛选与设置"].tap()
            app.buttons["设置"].tap()
            app.buttons["播客滑动操作"].tap()
            XCTAssertTrue(app.navigationBars["播客滑动操作"].waitForExistence(timeout: 5))
        }
        func goBack() {
            app.navigationBars["播客滑动操作"].buttons.firstMatch.tap()
            app.navigationBars["设置"].buttons.firstMatch.tap()
        }
        openSettings()
        app.buttons["swipe.left.0"].tap()
        app.buttons["已听"].tap()
        app.buttons["swipe.left.1"].tap()
        app.buttons["下一个播放"].tap()
        app.buttons["swipe.right.2"].tap()
        app.buttons["置顶"].tap()
        let color = app.buttons["swipe.left.0.color"]
        color.tap()
        app.buttons["靛蓝色"].tap()
        XCTAssertEqual(color.value as? String, "靛蓝色")
        XCTAssertEqual(app.buttons["swipe.right.0.color"].value as? String, "默认颜色")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "PodcastSwipeSettings"
        shot.lifetime = .keepAlways
        add(shot)
        goBack()
        rows[0].swipeRow(right: true)
        for name in ["已听", "下一个播放", "置顶"] { XCTAssertTrue(app.buttons[name].exists, name) }
        XCTAssertFalse(app.buttons["全部已听"].exists)
        let buttons = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        buttons.name = "PodcastSwipeMarks"
        buttons.lifetime = .keepAlways
        add(buttons)
        app.terminate()
        launchPodcasts(app)
        XCTAssertTrue(rows[0].waitForExistence(timeout: 10))
        rows[0].swipeRow(right: false, full: true)
        XCTAssertTrue(rows[0].waitForNonExistence(timeout: 4))
        XCTAssertTrue(rows[1].exists)
        openSettings()
        XCTAssertEqual(color.value as? String, "靛蓝色")
        app.buttons["恢复默认"].tap()
        XCTAssertEqual(color.value as? String, "默认颜色")
        goBack()
        rows[1].swipeRow(right: true)
        XCTAssertTrue(app.buttons["全部已听"].exists)
        XCTAssertTrue(app.buttons["下载"].exists)
        XCTAssertTrue(app.buttons["置顶"].exists)
    }

    @MainActor
    func testLongPressCompletesOnlyOneShow() throws {
        continueAfterFailure = false
        let feed = UUID().uuidString
        let other = UUID().uuidString
        let catalog = Data("""
          {"feeds":[
            {"id":"\(feed)","title":"海岸电台","episodes":[
              {"g":"1","t":"灯塔","d":60,"p":3000,"u":"sample.wav"},
              {"g":"2","t":"沙滩","d":60,"p":2000,"u":"sample.wav"}]},
            {"id":"\(other)","title":"城市电台","episodes":[
              {"g":"1","t":"街道","d":60,"p":1000,"u":"sample.wav"}]}]}
          """.utf8)
        let listener = try server(catalog: catalog)
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-downloadLatest", "NO", "-hideFinished", "YES"]
        launchPodcasts(app)
        let first = app.buttons["episode.\(feed)/1"]
        let second = app.buttons["episode.\(feed)/2"]
        let untouched = app.buttons["episode.\(other)/1"]
        let undo = app.buttons["撤销"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        first.press(forDuration: 0.8)
        app.buttons["将「海岸电台」全部标为已完播"].tap()
        app.buttons["全部标为已完播"].tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        XCTAssertFalse(first.exists)
        XCTAssertFalse(second.exists)
        XCTAssertTrue(untouched.exists)
        undo.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        XCTAssertTrue(second.exists)

        app.tabBars.buttons["资料库"].tap()
        app.buttons["节目"].tap()
        let show = app.buttons.matching(NSPredicate(format: "label CONTAINS '海岸电台'")).firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 4))
        show.press(forDuration: 0.8)
        app.buttons["全部标为已完播"].tap()
        app.buttons["全部标为已完播"].tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        app.terminate()
        launchPodcasts(app)
        XCTAssertTrue(untouched.waitForExistence(timeout: 15))
        XCTAssertFalse(first.exists)
        XCTAssertFalse(second.exists)
        XCTAssertFalse(undo.exists)
    }

    @MainActor
    func testBatchCompletionUndoAndExpiry() throws {
        let (app, rows) = try launchSeries()
        app.tabBars.buttons["资料库"].tap()
        app.buttons["节目"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS '连播测试'")).firstMatch.tap()
        let undo = app.buttons["撤销"]
        func markAllDone() {
            XCTAssertTrue(rows[0].waitForExistence(timeout: 5))
            app.navigationBars.buttons["筛选和排序"].tap()
            app.buttons["全部标为已完播"].tap()
            app.buttons["全部标为已完播"].tap()
            XCTAssertTrue(undo.waitForExistence(timeout: 3))
            XCTAssertFalse(rows[0].exists)
        }
        markAllDone()
        undo.tap()
        XCTAssertTrue(undo.waitForNonExistence(timeout: 3))
        for row in rows { XCTAssertTrue(row.exists) }
        markAllDone()
        XCTAssertTrue(undo.waitForNonExistence(timeout: 10))
        XCTAssertFalse(rows[0].exists)
        app.tabBars.buttons["播客"].tap()
        XCTAssertFalse(undo.exists)
    }

    @MainActor
    func testIncompleteRangeRetriesAndCompleteRangeDownloads() throws {
        let retry = expectation(description: "不完整的 206 自动重试")
        let (app, rows) = try launchSeries(downloads: 1, rangeRetry: retry)
        XCTAssertTrue(rows[0].label.contains("已下载"))
        removeDownload(rows[0], in: app)
    }

    @MainActor
    func testTemporaryDownloadFailureRecoversAutomatically() throws {
        let failure = expectation(description: "首次下载返回 503")
        let (app, rows) = try launchSeries(downloads: 1, unavailableOnce: failure)
        XCTAssertFalse(rows[0].label.contains("失败"))
        rows[0].press(forDuration: 0.8)
        XCTAssertFalse(app.buttons["重新下载"].exists)
        app.buttons["移除下载"].tap()
    }

    @MainActor
    func testPlayingAnotherEpisodeDoesNotRedownloadManualRemoval() throws {
        let (app, rows) = try launchSeries(downloads: 1, automatic: true)
        removeDownload(rows[0], in: app)
        rows[1].tap()
        XCTAssertTrue(app.buttons["展开播放器，第二集"].waitForExistence(timeout: 5))
        let downloaded = NSPredicate(format: "label CONTAINS '已下载'")
        wait(for: [XCTNSPredicateExpectation(predicate: downloaded, object: rows[1])], timeout: 12)
        rows[0].tap()
        XCTAssertTrue(app.buttons["展开播放器，第一集"].waitForExistence(timeout: 5))
        let repeated = XCTNSPredicateExpectation(predicate: downloaded, object: rows[0])
        repeated.isInverted = true
        wait(for: [repeated], timeout: 3)
        app.buttons["暂停"].tap()
        removeDownload(rows[1], in: app)
    }

    @MainActor
    func testManagementSubmissionRefreshesAfterQuickBack() throws {
        continueAfterFailure = false
        let id = UUID().uuidString
        func catalog(_ name: String) -> Data {
            Data("""
            {"feeds":[{"id":"\(id)","title":"管理测试","episodes":[{"g":"\(name)","t":"\(name)","u":"sample.wav"}]}]}
            """.utf8)
        }
        let listener = try server(catalog: catalog("旧单集"), managedCatalog: catalog("新单集"))
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
        launchPodcasts(app)
        XCTAssertTrue(app.buttons["episode.\(id)/旧单集"].waitForExistence(timeout: 10))
        app.navigationBars.buttons["筛选与设置"].tap()
        unifiedSettingsButton(app).tap()
        let bar = app.navigationBars["设置"]
        XCTAssertTrue(bar.waitForExistence(timeout: 4))
        let refresh = app.buttons["抓取全部订阅"]
        for _ in 0..<5 {
            if refresh.isHittable { break }
            app.swipeUp()
        }
        refresh.tap()
        app.buttons["确认"].tap()
        bar.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["episode.\(id)/新单集"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["episode.\(id)/旧单集"].exists)
    }
    #endif

    @MainActor
    func testLibraryAndSearch() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let listener = try server(title: "测试单集")
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
        launchPodcasts(app)
        app.tabBars.buttons["资料库"].tap()
        XCTAssertTrue(app.buttons["reader.all"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["reader.starred"].exists)
        XCTAssertTrue(app.buttons["reader.sources"].exists)
        XCTAssertTrue(app.buttons["节目"].exists)
        XCTAssertFalse(app.buttons["library.reader"].exists)
        let integrated = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        integrated.name = "IntegratedLibraryPodcasts"
        integrated.lifetime = .keepAlways
        add(integrated)
        app.navigationBars.buttons["资料库选项与设置"].tap()
        XCTAssertTrue(app.buttons["自动下载最新单集"].waitForExistence(timeout: 4))
        let menu = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        menu.name = "LibraryMenu"
        menu.lifetime = .keepAlways
        add(menu)
        unifiedSettingsButton(app).tap()
        let managementBar = app.navigationBars["设置"]
        XCTAssertTrue(managementBar.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["自动下载最新单集"].firstMatch.waitForExistence(timeout: 4))
        let settings = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        settings.name = "Settings"
        settings.lifetime = .keepAlways
        add(settings)
        let presets = app.textFields["自定义播放倍速"]
        XCTAssertFalse(presets.exists)
        app.buttons["倍速预设"].firstMatch.tap()
        XCTAssertTrue(presets.waitForExistence(timeout: 3))
        managementBar.buttons.firstMatch.tap()
        let sort = app.buttons.matching(NSPredicate(format: "label IN %@", ["最早更新", "最近更新"])).firstMatch
        for _ in 0..<3 {
            if sort.exists && sort.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(sort.isHittable)
        let oldest = app.buttons["最早更新"].exists
        app.buttons[oldest ? "最早更新" : "最近更新"].tap()
        XCTAssertTrue(app.buttons[oldest ? "最近更新" : "最早更新"].exists)
        XCTAssertFalse(app.tabBars.buttons["搜索"].exists)
        app.buttons["已下载"].tap()
        app.navigationBars.buttons["下载管理"].tap()
        app.buttons["下载设置"].tap()
        XCTAssertTrue(managementBar.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["同时播放"].firstMatch.isHittable)
        let refresh = app.buttons["抓取全部订阅"]
        for _ in 0..<3 {
            if refresh.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(refresh.isHittable)
        let dashboard = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        dashboard.name = "Dashboard"
        dashboard.lifetime = .keepAlways
        add(dashboard)
        managementBar.buttons.firstMatch.tap()
        let downloadsBar = app.navigationBars["已下载"]
        XCTAssertTrue(downloadsBar.waitForExistence(timeout: 5))
        downloadsBar.buttons.firstMatch.tap()
        let search = librarySearch(app)
        search.tap()
        search.typeText("测试\n")
        XCTAssertTrue(app.buttons["episode.test/测试单集"].waitForExistence(timeout: 5))
        #endif
    }

    @MainActor
    func testLatestDownload() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("使用模拟器的本地测试服务")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        // 上次执行结束时已关闭自动下载并手动移除两集。每次从相同的设置和独立订阅开始。
        let feed = UUID().uuidString
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-downloadLatest", "YES", "-automaticDownload", "NO", "-latestCount", "1"]
        let title = "最新单集" + String(UUID().uuidString.prefix(5))
        let listener = try server(title: title, feed: feed)
        defer { listener.cancel() }
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        launchPodcasts(app)
        let first = app.buttons["episode.\(feed)/\(title)"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let ready = NSPredicate(format: "label CONTAINS '已下载'")
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: first)], timeout: 20)
        let previous = app.buttons["episode.\(feed)/previous"]
        XCTAssertFalse(previous.label.contains("下载"))
        first.press(forDuration: 0.8)
        let remove = app.buttons["移除下载"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        let menu = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        menu.name = "RemoveDownloadMenu"
        menu.lifetime = .keepAlways
        add(menu)
        remove.tap()
        func openSettings() {
            XCTAssertFalse(app.navigationBars.buttons["设置"].exists)
            app.navigationBars.buttons["筛选与设置"].tap()
            app.buttons["设置"].tap()
            XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        }
        openSettings()
        let toggle = app.switches["自动下载最新单集"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        let automatic = app.switches["播放时自动下载"].firstMatch
        if !automatic.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertEqual(automatic.value as? String, "0")
        let options = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        options.name = "DownloadSettings"
        options.lifetime = .keepAlways
        add(options)
        app.buttons["latestCount"].firstMatch.tap()
        app.buttons["最新 2 集"].firstMatch.tap()
        app.navigationBars["设置"].buttons.firstMatch.tap()
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: previous)], timeout: 20)
        XCTAssertFalse(app.buttons["episode.\(feed)/bad"].label.contains("下载"))
        app.terminate()
        app.launchArguments.removeLast(2) // 重启读取刚设置的最新 2 集
        launchPodcasts(app)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let repeated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '下载'"), object: first)
        repeated.isInverted = true
        wait(for: [repeated], timeout: 3)
        app.terminate()

        let next = title + "更新"
        let updated = try server(title: next, feed: feed)
        defer { updated.cancel() }
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(updated.port))/"
        launchPodcasts(app)
        let second = app.buttons["episode.\(feed)/\(next)"]
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: second)], timeout: 20)
        openSettings()
        XCTAssertEqual(toggle.value as? String, "1")
        if !toggle.isHittable { app.swipeUp(velocity: .slow) }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
        app.navigationBars["设置"].buttons.firstMatch.tap()
        removeDownload(second, in: app)
        removeDownload(previous, in: app)
        app.terminate()
        #endif
    }

    @MainActor
    func testOfflineRelaunch() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("使用模拟器的本地测试服务")
        #else
        continueAfterFailure = false
        let title = "离线测试" + String(UUID().uuidString.prefix(5))
        let listener = try server(title: title)
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
        app.launch()
        let tabs = app.tabBars.buttons
        XCTAssertTrue(tabs["阅读"].waitForExistence(timeout: 10))
        XCTAssertEqual(tabs.count, 4)
        XCTAssertEqual(tabs.element(boundBy: 0).label, "阅读")
        XCTAssertTrue(tabs["阅读"].isSelected)
        XCTAssertFalse(tabs["首页"].exists)
        XCTAssertFalse(tabs["浏览"].exists)
        tabs["播客"].tap()
        XCTAssertTrue(tabs["播客"].isSelected)
        let row = app.buttons["episode.test/\(title)"]
        let invalid = app.buttons["episode.test/bad"]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertTrue(row.label.contains("1 分钟"))
        XCTAssertFalse(app.buttons["下载单集"].exists)
        XCTAssertEqual(app.searchFields.count, 0)
        XCTAssertFalse(app.searchFields["搜索资料库"].exists)
        XCTAssertFalse(app.staticTexts["最新单集"].exists)
        XCTAssertFalse(app.navigationBars["现在收听"].exists)
        row.swipeRow(right: true)
        app.buttons["下载"].tap()
        let downloaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '已下载'"), object: row)
        wait(for: [downloaded], timeout: 20)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "HomeDownloaded"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        invalid.swipeRow(right: true)
        app.buttons["下载"].tap()
        let failed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '下载失败'"), object: invalid)
        wait(for: [failed], timeout: 15)
        invalid.swipeRow(right: true)
        XCTAssertTrue(app.buttons["重试"].exists)
        invalid.tap()
        invalid.press(forDuration: 0.8)
        app.buttons["移除任务"].tap()
        row.swipeRow(right: true)
        app.buttons["置顶"].tap()
        let toggle = app.navigationBars.buttons["togglePins"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "收起置顶")
        toggle.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(invalid.exists)
        XCTAssertEqual(toggle.label, "展开置顶")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '已收起'")).firstMatch.exists)
        toggle.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.terminate()
        listener.cancel()
        app.launch()
        XCTAssertTrue(tabs["阅读"].isSelected)
        app.tabBars.buttons["资料库"].tap()
        app.buttons["置顶"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.swipeRow(right: true)
        app.buttons["取消置顶"].tap()
        XCTAssertTrue(app.staticTexts["还没有置顶单集"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["已下载"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let expand = app.buttons["展开播放器，" + title]
        XCTAssertFalse(expand.exists)
        tabs["播客"].tap()
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        expand.tap()
        XCTAssertTrue(app.images["已下载"].waitForExistence(timeout: 5))
        let progress = app.descendants(matching: .any)["播放进度"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        let start = try XCTUnwrap(progress.value as? String)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", start), object: progress)
        wait(for: [moved], timeout: 8)
        app.buttons["fullPlaybackToggle"].tap()
        app.buttons["收起播放器"].tap()
        XCTAssertTrue(progress.waitForNonExistence(timeout: 4))
        tabs["资料库"].tap()
        row.swipeRow(right: true)
        app.buttons["移除下载"].tap()
        XCTAssertTrue(app.staticTexts["还没有下载"].waitForExistence(timeout: 5))
        #endif
    }
}

#if targetEnvironment(simulator)
extension OfflineTests {
    @MainActor
    private func assertFilesLocked(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["smb.unlock"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["smb.add"].exists)
        XCTAssertFalse(app.buttons["选取文件夹"].exists)
        XCTAssertFalse(app.textFields["smb.host"].exists)
    }

    @MainActor
    func testFileBrowserScrollIndicator() throws {
        continueAfterFailure = false
        let listener = try server(title: "浏览测试")
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchEnvironment["PODCAST_TEST_SMB_AUTH"] = "once"
        app.launchEnvironment["PODCAST_TEST_SMB_DIRECTORY"] = "1"
        for mode in ["列表", "方形", "原比例"] {
            app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-downloadLatest", "NO",
                                   "-smb.showAll", "YES", "-smb.newestFirst", "NO",
                                   "-smb.grid", mode == "列表" ? "NO" : "YES",
                                   "-smb.square", mode == "方形" ? "YES" : "NO"]
            app.launch()
            app.tabBars.buttons["文件"].tap()
            XCTAssertTrue(app.buttons["记录1.txt"].waitForExistence(timeout: 6))
            app.dragScrollIndicatorToBottom(title: "测试目录")
            let last = app.buttons["记录180.txt"]
            XCTAssertTrue(last.waitForExistence(timeout: 3) && last.isHittable, mode)

            // 末尾的文件计数也在滚动区域内。从滑块下端直接向上拖回首项。
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = app.frame.width - 5
            let bottom = app.tabBars.firstMatch.frame.minY
            let thumb = origin.withOffset(CGVector(dx: x, dy: bottom - 24))
            let top = origin.withOffset(CGVector(dx: x, dy: 64))
            thumb.press(forDuration: 0.05, thenDragTo: top, withVelocity: .fast, thenHoldForDuration: 0.2)
            let first = app.buttons["记录1.txt"]
            XCTAssertTrue(first.waitForExistence(timeout: 3) && first.isHittable, mode)
        }
    }

    @MainActor
    func testFileBrowserRequiresBiometrics() throws {
        // 临时模拟器没有录入生物识别信息。
        let (app, _) = try launchSeries()
        app.tabBars.buttons["文件"].tap()
        assertFilesLocked(app)
        app.buttons["smb.unlock"].tap()
        assertFilesLocked(app)
    }

    @MainActor
    func testFileBrowserLocksInBackground() throws {
        let (app, _) = try launchSeries(unlockFilesOnce: true)
        app.tabBars.buttons["文件"].tap()
        app.buttons["smb.add"].tap()
        XCTAssertTrue(app.textFields["smb.host"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        assertFilesLocked(app)
    }

    @MainActor
    func testFileBrowserLoginForm() throws {
        let (app, _) = try launchSeries(unlockFilesOnce: true)
        app.tabBars.buttons["文件"].tap()
        XCTAssertTrue(app.buttons["选取文件夹"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["smb.host"].exists)
        XCTAssertFalse(app.buttons["忘记连接"].exists)
        app.buttons["smb.add"].tap()
        XCTAssertTrue(app.textFields["smb.host"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["smb.share"].exists)
        let guest = app.switches["以访客身份连接"].firstMatch
        guest.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.5)).tap()
        XCTAssertTrue(app.secureTextFields.firstMatch.waitForNonExistence(timeout: 4))
        app.buttons["取消"].firstMatch.tap()
        app.tabBars.buttons["播客"].tap()
        XCTAssertTrue(app.navigationBars.buttons["筛选与设置"].waitForExistence(timeout: 4))
        app.tabBars.buttons["文件"].tap()
        assertFilesLocked(app)
    }
}
#endif
