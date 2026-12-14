import XCTest
import MotoMirrorCore
@testable import Tandem

final class WorkspaceTests: XCTestCase {
    func testNeverRetargetAnActiveSessionToAnotherPhone() {
        let a = AndroidDevice(serial: "1", state: .device, model: "Same")
        let b = AndroidDevice(serial: "2", state: .device, model: "Same")
        XCTAssertEqual(Workspace.preferred([b,a], selected: "1"), a)
        XCTAssertNil(Workspace.preferred([b], selected: "1"))
        XCTAssertEqual(Workspace.preferred([b], selected: nil), b)
    }

    func testUSBRuleOwnership() {
        XCTAssertTrue(USBLink.owned("UsbFfs tcp:48474 tcp:48474\n", port: 48474))
        XCTAssertFalse(USBLink.owned("UsbFfs tcp:48474 tcp:47474\n", port: 48474))
        XCTAssertFalse(USBLink.owned("UsbFfs tcp:48475 tcp:48475\n", port: 48474))
    }
}
