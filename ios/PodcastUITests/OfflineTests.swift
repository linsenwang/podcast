import XCTest
import Network

final class OfflineTests: XCTestCase {
    // 生成 60 秒单声道静音，避免测试依赖服务或播放真实声音。
    private var wave: Data {
        let size = 60 * 8000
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

    private func server(title: String) throws -> NWListener {
        let listener = try NWListener(using: .tcp)
        let ready = expectation(description: "HTTP server")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        let catalog = Data("""
          {"feeds":[{"id":"test","title":"测试节目","episodes":[
            {"g":"previous","t":"上一集","d":60,"p":1500,"u":"sample.wav"},
            {"g":"\(title)","t":"\(title)","d":60,"p":2000,"u":"sample.wav"},
            {"g":"bad","t":"无效文件","d":90,"p":1000,"u":"bad.mp3"}]}]}
          """.utf8)
        let audio = wave
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { request, _, _, _ in
                let line = String(decoding: request ?? Data(), as: UTF8.self)
                let sound = line.hasPrefix("GET /sample.wav ")
                let body = sound ? audio : (line.hasPrefix("GET /api/") ? catalog : Data("[]".utf8))
                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(sound ? "audio/wav" : "application/json")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        wait(for: [ready], timeout: 5)
        return listener
    }

    @MainActor
    func testLibraryAndSearch() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let listener = try server(title: "测试单集")
        defer { listener.cancel() }
        let app = XCUIApplication()
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-downloadLatest", "NO"]
        app.launch()
        app.navigationBars.buttons["显示已完播"].tap()
        app.navigationBars.buttons["隐藏已完播"].tap()
        app.tabBars.buttons["资料库"].tap()
        XCTAssertFalse(app.buttons["更多选项"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "设置").count, 1)
        app.buttons["设置"].tap()
        app.navigationBars.buttons["完成"].tap()
        app.buttons["最近更新"].tap()
        app.buttons["最早更新"].tap()
        XCTAssertTrue(app.buttons["最早更新"].exists)
        app.tabBars.buttons["搜索"].tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars.staticTexts["搜索"].exists)
        app.searchFields.firstMatch.tap()
        app.searchFields.firstMatch.typeText("测试")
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
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        let title = "最新单集" + String(UUID().uuidString.prefix(5))
        let listener = try server(title: title)
        defer { listener.cancel() }
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(listener.port))/"
        app.launch()
        let first = app.buttons["episode.test/\(title)"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let ready = NSPredicate(format: "label CONTAINS '已下载'")
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: first)], timeout: 20)
        let previous = app.buttons["episode.test/previous"]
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
        }
        openSettings()
        let toggle = app.switches["自动下载最新单集"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        app.swipeUp()
        XCTAssertEqual(app.switches["播放时自动下载"].firstMatch.value as? String, "0")
        let options = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        options.name = "DownloadSettings"
        options.lifetime = .keepAlways
        add(options)
        app.buttons["latestCount"].firstMatch.tap()
        app.buttons["最新 2 集"].firstMatch.tap()
        app.navigationBars.buttons["完成"].tap()
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: previous)], timeout: 20)
        XCTAssertFalse(app.buttons["episode.test/bad"].label.contains("下载"))
        app.terminate()
        app.launch()
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let repeated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '下载'"), object: first)
        repeated.isInverted = true
        wait(for: [repeated], timeout: 3)
        app.terminate()

        let next = title + "更新"
        let updated = try server(title: next)
        defer { updated.cancel() }
        app.launchEnvironment["PODCAST_TEST_SERVER"] = "http://127.0.0.1:\(try XCTUnwrap(updated.port))/"
        app.launch()
        let second = app.buttons["episode.test/\(next)"]
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: second)], timeout: 20)
        openSettings()
        XCTAssertEqual(toggle.value as? String, "1")
        if !toggle.isHittable { app.swipeUp() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
        app.navigationBars.buttons["完成"].tap()
        second.swipeRight()
        app.buttons["移除"].tap()
        previous.swipeRight()
        app.buttons["移除"].tap()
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
        XCTAssertTrue(app.tabBars.buttons["首页"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.tabBars.buttons.count, 3)
        XCTAssertTrue(app.tabBars.buttons["首页"].isSelected)
        XCTAssertFalse(app.tabBars.buttons["浏览"].exists)
        let row = app.buttons["episode.test/\(title)"]
        let invalid = app.buttons["episode.test/bad"]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertTrue(row.label.contains("1 分钟"))
        XCTAssertFalse(app.buttons["下载单集"].exists)
        XCTAssertEqual(app.searchFields.count, 0)
        XCTAssertFalse(app.staticTexts["最新单集"].exists)
        XCTAssertFalse(app.navigationBars["现在收听"].exists)
        row.swipeRight()
        app.buttons["下载"].tap()
        let downloaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '已下载'"), object: row)
        wait(for: [downloaded], timeout: 20)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "HomeDownloaded"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        invalid.swipeRight()
        app.buttons["下载"].tap()
        let failed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '下载失败'"), object: invalid)
        wait(for: [failed], timeout: 15)
        invalid.swipeRight()
        XCTAssertTrue(app.buttons["重试"].exists)
        app.buttons["移除"].tap()
        row.swipeRight()
        app.buttons["置顶"].tap()
        let toggle = app.navigationBars.buttons["togglePins"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "收起置顶")
        toggle.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(invalid.exists)
        XCTAssertEqual(toggle.label, "展开置顶")
        toggle.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.terminate()
        listener.cancel()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["首页"].isSelected)
        app.tabBars.buttons["资料库"].tap()
        app.buttons["置顶"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.swipeRight()
        app.buttons["取消置顶"].tap()
        XCTAssertTrue(app.staticTexts["还没有置顶单集"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["已下载"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let expand = app.buttons["展开播放器，" + title]
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        expand.tap()
        XCTAssertTrue(app.staticTexts["本地播放"].waitForExistence(timeout: 5))
        let progress = app.sliders["播放进度"]
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        let start = try XCTUnwrap(progress.value as? String)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", start), object: progress)
        wait(for: [moved], timeout: 8)
        app.buttons["fullPlaybackToggle"].tap()
        app.buttons["收起播放器"].tap()
        row.swipeRight()
        app.buttons["移除"].tap()
        XCTAssertTrue(app.staticTexts["还没有下载"].waitForExistence(timeout: 5))
        #endif
    }
}
