import XCTest
@testable import MacStream

final class ScreenTrustTests: XCTestCase {
    func testCannotFallBackToSessionOrAnotherAddress() {
        let token = Data("example-device-credential".utf8)
        let old = Data("example-one-time-session".utf8)
        let ip = "100.64.1.2"
        let allowed = [ip:token]
        XCTAssertTrue(MacHost.accepts(token,from:ip,trusted:allowed,session:old))
        XCTAssertFalse(MacHost.accepts(token,from:"100.64.1.3",trusted:allowed,session:old))
        XCTAssertFalse(MacHost.accepts(old,from:ip,trusted:allowed,session:old))
        XCTAssertFalse(MacHost.accepts(token,from:ip,trusted:[:],session:token))
        XCTAssertTrue(MacHost.accepts(old,from:ip,trusted:nil,session:old))
    }
}
