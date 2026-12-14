import XCTest
@testable import MotoMirrorCore

final class CompanionTests: XCTestCase {
    func testLineRoundTrip() throws {
        let message: [String: Any] = [
            "type": "command",
            "id": "abc",
            "cmd": "tap",
            "args": ["x": 10, "y": 20]
        ]
        let line = try CompanionJSON.line(message)
        XCTAssertEqual(line.last, 0x0A)
        let decoded = try CompanionJSON.object(from: line.dropLast())
        XCTAssertEqual(decoded["type"] as? String, "command")
        XCTAssertEqual(decoded["cmd"] as? String, "tap")
        let args = decoded["args"] as? [String: Any]
        XCTAssertEqual(args?["x"] as? Int, 10)
    }

    func testMalformedLineThrows() {
        XCTAssertThrowsError(try CompanionJSON.object(from: Data("not json".utf8)))
        XCTAssertThrowsError(try CompanionJSON.object(from: Data("[1,2]".utf8)))
    }

    func testTokenIsHexAndComparable() {
        let token = CompanionJSON.token()
        XCTAssertEqual(token.count, 32)
        XCTAssertTrue(token.allSatisfy { $0.isHexDigit })
        XCTAssertNotEqual(token, CompanionJSON.token())
        XCTAssertTrue(CompanionJSON.secureEquals(token, token))
        let other = (token.first == "0" ? "1" : "0") + token.dropFirst()
        XCTAssertFalse(CompanionJSON.secureEquals(token, other))
    }

    func testSecureEqualsHandlesDifferentLengths() {
        XCTAssertFalse(CompanionJSON.secureEquals("abc", "abcd"))
        XCTAssertFalse(CompanionJSON.secureEquals("", "x"))
        XCTAssertTrue(CompanionJSON.secureEquals("", ""))
    }

    func testResponseParsing() {
        let ok = CompanionResponse.from([
            "ok": true,
            "result": ["typed": 5]
        ])
        XCTAssertTrue(ok.ok)
        XCTAssertTrue(ok.text.contains("typed"))
        XCTAssertNil(ok.imageBase64)

        let failure = CompanionResponse.from(["ok": false, "error": "No element"])
        XCTAssertFalse(failure.ok)
        XCTAssertEqual(failure.text, "No element")

        let image = CompanionResponse.from([
            "ok": true,
            "result": ["base64": "iVBORw0KGgo=", "width": 1080, "height": 2400, "format": "png"]
        ])
        XCTAssertEqual(image.imageBase64, "iVBORw0KGgo=")
        XCTAssertEqual(image.text, "screenshot 1080x2400 png")
    }

    func testAuthProofIsHMACSHA256() {
        // Expected digest computed independently: python3 -c 'import hmac,hashlib;
        // print(hmac.new(b"token", b"srv:cli:phone", hashlib.sha256).hexdigest())'
        XCTAssertEqual(
            CompanionAuth.proof(token: "token", serverNonce: "srv", clientNonce: "cli", role: "phone"),
            "c8a253dcdd4d67600cb582f2c1415e184bde1a59376c4db78eb1d0d95f606167"
        )
        XCTAssertNotEqual(
            CompanionAuth.proof(token: "token", serverNonce: "srv", clientNonce: "cli", role: "control"),
            CompanionAuth.proof(token: "token", serverNonce: "srv", clientNonce: "cli", role: "phone")
        )
        XCTAssertNotEqual(
            CompanionAuth.proof(token: "other", serverNonce: "srv", clientNonce: "cli", role: "phone"),
            CompanionAuth.proof(token: "token", serverNonce: "srv", clientNonce: "cli", role: "phone")
        )
    }

    func testHeartbeatStaleness() {
        let now = Date()
        XCTAssertFalse(
            CompanionHeartbeat.isStale(lastSeen: now.addingTimeInterval(-10), now: now)
        )
        XCTAssertFalse(
            CompanionHeartbeat.isStale(lastSeen: now.addingTimeInterval(-91), now: now)
        )
        XCTAssertTrue(
            CompanionHeartbeat.isStale(lastSeen: now.addingTimeInterval(-151), now: now)
        )
        XCTAssertFalse(
            CompanionHeartbeat.isStale(
                lastSeen: now.addingTimeInterval(-200), now: now, timeout: 300
            )
        )
    }

    func testConfigCodable() throws {
        let config = CompanionConfig(host: "192.168.4.63", port: 8765, token: "abc")
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(CompanionConfig.self, from: data)
        XCTAssertEqual(decoded, config)
    }

    func testCommandMessageCarriesParsedArgs() {
        let command = CompanionCommand(cmd: "tap", argsJSON: #"{"x":1,"y":2}"#)
        let message = command.message
        XCTAssertEqual(message["type"] as? String, "command")
        XCTAssertEqual(message["id"] as? String, command.id)
        let args = message["args"] as? [String: Any]
        XCTAssertEqual(args?["x"] as? Int, 1)
    }
}
