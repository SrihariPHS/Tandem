import Foundation
import Network
import XCTest
@testable import MacStream

final class MacStreamTests: XCTestCase {
    func testUSBListenerBindsLoopbackWithoutSpecifyingPortTwice() throws {
        let listener = try MacHost.listener(port: 0, usbOnly: true)
        let ready = expectation(description:"listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
            if case .failed(let error) = state { XCTFail(error.localizedDescription); ready.fulfill() }
        }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue:.main)
        defer { listener.cancel() }
        wait(for:[ready],timeout:3)
        XCTAssertNotNil(listener.port)
    }

    func testMiniCastFramingAcrossFragmentedAndCoalescedPackets() throws {
        let parser = FrameParser(maximumPayload: 1024)
        XCTAssertTrue(try parser.feed(Data([0x11, 0, 0])).isEmpty)
        let messages = try parser.feed(Data([0, 5, 0x07, 0x80, 0x04, 0x38, 30, 0x28, 0, 0, 0, 0]))
        XCTAssertEqual(messages.map(\.type), [0x11, 0x28])
        XCTAssertEqual(messages.map(\.payload), [Data([0x07, 0x80, 0x04, 0x38, 30]), Data()])
        XCTAssertEqual(frame(Msg.auth, Data("abc".utf8)), Data([0x10, 0, 0, 0, 3, 97, 98, 99]))
    }

    func testOversizedFrameFailsBeforePayloadArrives() {
        let parser = FrameParser(maximumPayload: 1024)
        XCTAssertThrowsError(try parser.feed(Data([0x10, 0, 0, 4, 1])))
    }

    func testPrivateHostPolicyAcceptsOnlyIntendedAddressRanges() {
        let allowed = ["127.0.0.1", "10.0.0.1", "172.16.0.1", "172.31.0.1", "192.168.0.1",
                       "100.64.0.1", "100.127.255.254", "::1", "fd7a:115c:a1e0::1234", "::ffff:127.0.0.1"]
        let denied = ["172.15.0.1", "172.32.0.1", "100.63.255.254", "100.128.0.1",
                      "8.8.8.8", "::", "2001:4860::1", "::ffff:8.8.8.8", "example.com"]
        for address in allowed {
            XCTAssertTrue(StreamWire.allows(NWEndpoint.Host(address), loopbackOnly: false), address)
        }
        for address in denied {
            XCTAssertFalse(StreamWire.allows(NWEndpoint.Host(address), loopbackOnly: false), address)
        }
        XCTAssertTrue(StreamWire.allows(.ipv4(.loopback), loopbackOnly: true))
        XCTAssertFalse(StreamWire.allows(NWEndpoint.Host("192.168.1.1"), loopbackOnly: true))
    }

    func testAuthenticationRequiresAnExactNonemptyToken() throws {
        let token = try XCTUnwrap(StreamWire.tokenData(" local-test-token\n"))
        XCTAssertTrue(StreamWire.tokenMatches(Data("local-test-token".utf8), token: token))
        XCTAssertFalse(StreamWire.tokenMatches(Data("local-test-tokeN".utf8), token: token))
        XCTAssertFalse(StreamWire.tokenMatches(Data(), token: Data()))
        XCTAssertNil(StreamWire.tokenData("   "))
    }

    func testRemoteInputRejectsNonfiniteAndInvalidCoordinates() {
        for x: Float in [.nan, .infinity, -0.01, 1.01] {
            var payload = Data()
            payload.appendBE(x)
            payload.appendBE(Float(0.5))
            XCTAssertNil(RemoteInput(type: Msg.mouseMove, payload: payload))
        }
        XCTAssertNotNil(RemoteInput(type: Msg.mouseMove, payload: Data([0x3f, 0, 0, 0, 0x3f, 0, 0, 0])))
    }

    func testAnnexBRepackingSeparatesParameterSetsAndIDR() {
        let bytes = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0x01, 0, 0, 1, 0x65, 0x03])
        let result = unpackAnnexB(bytes)
        XCTAssertEqual(result.sps, Data([0x67, 0x42]))
        XCTAssertEqual(result.pps, Data([0x68, 0x01]))
        XCTAssertEqual(result.avcc, Data([0, 0, 0, 2, 0x65, 0x03]))
    }

    @MainActor
    func testEmptyCredentialsDoNotActivateViewerOrHost() {
        let viewer = MacViewer()
        viewer.connect(host: "127.0.0.1", token: "")
        XCTAssertFalse(viewer.connecting)
        XCTAssertFalse(viewer.connected)
        XCTAssertTrue(viewer.status.localizedCaseInsensitiveContains("token"))

        let host = MacHost()
        host.start(token: "", usbOnly: true, allowInput: false)
        XCTAssertFalse(host.starting)
        XCTAssertFalse(host.running)
        XCTAssertTrue(host.status.localizedCaseInsensitiveContains("token"))
    }

    /// Live check against a real host (e.g. a Linux tandem-node). Runs only when
    /// TANDEM_LIVE_HOST and TANDEM_KEY are set.
    @MainActor
    func testLiveHostDecodesInMacViewer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TANDEM_LIVE_HOST"], let key = env["TANDEM_KEY"] else { throw XCTSkip("no live host") }
        let viewer = MacViewer()
        viewer.connect(host: host, token: key, basePort: UInt16(env["TANDEM_LIVE_PORT"] ?? "48474") ?? 48474)
        for _ in 0..<100 where !viewer.connected {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(viewer.connected, viewer.status)
        viewer.disconnect()
    }
}
