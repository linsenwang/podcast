import SwiftUI
import XCTest
@testable import Podcast

final class ListRowsTests: XCTestCase {
    @MainActor
    func testFirstLayoutDoesNotBuildTheEntireTimeline() throws {
        struct Item: Identifiable { let id: Int }
        let items = (0..<1_000).map(Item.init)
        var built = Set<Int>()
        func row(_ item: Item) -> some View {
            built.insert(item.id)
            return Text(String(item.id)).frame(height: 80)
        }

        let list = List {
            ListRows(items: items[...], insets: TimelineLayout.insets, hideLastSeparator: true, row: row)
                .id("")
        }.modifier(TimelineList())
        let host = UIHostingController(rootView: list)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        host.view.frame = window.bounds
        window.addSubview(host.view)
        host.view.layoutIfNeeded()

        // 允许系统预取屏幕附近的行，但不能为计算列表长度构建全部内容。
        XCTAssertTrue(built.contains(0))
        XCTAssertLessThan(built.count, items.count / 2)
    }
}
