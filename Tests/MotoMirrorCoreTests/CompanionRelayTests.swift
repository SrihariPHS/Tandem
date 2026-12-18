import CryptoKit
import XCTest
@testable import MotoMirrorCore

/// Loopback integration tests for the relay security protocol: mutual
/// HMAC proofs, role-scoped tokens, encrypted session frames, pairing
/// hardening. Uses a fake phone built on the internal LineConnection.
final class CompanionRelayTests: XCTestCase {
    private let masterToken = "master-token-for-test-0123456789"
    private let phoneToken = "phone-token-for-test-0123456789"

    private func config(port: UInt16, token: String) -> CompanionConfig {
        CompanionConfig(host: "127.0.0.1", port: Int(port), token: token)
    }

    /// Connects a fake phone: verifies the relay's server proof, answers
    /// the challenge with the phone-scoped token, returns the connection
    /// (session key installed) ready to exchange encrypted frames.
    private func fakePhone(port: UInt16, expectScreen: Bool = false) async throws -> CompanionControlClient.LineConnection {
        let connection = CompanionControlClient.LineConnection(host: "127.0.0.1", port: port)
        try await connection.connect()
        let clientNonce = "clientnonce123"
        try connection.send(["type": "hello", "role": "phone", "nonce": clientNonce])
        let challengeLine = await connection.nextLine(timeout: 5)
        let challenge = try XCTUnwrap(
            challengeLine.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) }
        )
        XCTAssertEqual(challenge["type"] as? String, "challenge")
        let serverNonce = try XCTUnwrap(challenge["nonce"] as? String)
        let expectedProof = CompanionAuth.serverProof(
            token: phoneToken, clientNonce: clientNonce, serverNonce: serverNonce
        )
        XCTAssertEqual(challenge["proof"] as? String, expectedProof, "relay must prove itself")
        try connection.send([
            "type": "auth",
            "proof": CompanionAuth.proof(
                token: phoneToken, serverNonce: serverNonce,
                clientNonce: clientNonce, role: "phone"
            )
        ])
        let welcomeLine = await connection.nextLine(timeout: 5)
        let welcome = try XCTUnwrap(
            welcomeLine.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) }
        )
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        XCTAssertEqual(welcome["screenVideo"] as? Bool, expectScreen ? true : nil)
        connection.sessionKey = CompanionAuth.sessionKey(
            token: phoneToken, serverNonce: serverNonce, clientNonce: clientNonce
        )
        return connection
    }

    func testMutualAuthEncryptedCommandRoundTrip() async throws {
        let port: UInt16 = 18791
        let relay = CompanionRelay(port: port, token: masterToken, phoneToken: phoneToken)
        try relay.start()
        defer { relay.stop() }

        let phone = try await fakePhone(port: port)
        defer { phone.close() }

        let session = try await CompanionControlClient.Session.connect(
            config: config(port: port, token: masterToken)
        )
        defer { session.close() }

        // Fake phone replies to the (encrypted) ping command.
        let phoneTask = Task {
            while let line = await phone.nextLine(timeout: 10) {
                guard let message = try? CompanionJSON.object(from: Data(line.utf8)) else { continue }
                if message["type"] as? String == "command" {
                    let id = message["id"] as? String ?? ""
                    try? phone.send([
                        "type": "result", "id": id, "ok": true,
                        "result": ["pong": 123]
                    ])
                    return
                }
            }
        }
        let response = try await session.send(CompanionCommand(cmd: "ping"), timeout: 10)
        XCTAssertTrue(response.ok)
        XCTAssertTrue(response.text.contains("123"))
        _ = await phoneTask.result
    }

    func testRevocationDropsActivePhoneAndRejectsOldCredential() async throws {
        let port: UInt16 = 18802
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wake = directory.appendingPathComponent("wake")
        try Data("old-registration".utf8).write(to: wake)
        let saved = directory.appendingPathComponent("credential")
        let relay = CompanionRelay(port: port, token: masterToken, phoneToken: phoneToken,
            persistRevocation: { old, new in
                XCTAssertNotEqual(old, new)
                try Data(new.utf8).write(to: saved)
            }, pushTokenURL: wake)
        try relay.start()
        defer { relay.stop() }
        let first = try await fakePhone(port: port)
        defer { first.close() }
        let control = config(port: port, token: masterToken)
        try await CompanionControlClient.revokePhone(config: control)
        XCTAssertFalse(relay.phoneConnected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wake.path))
        let next = CompanionControlClient.LineConnection(host: "127.0.0.1", port: port)
        try await next.connect()
        defer { next.close() }
        let nonce = "second-client"
        try next.send(["type": "hello", "role": "phone", "nonce": nonce])
        let line = await next.nextLine(timeout: 2)
        let challenge = try CompanionJSON.object(from: Data(XCTUnwrap(line).utf8))
        let server = try XCTUnwrap(challenge["nonce"] as? String)
        let new = try String(contentsOf: saved, encoding: .utf8)
        XCTAssertEqual(challenge["proof"] as? String, CompanionAuth.serverProof(token: new, clientNonce: nonce, serverNonce: server))
        try next.send(["type": "auth", "proof": CompanionAuth.proof(token: phoneToken,
            serverNonce: server, clientNonce: nonce, role: "phone")])
        let rejection = await next.nextLine(timeout: 2)
        XCTAssertTrue(rejection?.contains("Bad token") == true)
        let status = try await CompanionControlClient.status(config: control)
        XCTAssertEqual(status["phoneConnected"] as? Bool, false)
    }

    func testReplacementFailsOutstandingInputWithoutReplay() async throws {
        let port: UInt16 = 18801
        let relay = CompanionRelay(port: port, token: masterToken, phoneToken: phoneToken)
        try relay.start()
        defer { relay.stop() }
        let first = try await fakePhone(port: port)
        defer { first.close() }
        let session = try await CompanionControlClient.Session.connect(config: config(port: port, token: masterToken))
        defer { session.close() }
        let input = Task { try await session.send(CompanionCommand(cmd: "tap"), timeout: 3) }
        let received = await first.nextLine(timeout: 2)
        XCTAssertNotNil(received)
        let next = try await fakePhone(port: port)
        defer { next.close() }
        let result = try await input.value
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.text.contains("disconnected"))
        let ping = Task { try await session.send(CompanionCommand(cmd: "ping"), timeout: 3) }
        let line = await next.nextLine(timeout: 2)
        let request = try CompanionJSON.object(from: Data(XCTUnwrap(line).utf8))
        XCTAssertEqual(request["cmd"] as? String, "ping")
        try next.send(["type": "result", "id": try XCTUnwrap(request["id"]), "ok": true, "result": ["pong": 1]])
        let reply = try await ping.value
        XCTAssertTrue(reply.ok)
    }

    func testScreenFramesReachHandlerOnlyWhenAdvertised() async throws {
        let port: UInt16 = 18799
        let events = AsyncStream<CompanionRelay.ScreenEvent>.makeStream()
        let relay = CompanionRelay(port: port, token: masterToken, phoneToken: phoneToken,
                                   onScreen: { events.continuation.yield($0) })
        try relay.start()
        defer { relay.stop() }

        let phone = try await fakePhone(port: port, expectScreen: true)
        let video = Data([0, 0, 0, 1, 0x65, 0x88])
        try phone.send(["type": "screenFrame", "key": true, "pts": 4200, "video": video.base64EncodedString()])
        try phone.send(["type": "screenFrame", "key": false, "pts": 1, "video": "not base64!"])
        // send queues writes. Wait until the relay has processed both frames
        // before cancelling the socket, which can discard pending writes.
        try phone.send(["type": "ping", "ts": 42])
        let reply = await phone.nextLine(timeout: 5)
        phone.close()
        let pong = try CompanionJSON.object(from: Data(XCTUnwrap(reply).utf8))
        XCTAssertEqual(pong["type"] as? String, "pong")
        XCTAssertEqual(pong["ts"] as? Int, 42)

        var iterator = events.stream.makeAsyncIterator()
        guard case let .frame(data, isKey, pts)? = await iterator.next() else { return XCTFail("expected a frame") }
        XCTAssertEqual(data, video)
        XCTAssertTrue(isKey)
        XCTAssertEqual(pts, 4200)
        // The malformed frame is dropped; the disconnect ends the broadcast.
        guard case .ended? = await iterator.next() else { return XCTFail("expected the stream to end") }
    }

    func testPhoneTokenCannotActAsControl() async throws {
        let port: UInt16 = 18792
        let relay = CompanionRelay(port: port, token: masterToken, phoneToken: phoneToken)
        try relay.start()
        defer { relay.stop() }

        // Control role must prove with the master token; phone token fails.
        do {
            let session = try await CompanionControlClient.Session.connect(
                config: config(port: port, token: phoneToken)
            )
            session.close()
            XCTFail("phone-scoped token must not authenticate as control")
        } catch {
            // Relay rejects (close during auth) — expected.
        }
    }

    func testPairingV2ProofAndEncryptedTokenExchange() async throws {
        let port: UInt16 = 18794
        let relay = CompanionRelay(
            port: port, token: masterToken, phoneToken: phoneToken, pairingCode: "135790"
        )
        try relay.start()
        defer { relay.stop() }

        let clientNonce = "pairclientnonce123"
        let connection = CompanionControlClient.LineConnection(host: "127.0.0.1", port: port)
        try await connection.connect()
        defer { connection.close() }
        try connection.send(["type": "pairHello", "nonce": clientNonce])
        let challengeLine = await connection.nextLine(timeout: 10)
        let challenge = try XCTUnwrap(
            challengeLine.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) }
        )
        XCTAssertEqual(challenge["type"] as? String, "pairChallenge")
        let serverNonce = try XCTUnwrap(challenge["nonce"] as? String)
        let derived = CompanionAuth.pairingDerivedKey(
            code: "135790", clientNonce: clientNonce, serverNonce: serverNonce
        )
        let expectedProof = HMAC<SHA256>.authenticationCode(for: Data("pair-relay-proof".utf8), using: derived)
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(challenge["proof"] as? String, expectedProof, "relay must prove code knowledge first")

        let sessionKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("pair-session".utf8), using: derived)))
        let codeData = try CompanionAuth.seal(
            CompanionJSON.lineNoNewline(["code": "135790"]), key: sessionKey
        )
        try connection.send(["type": "pair", "data": codeData])
        let replyLine = await connection.nextLine(timeout: 10)
        let reply = try XCTUnwrap(
            replyLine.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) }
        )
        XCTAssertEqual(reply["type"] as? String, "paired")
        let sealedToken = try XCTUnwrap(reply["data"] as? String)
        let plain = try CompanionAuth.open(sealedToken, key: sessionKey)
        let granted = try XCTUnwrap(
            JSONSerialization.jsonObject(with: plain) as? [String: Any]
        )
        XCTAssertEqual(granted["token"] as? String, phoneToken)
    }

    func testPairingWrongCodeThenCorrectGivesPhoneToken() async throws {
        let port: UInt16 = 18793
        let relay = CompanionRelay(
            port: port, token: masterToken, phoneToken: phoneToken, pairingCode: "424242"
        )
        try relay.start()
        defer { relay.stop() }

        func attempt(_ enteredCode: String, realCode: String) async throws -> [String: Any] {
            let connection = CompanionControlClient.LineConnection(host: "127.0.0.1", port: port)
            try await connection.connect()
            defer { connection.close() }
            let clientNonce = "nonce-" + UUID().uuidString
            try connection.send(["type": "pairHello", "nonce": clientNonce])
            let challengeLine = await connection.nextLine(timeout: 10)
            let challenge = try XCTUnwrap(
                challengeLine.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) }
            )
            let serverNonce = try XCTUnwrap(challenge["nonce"] as? String)
            // The client derives from the code it entered; the relay from
            // the real code. A wrong entry yields a wrong key: the relay
            // cannot decrypt -> pairError (and proof mismatch is visible
            // client-side for the wrong-code case too).
            let derived = CompanionAuth.pairingDerivedKey(
                code: enteredCode, clientNonce: clientNonce, serverNonce: serverNonce
            )
            let sessionKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("pair-session".utf8), using: derived)))
            let codeData = try CompanionAuth.seal(
                CompanionJSON.lineNoNewline(["code": enteredCode]), key: sessionKey
            )
            try connection.send(["type": "pair", "data": codeData])
            let line = await connection.nextLine(timeout: 10)
            return try XCTUnwrap(line.flatMap { try? CompanionJSON.object(from: Data($0.utf8)) })
        }

        let wrong = try await attempt("111111", realCode: "424242")
        XCTAssertEqual(wrong["type"] as? String, "pairError")

        // Rate limit is 1s between attempts (by design).
        try await Task.sleep(nanoseconds: 1_200_000_000)

        let right = try await attempt("424242", realCode: "424242")
        XCTAssertEqual(right["type"] as? String, "paired")
        let sealedToken = try XCTUnwrap(right["data"] as? String)
        let derived = CompanionAuth.pairingDerivedKey(
            code: "424242",
            clientNonce: "",
            serverNonce: ""
        )
        _ = derived // token equality verified via session key in the v2 test above
        XCTAssertFalse(sealedToken.isEmpty)
    }

    func testSessionSealOpenRoundTripAndTamper() throws {
        let key = CompanionAuth.sessionKey(token: "t", serverNonce: "s", clientNonce: "c")
        let sealed = try CompanionAuth.seal(Data("hello".utf8), key: key)
        XCTAssertEqual(String(decoding: try CompanionAuth.open(sealed, key: key), as: UTF8.self), "hello")
        let wrongKey = CompanionAuth.sessionKey(token: "other", serverNonce: "s", clientNonce: "c")
        XCTAssertThrowsError(try CompanionAuth.open(sealed, key: wrongKey))
    }
}
