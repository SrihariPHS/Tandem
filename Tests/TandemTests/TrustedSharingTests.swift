import XCTest
@testable import Tandem

final class TrustedSharingTests: XCTestCase {
    func testDeviceIdentity() {
        XCTAssertEqual(DeviceGlyph.inferred("Studio Mac mini"),.mini)
        XCTAssertEqual(DeviceGlyph.inferred("studio-mac-mini"),.mini)
        XCTAssertEqual(DeviceGlyph.inferred("MacBook Air"),.laptop)
        XCTAssertEqual(DeviceGlyph.inferred("Neo"),.desktop)
        let peer = ScreenPeer(nodeID:"desk",name:"Desk",addr:"100.64.1.2")
        let report = DeviceReport(id:"screen:desk",status:"Turn on screen sharing in the Tandem app on this Mac.",manual:peer.addr)
        XCTAssertTrue(report.matches(peer))
        XCTAssertTrue(report.online)
        XCTAssertTrue(report.screenOff)
        XCTAssertFalse(DeviceReport(id:report.id,status:nil,manual:"100.64.1.3").matches(peer))
        XCTAssertFalse(DeviceReport(id:report.id,status:"Not responding",manual:peer.addr).online)
    }
    func testOnlyLinkedTailscaleMacs() throws {
        let json = #"{"id":"air","key":"example-test-key","peers":[{"addr":"10.0.0.2","name":"Old"},{"addr":"100.64.1.2","name":"Desk","nodeID":"desk","os":"mac"},{"addr":"192.168.0.3","name":"LAN","nodeID":"lan","os":"mac"},{"addr":"100.65.1.3","name":"Other","nodeID":"other","os":"linux"}]}"#
        let directory = try JSONDecoder().decode(ScreenDirectory.self,from:Data(json.utf8))
        XCTAssertEqual(directory.peers.map(\.id),["desk"])
        XCTAssertEqual(directory.computers.map(\.id),["desk","other"])
        let token = directory.credential(from:"air",to:"desk")
        XCTAssertNotEqual(token,directory.key)
        XCTAssertNotEqual(token,directory.credential(from:"desk",to:"air"))
        XCTAssertNotEqual(token,directory.credential(from:"other",to:"desk"))
    }
}
