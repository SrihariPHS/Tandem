import XCTest
@testable import MotoMirrorCore

final class PhoneUseTests: XCTestCase {
    func testScreenParserPrefersOverride() {
        let output = """
        Physical size: 1080x2400
        Override size: 720x1600
        """
        let screen = PhoneScreenParser.parse(output)
        XCTAssertEqual(screen, PhoneScreen(width: 720, height: 1600))
        XCTAssertEqual(screen?.orientation, "portrait")
    }

    func testScreenParserFallsBackToPhysical() {
        let screen = PhoneScreenParser.parse("Physical size: 1080x2400")
        XCTAssertEqual(screen, PhoneScreen(width: 1080, height: 2400))
        XCTAssertEqual(screen?.orientation, "portrait")
        XCTAssertNil(PhoneScreenParser.parse("no size here"))
    }

    func testSnapshotDedupesAndNumbersInReadingOrder() {
        let hierarchy = UIHierarchy(elements: [
            UIElement(text: "Search", resourceID: "settings:id/search", className: "android.widget.EditText", bounds: UIBounds(x: 0, y: 300, width: 400, height: 100), clickable: true),
            UIElement(text: "Wi-Fi", resourceID: "settings:id/wifi", className: "android.widget.TextView", bounds: UIBounds(x: 0, y: 100, width: 400, height: 100)),
            UIElement(text: "Wi-Fi", resourceID: "settings:id/wifi", className: "android.widget.TextView", bounds: UIBounds(x: 0, y: 100, width: 400, height: 100)),
            UIElement(className: "android.widget.FrameLayout", bounds: UIBounds(x: 0, y: 0, width: 1080, height: 2400)),
            UIElement(text: "Back", className: "android.widget.ImageButton", bounds: UIBounds(x: 20, y: 100, width: 80, height: 80), clickable: true)
        ])
        let snapshot = PhoneSnapshotBuilder.build(
            hierarchy: hierarchy,
            screen: PhoneScreen(width: 1080, height: 2400)
        )
        XCTAssertEqual(snapshot.elementCount, 3)
        XCTAssertEqual(snapshot.items.map(\.label), ["Wi-Fi", "Back", "Search"])
        XCTAssertEqual(snapshot.items.map(\.index), [0, 1, 2])
        XCTAssertEqual(snapshot.items[2].role, "textfield")
        XCTAssertTrue(snapshot.render().contains("screen 1080x2400 portrait"))
        XCTAssertTrue(snapshot.render().contains("#0 [text] \"Wi-Fi\""))
    }

    func testSnapshotFiltersDisabledUnlabeledAndZeroBounds() {
        let hierarchy = UIHierarchy(elements: [
            UIElement(bounds: UIBounds(x: 0, y: 0, width: 0, height: 0), clickable: true),
            UIElement(bounds: UIBounds(x: 0, y: 0, width: 100, height: 100), enabled: false),
            UIElement(text: "OK", bounds: UIBounds(x: 0, y: 0, width: 100, height: 100), enabled: false)
        ])
        let snapshot = PhoneSnapshotBuilder.build(hierarchy: hierarchy, screen: nil)
        XCTAssertEqual(snapshot.items.map(\.label), ["OK"])
        XCTAssertTrue(snapshot.render().contains("disabled"))
    }

    func testRoleMapping() {
        XCTAssertEqual(PhoneSnapshotBuilder.role(for: "android.widget.Button"), "button")
        XCTAssertEqual(PhoneSnapshotBuilder.role(for: "androidx.recyclerview.widget.RecyclerView"), "scroll")
        XCTAssertEqual(PhoneSnapshotBuilder.role(for: "android.webkit.WebView"), "webview")
        XCTAssertEqual(PhoneSnapshotBuilder.role(for: nil), "node")
    }

    func testNotificationParser() {
        let output = """
        NotificationRecord(0x123 pkg=com.android.messaging user=0 key=0|com.android.messaging|1|null|10123)
          uid=10123
          android.title=String (Alex)
          android.text=String (See you at 8)
          postTime=1710000000000
        NotificationRecord(0x456 pkg=com.android.systemui user=0 key=...)
          android.title=null
          android.text=null
        NotificationRecord(0x789 pkg=com.example.music user=0 key=...)
          android.title=String (Now playing)
          android.text=SpannableString (Track name)
        """
        let notifications = NotificationParser.parse(output)
        XCTAssertEqual(notifications.count, 2)
        XCTAssertEqual(notifications[0].package, "com.android.messaging")
        XCTAssertEqual(notifications[0].title, "Alex")
        XCTAssertEqual(notifications[0].text, "See you at 8")
        XCTAssertEqual(notifications[1].summary, "Now playing · Track name")
        XCTAssertEqual(NotificationParser.parse(output, limit: 1).count, 1)
    }

    func testScrollPathRevealsContentInDirection() {
        let screen = PhoneScreen(width: 1000, height: 2000)
        let down = ScrollDirection.down.path(on: screen, amount: 0.5)
        XCTAssertGreaterThan(down.start.1, down.end.1)
        XCTAssertEqual(down.start.0, 500)
        let right = ScrollDirection.right.path(on: screen, amount: 0.5)
        XCTAssertLessThan(right.start.0, right.end.0)
        XCTAssertEqual(right.start.1, 1000)
    }

    func testElementMatchesByAnyField() {
        let element = UIElement(
            text: "Wi-Fi",
            resourceID: "com.android.settings:id/wifi",
            contentDescription: "Wi-Fi settings",
            bounds: UIBounds(x: 0, y: 0, width: 10, height: 10)
        )
        XCTAssertTrue(element.matches(text: "wi-fi"))
        XCTAssertTrue(element.matches(id: "settings:id/wifi"))
        XCTAssertTrue(element.matches(desc: "settings"))
        XCTAssertFalse(element.matches(text: "bluetooth"))
    }
}
