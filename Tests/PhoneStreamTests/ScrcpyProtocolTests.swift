import XCTest
@testable import PhoneStream

final class ScrcpyProtocolTests: XCTestCase {
    func testSessionHeaderUpdatesDimensions() throws {
        let bytes = Data([0x80, 0, 0, 0, 0, 0, 1, 0xc2, 0, 0, 4, 0])
        XCTAssertEqual(try ScrcpyVideoHeader(bytes), .session(width: 450, height: 1024))
    }

    func testPacketFlagsAreExcludedFromPresentationTime() throws {
        let bytes = Data([0x20, 0, 0, 0, 0, 0, 0x12, 0x34, 0, 0, 0, 1])
        XCTAssertEqual(try ScrcpyVideoHeader(bytes), .packet(length: 1, pts: 0x1234, config: false, keyframe: true))
        XCTAssertThrowsError(try ScrcpyVideoHeader(Data(bytes.dropLast())))
    }

    func testInvalidPacketLengthIsRejected() {
        XCTAssertThrowsError(try ScrcpyVideoHeader(Data(repeating: 0, count: 12)))
        XCTAssertThrowsError(try ScrcpyVideoHeader(Data([0, 0, 0, 0, 0, 0, 0, 1, 0xff, 0xff, 0xff, 0xff])))
    }

    func testTouchPacketUsesCurrentVideoDimensions() {
        let position = ScrcpyPosition(x: 239, y: 102, width: 450, height: 1024)
        XCTAssertEqual(
            ScrcpyControl.touch(.down, position: position),
            Data([2, 0, 255, 255, 255, 255, 255, 255, 255, 254, 0, 0, 0, 239, 0, 0, 0, 102, 1, 194, 4, 0,
                  255, 255, 0, 0, 0, 0, 0, 0, 0, 0])
        )
    }

    func testScrollPacketUsesSignedFixedPointDeltas() {
        let position = ScrcpyPosition(x: 0, y: 0, width: 450, height: 1024)
        XCTAssertEqual(
            ScrcpyControl.scroll(position, horizontal: 1, vertical: -1).suffix(8),
            Data([8, 0, 248, 0, 0, 0, 0, 0])
        )
    }
}
