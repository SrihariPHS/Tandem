import AppKit
import XCTest
import MotoMirrorCore
import PhoneStream

final class USBTests: XCTestCase {
    @MainActor func testPhysicalAndroidVideo() async throws {
        guard ProcessInfo.processInfo.environment["TANDEM_USB_TEST"] == "1" else {
            throw XCTSkip("Set TANDEM_USB_TEST=1 with one authorised USB phone attached")
        }
        _ = NSApplication.shared
        let tools = try XCTUnwrap(BinaryLocator.toolchain())
        let devices = try await ADBClient(adbURL: tools.adb).devices().filter { $0.transport == .usb && $0.isUsable }
        guard devices.count == 1 else { return XCTFail("Expected one USB phone") }
        let stream = PhoneViewer()
        stream.control = false
        stream.connect(serial: devices[0].serial, adb: tools.adb, scrcpy: tools.scrcpy, maxSize: 1024)
        for _ in 0..<165 where stream.connecting { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(stream.connected, stream.status)
        XCTAssertGreaterThan(stream.size.width, 0)
        XCTAssertGreaterThan(stream.size.height, 0)
        stream.disconnect()
        try await Task.sleep(for: .seconds(1))
    }
}
