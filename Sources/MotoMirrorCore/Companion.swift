import CommonCrypto
import CryptoKit
import Foundation
import Network

// MARK: - Wire format

/// The companion link is newline-delimited JSON over one TCP connection.
/// Both the phone and local control clients dial the same relay port and
/// identify themselves with a `hello` line that carries the shared token.
public enum CompanionJSON {
    public static func line(_ object: [String: Any]) throws -> Data {
        try lineNoNewline(object) + Data([0x0A])
    }

    public static func lineNoNewline(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    public static func object(from line: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw MotoMirrorError.parseFailure("Companion message was not a JSON object.")
        }
        return object
    }

    public static func token(bytes: Int = 16) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in
            String(format: "%02x", UInt8.random(in: 0...255, using: &generator))
        }.joined()
    }

    /// Length-independent comparison for the shared token.
    public static func secureEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = UInt8(left.count ^ right.count)
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= a ^ b
        }
        return difference == 0
    }
}

/// Mutual challenge-response authentication. Tokens never cross the wire:
/// the client proves knowledge in `auth`, the relay proves knowledge in the
/// `challenge` itself, and all post-handshake traffic is AES-GCM encrypted
/// under a session key derived from the handshake transcript.
public enum CompanionAuth {
    public static func proof(
        token: String, serverNonce: String, clientNonce: String, role: String
    ) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let message = Data("\(serverNonce):\(clientNonce):\(role)".utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Relay-side proof sent inside `challenge` (bound to both nonces).
    public static func serverProof(
        token: String, clientNonce: String, serverNonce: String
    ) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let message = Data("\(clientNonce):server:\(serverNonce)".utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Raw 32-byte session key for AES-256-GCM frame encryption.
    public static func sessionKey(
        token: String, serverNonce: String, clientNonce: String
    ) -> SymmetricKey {
        let key = SymmetricKey(data: Data(token.utf8))
        let message = Data("session:\(serverNonce):\(clientNonce)".utf8)
        return SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: message, using: key)))
    }

    /// Encrypts one JSON line; returns base64(nonce || ciphertext+tag).
    public static func seal(_ data: Data, key: SymmetricKey) throws -> String {
        let sealed = try AES.GCM.seal(data, using: key)
        var combined = Data(sealed.nonce)
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        return combined.base64EncodedString()
    }

    /// PBKDF2-HMAC-SHA256 stretching for the 6-digit pairing code, so a
    /// captured pairing exchange cannot be brute-forced offline cheaply.
    static func pairingDerivedKey(code: String, clientNonce: String, serverNonce: String) -> SymmetricKey {
        var derived = [UInt8](repeating: 0, count: 32)
        let salt = Data("\(clientNonce):\(serverNonce)".utf8)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            code, code.utf8.count,
            salt.withUnsafeBytes { $0.baseAddress!.assumingMemoryBound(to: UInt8.self) }, salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 200_000,
            &derived, derived.count
        )
        precondition(status == errSecSuccess, "PBKDF2 failed")
        return SymmetricKey(data: Data(derived))
    }

    /// Decrypts a base64(nonce || ciphertext+tag) payload.
    public static func open(_ encoded: String, key: SymmetricKey) throws -> Data {
        guard let combined = Data(base64Encoded: encoded), combined.count > 28 else {
            throw MotoMirrorError.parseFailure("Encrypted frame too short.")
        }
        let nonce = try AES.GCM.Nonce(data: combined.prefix(12))
        let rest = combined.dropFirst(12)
        let sealed = try AES.GCM.SealedBox(
            nonce: nonce, ciphertext: rest.dropLast(16), tag: rest.suffix(16)
        )
        return try AES.GCM.open(sealed, using: key)
    }
}

public enum CompanionHeartbeat {
    public static let timeout: TimeInterval = 150

    public static func isStale(
        lastSeen: Date,
        now: Date,
        timeout: TimeInterval = CompanionHeartbeat.timeout
    ) -> Bool {
        now.timeIntervalSince(lastSeen) > timeout
    }
}

public struct CompanionCommand: Sendable {
    public let id: String
    public let cmd: String
    public let argsJSON: String

    public init(cmd: String, argsJSON: String = "{}") {
        self.id = UUID().uuidString.lowercased()
        self.cmd = cmd
        self.argsJSON = argsJSON
    }

    public var message: [String: Any] {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8))) as? [String: Any] ?? [:]
        return ["type": "command", "id": id, "cmd": cmd, "args": args]
    }
}

public struct CompanionResponse: Sendable {
    public let ok: Bool
    public let text: String
    public let imageBase64: String?
    public let raw: [String: Any]

    public init(ok: Bool, text: String, imageBase64: String? = nil, raw: [String: Any] = [:]) {
        self.ok = ok
        self.text = text
        self.imageBase64 = imageBase64
        self.raw = raw
    }

    public static func from(_ object: [String: Any]) -> CompanionResponse {
        let ok = object["ok"] as? Bool ?? false
        if let error = object["error"] as? String {
            return CompanionResponse(ok: false, text: error, raw: object)
        }
        let result = object["result"] as? [String: Any] ?? [:]
        let image = result["base64"] as? String
        var text: String
        if result.isEmpty {
            text = ok ? "ok" : "failed"
        } else if let data = try? JSONSerialization.data(
            withJSONObject: result, options: [.prettyPrinted, .sortedKeys]
        ) {
            text = String(decoding: data, as: UTF8.self)
        } else {
            text = "\(result)"
        }
        if image != nil, let width = result["width"], let height = result["height"] {
            let format = result["format"] as? String ?? "jpg"
            text = "screenshot \(width)x\(height) \(format)"
        }
        return CompanionResponse(ok: ok, text: text, imageBase64: image, raw: object)
    }
}

// MARK: - Config

public struct CompanionConfig: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var token: String
    /// Phone-scoped credential (minted at pairing). Compromise of the phone
    /// token does not yield control-client access. Nil on old configs;
    /// `serve` generates and persists one.
    public var phoneToken: String?
    /// True once a phone has actually paired and received the scoped
    /// credential. Until then the relay accepts the legacy master token
    /// for the phone role (migration fallback, logged).
    public var phoneScopedIssued: Bool?

    public init(host: String, port: Int = 8765, token: String, phoneToken: String? = nil, phoneScopedIssued: Bool? = nil) {
        self.host = host
        self.port = port
        self.token = token
        self.phoneToken = phoneToken
        self.phoneScopedIssued = phoneScopedIssued
    }

    /// Token accepted for a role ("phone" uses the scoped credential).
    public func token(forRole role: String) -> String {
        role == "phone" ? (phoneToken ?? token) : token
    }

    public static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/tandem/companion.json")
    }

    public static func load() -> CompanionConfig? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(CompanionConfig.self, from: data)
    }

    public static func rotatePhoneToken(previous: String, replacement: String) throws {
        guard var config = load(), config.phoneToken == previous, config.token != previous else {
            throw MotoMirrorError.invalidInput("Relay configuration changed. Restart before revoking.")
        }
        config.phoneToken = replacement
        config.phoneScopedIssued = true
        try config.save()
    }

    public func save() throws {
        let url = CompanionConfig.fileURL
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(
                atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]
            ) else { throw MotoMirrorError.parseFailure("Could not create config file at \(url.path)") }
        }
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Relay

/// Accepts the phone's outbound connection and local control clients,
/// then routes commands and results between them.
public final class CompanionRelay {
    public typealias Log = @Sendable (String) -> Void

    private final class Peer {
        let connection: NWConnection
        var buffer = Data()
        var role: String?
        var device: [String: Any]?
        var pendingRole: String?
        var pendingDevice: [String: Any]?
        var clientNonce: String?
        var serverNonce: String?
        var pushToken: String?
        var sessionKey: SymmetricKey?
        var sessionToken: String?
        var pairServerNonce: String?
        var pairAttempts = 0
        var lastSeen = Date()

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    /// Sends a wake push for a device token. Nil disables wake-on-push:
    /// `wake` requests and offline unlocks then fail cleanly.
    public typealias WakeHandler = @Sendable (String) async throws -> Void

    /// Phone screen broadcast, delivered on the relay queue. Setting a
    /// handler is what tells the phone this Mac can show its screen.
    public enum ScreenEvent: Sendable {
        case frame(Data, isKey: Bool, ptsUs: Int64)
        case ended
    }
    public typealias ScreenHandler = @Sendable (ScreenEvent) -> Void

    private struct QueuedUnlock {
        let message: [String: Any]
        let control: Peer
        let id: String
    }

    private let port: UInt16
    private let token: String
    private var phoneToken: String
    private let persistRevocation: (@Sendable (String, String) throws -> Void)?
    private var pairingCode: String?
    private var pairingExpiresAt: Date?
    private var pairingAttemptsTotal = 0
    private var lastPairAttemptAt: Date?
    private var lastCommandRttMs: TimeInterval?
    private var lastCommandRttAt: Date?
    private let log: Log
    private let wakePhone: WakeHandler?
    private let pushTokenURL: URL
    private let wakeGrace: TimeInterval
    private let queue = DispatchQueue(label: "motomirror.companion.relay")
    private var listener: NWListener?
    private var heartbeat: DispatchSourceTimer?
    private var peers: [ObjectIdentifier: Peer] = [:]
    private struct PendingCommand {
        let control: Peer
        let sentAt: Date
    }

    private var phone: Peer?
    private var controls: [ObjectIdentifier: Peer] = [:]
    private var pending: [String: PendingCommand] = [:]

    private func token(forRole role: String) -> String {
        role == "phone" ? phoneToken : token
    }
    private var pushToken: String?
    private var wakeRequestedAt: Date?
    private var lastWakeConnectMs: TimeInterval?
    private var queuedUnlock: QueuedUnlock?
    private var legacyFallbackEnabled: Bool
    private let onPhoneTokenIssued: PhoneTokenIssuedHandler?
    private let restrictBind: Bool
    private let onScreen: ScreenHandler?

    /// Called once a phone successfully pairs (serve persists the flag
    /// that retires the legacy master-token fallback for the phone role).
    public typealias PhoneTokenIssuedHandler = @Sendable () -> Void

    public init(
        port: UInt16,
        token: String,
        phoneToken: String? = nil,
        allowLegacyPhoneToken: Bool = false,
        persistRevocation: (@Sendable (String, String) throws -> Void)? = nil,
        onPhoneTokenIssued: PhoneTokenIssuedHandler? = nil,
        restrictBindToPrivateInterfaces: Bool = true,
        pairingCode: String? = nil,
        wakePhone: WakeHandler? = nil,
        pushTokenURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/tandem/fcm-token.txt"),
        wakeGrace: TimeInterval = 100,
        onScreen: ScreenHandler? = nil,
        log: @escaping Log = { _ in }
    ) {
        self.onScreen = onScreen
        self.port = port
        self.token = token
        self.phoneToken = phoneToken ?? token
        self.persistRevocation = persistRevocation
        self.legacyFallbackEnabled = allowLegacyPhoneToken
        self.onPhoneTokenIssued = onPhoneTokenIssued
        self.restrictBind = restrictBindToPrivateInterfaces
        self.pairingCode = pairingCode
        self.wakePhone = wakePhone
        self.pushTokenURL = pushTokenURL
        self.wakeGrace = wakeGrace
        self.log = log
    }

    public var phoneConnected: Bool {
        queue.sync { phone != nil }
    }

    public func start() throws {
        if pairingCode != nil {
            pairingExpiresAt = Date().addingTimeInterval(300) // 5-minute pairing window
        }
        if let saved = try? String(contentsOf: pushTokenURL, encoding: .utf8) {
            let token = saved.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { pushToken = token }
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(
            using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any
        )
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.log("Relay listening on port \(self.port)")
            case .failed(let error):
                self.log("Relay failed: \(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        // Zero-config discovery for the companion app on the same network.
        listener.service = NWListener.Service(name: "Tandem Relay", type: "_tandem._tcp")
        listener.start(queue: queue)
        self.listener = listener

        // A phone that silently lost its network stays ESTABLISHED for a long
        // time. Ping it and drop it when it stops answering, so "connected"
        // never lies and the next reconnect can take over.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in self?.heartbeatFired() }
        timer.resume()
        heartbeat = timer
    }

    private func heartbeatFired() {
        guard let phone else { return }
        if CompanionHeartbeat.isStale(lastSeen: phone.lastSeen, now: Date()) {
            log("Phone stopped answering; dropping the stale connection")
            close(phone)
            return
        }
        send(["type": "ping"], to: phone)
    }

    public func stop() {
        queue.sync {
            heartbeat?.cancel()
            heartbeat = nil
            listener?.cancel()
            listener = nil
            peers.values.forEach { $0.connection.cancel() }
            peers.removeAll()
            phone = nil
            controls.removeAll()
            pending.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        let peer = Peer(connection: connection)
        peers[ObjectIdentifier(peer)] = peer
        connection.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            if case .ready = state, restrictBind {
                // Fail closed: no local endpoint at ready time = refuse
                // (a tiny recheck covers path-population races).
                let endpoint = peer.connection.currentPath?.localEndpoint
                if endpoint == nil || !Self.isAllowedLocalEndpoint(endpoint!) {
                    self.queue.asyncAfter(deadline: .now() + 0.3) { [weak self, weak peer] in
                        guard let self, let peer else { return }
                        if let endpoint = peer.connection.currentPath?.localEndpoint,
                           Self.isAllowedLocalEndpoint(endpoint) {
                            self.receive(on: peer)
                            return
                        }
                        self.log("Refused connection without a private local endpoint")
                        self.close(peer)
                    }
                    return
                }
            }
            if case .ready = state { self.receive(on: peer) }
            if case .failed = state { self.close(peer) }
            if case .cancelled = state { self.close(peer) }
        }
        connection.start(queue: queue)
    }

    private func receive(on peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self, weak peer] data, _, isComplete, error in
            guard let self, let peer else { return }
            if let data, !data.isEmpty {
                peer.buffer.append(data)
                if peer.buffer.count > 16 * 1024 * 1024 {
                    self.close(peer)
                    return
                }
                self.drain(peer)
            }
            if isComplete || error != nil {
                self.close(peer)
            } else {
                self.receive(on: peer)
            }
        }
    }

    private func drain(_ peer: Peer) {
        while let newline = peer.buffer.firstIndex(of: 0x0A) {
            let line = peer.buffer[peer.buffer.startIndex..<newline]
            peer.buffer.removeSubrange(peer.buffer.startIndex...newline)
            guard !line.isEmpty else { continue }
            do {
                var message = try CompanionJSON.object(from: Data(line))
                if let key = peer.sessionKey {
                    // Post-handshake traffic must be encrypted frames.
                    guard message["type"] as? String == "enc",
                          let data = message["data"] as? String,
                          let plain = try? CompanionAuth.open(data, key: key),
                          let inner = try? CompanionJSON.object(from: plain)
                    else {
                        close(peer)
                        return
                    }
                    message = inner
                }
                handle(message, from: peer)
            } catch {
                send(["type": "error", "error": "Malformed message"], to: peer)
            }
        }
    }

    private func handle(_ message: [String: Any], from peer: Peer) {
        let type = message["type"] as? String ?? ""
        if peer.role == nil {
            switch type {
            case "hello": hello(message, from: peer)
            case "auth": authenticate(message, from: peer)
            case "pairHello": pairHello(message, from: peer)
            case "pair": pair(message, from: peer)
            default:
                send(["type": "error", "error": "Say hello first"], to: peer)
                close(peer)
            }
            return
        }

        if peer.role == "phone" {
            guard phone === peer else { return }
            peer.lastSeen = Date()
        }

        switch peer.role {
        case "phone":
            switch type {
            case "result":
                let id = message["id"] as? String ?? ""
                if let entry = pending.removeValue(forKey: id) {
                    lastCommandRttMs = Date().timeIntervalSince(entry.sentAt)
                    lastCommandRttAt = Date()
                    send(message, to: entry.control)
                }
            case "screenFrame":
                guard let onScreen, let video = message["video"] as? String,
                      let data = Data(base64Encoded: video), !data.isEmpty else { break }
                let pts = (message["pts"] as? NSNumber)?.int64Value ?? 0
                onScreen(.frame(data, isKey: message["key"] as? Bool ?? false, ptsUs: pts))
            case "screenEnded":
                onScreen?(.ended)
            case "pushToken":
                if let token = message["token"] as? String, !token.isEmpty {
                    storePushToken(token)
                }
            case "ping":
                var pong: [String: Any] = ["type": "pong"]
                if let ts = message["ts"] { pong["ts"] = ts }
                send(pong, to: peer)
            default:
                break
            }
        case "control":
            switch type {
            case "revokePhone":
                guard let persistRevocation, phoneToken != token, !legacyFallbackEnabled else {
                    send(["type": "revoked", "ok": false, "error": "A scoped Tandem pairing is required."], to: peer)
                    return
                }
                let replacement = CompanionJSON.token()
                do {
                    try persistRevocation(phoneToken, replacement)
                } catch {
                    send(["type": "revoked", "ok": false, "error": error.localizedDescription], to: peer)
                    return
                }
                phoneToken = replacement
                pairingCode = nil
                pushToken = nil
                wakeRequestedAt = nil
                if let queued = queuedUnlock {
                    queuedUnlock = nil
                    pending.removeValue(forKey: queued.id)
                    send(["type": "result", "id": queued.id, "ok": false, "error": "Pairing revoked."], to: queued.control)
                }
                if let phone { close(phone) }
                log("Pairing code invalidated by revocation")
                do {
                    if FileManager.default.fileExists(atPath: pushTokenURL.path) {
                        try FileManager.default.removeItem(at: pushTokenURL)
                    }
                    send(["type": "revoked", "ok": true], to: peer)
                } catch {
                    send(["type": "revoked", "ok": false, "error": "Pairing revoked but the saved wake registration could not be cleared."], to: peer)
                }
            case "command":
                guard let phone else {
                    // Offline unlock: wake the phone by push and queue the
                    // command until it reconnects (P1+P2 integration).
                    let cmd = message["cmd"] as? String ?? ""
                    if (cmd == "unlock" || cmd == "unlockRequest"), wakePhone != nil, pushToken != nil, queuedUnlock == nil {
                        queueUnlock(message, control: peer)
                        return
                    }
                    var failure: [String: Any] = [
                        "type": "result", "ok": false,
                        "error": "No phone is connected to the relay."
                    ]
                    if cmd == "unlock" || cmd == "unlockRequest" { failure["error"] = offlineUnlockError() }
                    if let id = message["id"] { failure["id"] = id }
                    send(failure, to: peer)
                    return
                }
                if let id = message["id"] as? String {
                    pending[id] = PendingCommand(control: peer, sentAt: Date())
                    schedulePendingDeadline(id: id, message: message)
                }
                send(message, to: phone)
            case "wake":
                wakeRequested(from: peer)
            case "status":
                var reply: [String: Any] = [
                    "type": "statusResult",
                    "phoneConnected": phone != nil,
                    "pushTokenPresent": pushToken != nil,
                    "unlockQueued": queuedUnlock != nil
                ]
                if let device = phone?.device { reply["device"] = device }
                if let lastWakeConnectMs { reply["lastWakeConnectMs"] = lastWakeConnectMs * 1000 }
                if let lastCommandRttMs {
                    reply["lastCommandRttMs"] = lastCommandRttMs * 1000
                    if let lastCommandRttAt { reply["lastCommandRttAt"] = lastCommandRttAt.timeIntervalSince1970 * 1000 }
                }
                send(reply, to: peer)
            case "ping":
                send(["type": "pong"], to: peer)
            default:
                break
            }
        default:
            break
        }
    }

    private func hello(_ message: [String: Any], from peer: Peer) {
        let role = message["role"] as? String ?? "phone"
        let device = message["device"] as? [String: Any]
        if let token = message["pushToken"] as? String, !token.isEmpty {
            peer.pushToken = token
        }
        // No legacy token-in-hello path: everyone answers the challenge,
        // and the relay proves itself in the challenge (mutual auth).
        guard let clientNonce = message["nonce"] as? String, !clientNonce.isEmpty else {
            return reject(peer)
        }
        let serverNonce = CompanionJSON.token()
        peer.pendingRole = role
        peer.pendingDevice = device
        peer.clientNonce = clientNonce
        peer.serverNonce = serverNonce
        var challenge: [String: Any] = [
            "type": "challenge", "nonce": serverNonce,
            "proof": CompanionAuth.serverProof(token: token(forRole: role), clientNonce: clientNonce, serverNonce: serverNonce)
        ]
        if role == "phone", legacyFallbackEnabled, phoneToken != token {
            // Migration: a pre-scoping phone proves with the master token.
            challenge["proofLegacy"] = CompanionAuth.serverProof(
                token: token, clientNonce: clientNonce, serverNonce: serverNonce
            )
        }
        send(challenge, to: peer)
    }

    private func authenticate(_ message: [String: Any], from peer: Peer) {
        guard let serverNonce = peer.serverNonce,
              let clientNonce = peer.clientNonce,
              let role = peer.pendingRole,
              let proof = message["proof"] as? String
        else { return reject(peer) }
        let primary = CompanionAuth.proof(
            token: token(forRole: role), serverNonce: serverNonce, clientNonce: clientNonce, role: role
        )
        if CompanionJSON.secureEquals(proof, primary) {
            peer.sessionToken = token(forRole: role)
        } else if role == "phone", legacyFallbackEnabled, phoneToken != token,
                  CompanionJSON.secureEquals(
                    proof,
                    CompanionAuth.proof(token: token, serverNonce: serverNonce, clientNonce: clientNonce, role: role)
                  ) {
            // Migration fallback (pre-scoping paired phone). Retire by
            // re-pairing the phone so it holds the scoped credential.
            peer.sessionToken = token
            log("Phone authenticated with migrated master token (re-pair to scope it)")
        } else {
            return reject(peer)
        }
        complete(peer, role: role, device: peer.pendingDevice)
    }

    private func complete(_ peer: Peer, role: String, device: [String: Any]?) {
        peer.role = role
        let sessionKey: SymmetricKey? = {
            guard let serverNonce = peer.serverNonce, let clientNonce = peer.clientNonce else { return nil }
            return CompanionAuth.sessionKey(
                token: peer.sessionToken ?? token(forRole: role),
                serverNonce: serverNonce, clientNonce: clientNonce
            )
        }()
        peer.serverNonce = nil
        peer.clientNonce = nil
        if role == "phone" {
            // Resolve old requests before installing the replacement. A cancelled
            // socket can still have queued receive callbacks.
            if let previous = phone { close(previous) }
            phone = peer
            peer.device = device
            let model = (device?["model"] as? String) ?? "Android"
            log("Phone connected: \(model)")
            if let token = peer.pushToken, !token.isEmpty {
                storePushToken(token)
            }
            if let wakeRequestedAt {
                lastWakeConnectMs = Date().timeIntervalSince(wakeRequestedAt)
                self.wakeRequestedAt = nil
                log("Push-to-connected: \(Int(lastWakeConnectMs! * 1000)) ms")
            }
        } else {
            controls[ObjectIdentifier(peer)] = peer
            log("Control client connected")
        }
        var welcome: [String: Any] = ["type": "welcome", "role": role]
        if role == "phone", onScreen != nil { welcome["screenVideo"] = true }
        send(welcome, to: peer)
        // From here on everything is encrypted under the session key.
        peer.sessionKey = sessionKey
        // Flush AFTER welcome: the phone expects welcome as its first line
        // after auth, and a command arriving first breaks its handshake.
        if role == "phone", let queued = queuedUnlock {
            queuedUnlock = nil
            pending[queued.id] = PendingCommand(control: queued.control, sentAt: Date())
            schedulePendingDeadline(id: queued.id, message: queued.message)
            log("Forwarding queued unlock to reconnected phone")
            send(queued.message, to: peer)
        }
    }

    /// Loopback, RFC1918 and CGNAT (tailnet) local endpoints only.
    private static func isAllowedLocalEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        let text: String
        switch host {
        case .ipv4(let address): text = address.debugDescription
        case .ipv6(let address): text = address.debugDescription
        case .name(let name, _): text = name
        @unknown default: return false
        }
        if text == "localhost" || text == "::1" || text.hasPrefix("127.") { return true }
        let parts = text.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if text.hasPrefix("100.") && (64...127).contains(parts[1]) { return true }
        return false
    }

    private func pairHello(_ message: [String: Any], from peer: Peer) {
        guard let pairingCode, !pairingCode.isEmpty,
              let clientNonce = message["nonce"] as? String, !clientNonce.isEmpty
        else {
            sendThenClose(["type": "pairError", "error": "Pairing is not enabled on this relay."], to: peer)
            return
        }
        if let expiry = pairingExpiresAt, Date() > expiry {
            sendThenClose(["type": "pairError", "error": "Pairing code expired. Restart the relay for a new one."], to: peer)
            return
        }
        if let last = lastPairAttemptAt, Date().timeIntervalSince(last) < 1 {
            send(["type": "pairError", "error": "Too many attempts; wait a moment."], to: peer)
            return
        }
        // pairHello counts toward the same global budget: each call hands
        // out an offline-verifiable proof sample and costs a PBKDF2.
        lastPairAttemptAt = Date()
        pairingAttemptsTotal += 1
        if pairingAttemptsTotal > 10 {
            self.pairingCode = nil
            log("Pairing code invalidated after too many attempts")
            sendThenClose(["type": "pairError", "error": "Pairing code invalidated after too many attempts."], to: peer)
            return
        }
        let serverNonce = CompanionJSON.token()
        peer.pairServerNonce = serverNonce
        peer.clientNonce = clientNonce
        // PBKDF2-200k off the serial queue so pairing attempts cannot stall
        // command traffic for everyone else.
        Task.detached { [weak self] in
            let derived = CompanionAuth.pairingDerivedKey(
                code: pairingCode, clientNonce: clientNonce, serverNonce: serverNonce
            )
            let proofData = HMAC<SHA256>.authenticationCode(for: Data("pair-relay-proof".utf8), using: derived)
            let proof = proofData.map { String(format: "%02x", $0) }.joined()
            self?.queue.async { [weak self] in
                self?.send(["type": "pairChallenge", "nonce": serverNonce, "proof": proof], to: peer)
            }
        }
    }

    /// One short code pairs a phone without typing a host, port, or token.
    /// The code is verified inside an encrypted exchange whose key comes
    /// from the code itself: a rogue responder without the code can
    /// neither prove itself nor harvest the issued phone token.
    private func pair(_ message: [String: Any], from peer: Peer) {
        guard let pairingCode, !pairingCode.isEmpty else {
            send(["type": "pairError", "error": "Pairing is not enabled on this relay."], to: peer)
            close(peer)
            return
        }
        if let expiry = pairingExpiresAt, Date() > expiry {
            self.pairingCode = nil
            send(["type": "pairError", "error": "Pairing code expired. Restart the relay for a new one."], to: peer)
            close(peer)
            return
        }
        // Rate limit + budget live in pairHello (one attempt = hello+pair);
        // re-checking here would false-trigger against our own hello.
        peer.pairAttempts += 1
        func fail(_ text: String) {
            if pairingAttemptsTotal >= 10 {
                self.pairingCode = nil
                log("Pairing code invalidated after too many attempts")
                sendThenClose(["type": "pairError", "error": text], to: peer)
            } else if peer.pairAttempts >= 3 {
                sendThenClose(["type": "pairError", "error": text], to: peer)
            } else {
                send(["type": "pairError", "error": text], to: peer)
            }
        }
        guard let serverNonce = peer.pairServerNonce, let clientNonce = peer.clientNonce,
              let data = message["data"] as? String
        else {
            return fail("Start pairing with pairHello first.")
        }
        let derived = CompanionAuth.pairingDerivedKey(code: pairingCode, clientNonce: clientNonce, serverNonce: serverNonce)
        let sessionKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("pair-session".utf8), using: derived)))
        guard let plain = try? CompanionAuth.open(data, key: sessionKey),
              let inner = try? CompanionJSON.object(from: plain),
              let supplied = inner["code"] as? String,
              CompanionJSON.secureEquals(supplied, pairingCode)
        else {
            return fail("Wrong pairing code.")
        }
        log("Paired a phone with the pairing code")
        self.pairingCode = nil  // one-time code
        legacyFallbackEnabled = false // scoped credential issued; retire fallback
        onPhoneTokenIssued?()
        guard let replyData = try? CompanionAuth.seal(
            CompanionJSON.lineNoNewline(["token": phoneToken]), key: sessionKey
        ) else { return }
        send(["type": "paired", "data": replyData], to: peer)
    }

    private func reject(_ peer: Peer) {
        log("Rejected a connection with a bad token")
        sendThenClose(["type": "error", "error": "Bad token"], to: peer)
    }

    /// Sends a final message and closes only after it has actually been
    /// handed to the transport (immediate cancel can discard async sends).
    private func sendThenClose(_ object: [String: Any], to peer: Peer) {
        guard let data = try? CompanionJSON.line(object) else {
            close(peer)
            return
        }
        peer.connection.send(content: data, completion: .contentProcessed { [weak self, weak peer] _ in
            guard let self, let peer else { return }
            self.queue.async { self.close(peer) }
        })
    }

    // MARK: - Wake on push

    private func offlineUnlockError() -> String {
        if wakePhone == nil {
            return "No phone is connected, and FCM wake is not configured on this relay " +
                "(missing service-account key), so it cannot be woken."
        }
        if pushToken == nil {
            return "No phone is connected, and the phone has not registered a push token yet."
        }
        if queuedUnlock != nil {
            return "An unlock request is already queued waiting for the phone to wake."
        }
        return "No phone is connected to the relay."
    }

    private func storePushToken(_ token: String) {
        pushToken = token
        let directory = pushTokenURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? Data(token.utf8).write(to: pushTokenURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pushTokenURL.path)
    }

    private func sendWakeNow() {
        guard let wakePhone, let token = pushToken else { return }
        wakeRequestedAt = Date()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await wakePhone(token)
                self.queue.async { self.log("Wake push sent") }
            } catch {
                self.queue.async { self.log("Wake push failed: \(error.localizedDescription)") }
            }
        }
    }

    private func wakeRequested(from peer: Peer) {
        if phone != nil {
            send(["type": "wakeResult", "ok": true, "alreadyConnected": true], to: peer)
            return
        }
        guard wakePhone != nil, pushToken != nil else {
            send([
                "type": "wakeResult", "ok": false,
                "error": offlineUnlockError()
            ], to: peer)
            return
        }
        wakeRequestedAt = Date()
        // Reply after the send settles: FCM accepts (or errors) in ~1 s.
        let token = pushToken ?? ""
        let handler = wakePhone
        let control = peer
        Task { [weak self] in
            guard let self else { return }
            do {
                try await handler?(token)
                self.queue.async {
                    self.send(["type": "wakeResult", "ok": true, "pushSent": true], to: control)
                }
            } catch {
                self.queue.async {
                    self.send([
                        "type": "wakeResult", "ok": false,
                        "error": error.localizedDescription
                    ], to: control)
                }
            }
        }
    }

    private func queueUnlock(_ message: [String: Any], control: Peer) {
        let id = message["id"] as? String ?? UUID().uuidString.lowercased()
        queuedUnlock = QueuedUnlock(message: message, control: control, id: id)
        pending[id] = PendingCommand(control: control, sentAt: Date())
        log("Phone offline; waking by push and queueing unlock")
        sendWakeNow()
        let grace = wakeGrace
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((grace + 15) * 1_000_000_000))
            self?.queue.async { self?.expireQueuedUnlock(id: id) }
        }
    }

    private func expireQueuedUnlock(id: String) {
        guard let queued = queuedUnlock, queued.id == id else { return }
        queuedUnlock = nil
        pending.removeValue(forKey: id)
        log("Queued unlock timed out waiting for the phone to wake")
        send([
            "type": "result", "id": id, "ok": false,
            "error": "timeout: phone did not wake and reconnect within \(Int(wakeGrace + 15))s of the push."
        ], to: queued.control)
    }

    /// Per-command deadline budget (seconds) before the relay gives up
    /// waiting for the phone and answers the control client with a timeout.
    private func pendingTimeout(for message: [String: Any]) -> TimeInterval {
        switch message["cmd"] as? String ?? "" {
        case "unlock", "unlockRequest":
            return 660
        case "act":
            return 150
        case "wait":
            let args = message["args"] as? [String: Any]
            let requested = (args?["timeout"] as? NSNumber)?.doubleValue ?? 15
            return requested + 20
        default:
            return 35
        }
    }

    private func schedulePendingDeadline(id: String, message: [String: Any]) {
        let budget = pendingTimeout(for: message)
        let cmd = message["cmd"] as? String ?? "command"
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
            self?.queue.async { self?.expirePending(id: id, cmd: cmd, budget: budget) }
        }
    }

    private func expirePending(id: String, cmd: String, budget: TimeInterval) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        send([
            "type": "result", "id": id, "ok": false,
            "error": "timeout: phone did not answer \(cmd) within \(Int(budget))s."
        ], to: entry.control)
    }

    private func send(_ object: [String: Any], to peer: Peer) {
        var outgoing = object
        if let key = peer.sessionKey, object["type"] as? String != "enc" {
            guard let plain = try? JSONSerialization.data(withJSONObject: object),
                  let sealed = try? CompanionAuth.seal(plain, key: key)
            else { return }
            outgoing = ["type": "enc", "data": sealed]
        }
        guard let data = try? CompanionJSON.line(outgoing) else { return }
        // A failed send to the phone means the peer is gone even if the
        // socket has not noticed yet: drop it so pending commands fail
        // fast instead of hanging until heartbeat staleness (90 s).
        peer.connection.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer, error != nil else { return }
            self.close(peer)
        })
    }

    private func close(_ peer: Peer) {
        if phone === peer {
            phone = nil
            log("Phone disconnected")
            onScreen?(.ended)
            let stranded = pending
            pending.removeAll()
            for (id, entry) in stranded {
                send(
                    ["type": "result", "id": id, "ok": false, "error": "Phone disconnected."],
                    to: entry.control
                )
            }
        }
        if queuedUnlock?.control === peer { queuedUnlock = nil }
        // Drop this control peer's outstanding commands so they cannot
        // linger (or be answered to a dead socket) forever.
        let mine = pending.filter { $0.value.control === peer }
        for id in mine.keys { pending.removeValue(forKey: id) }
        controls.removeValue(forKey: ObjectIdentifier(peer))
        peers.removeValue(forKey: ObjectIdentifier(peer))
        peer.connection.cancel()
    }
}

// MARK: - Control client

/// A one-shot client for the relay's local control socket.
public final class CompanionControlClient {
    private final class ResumeFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func take() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    final class LineConnection: @unchecked Sendable {
        let connection: NWConnection
        let queue = DispatchQueue(label: "motomirror.companion.control")
        var buffer = Data()
        var lines: [String] = []
        var waiter: CheckedContinuation<String?, Never>?
        var waiterID: UUID?
        var closed = false
        var sessionKey: SymmetricKey?

        init(host: String, port: UInt16) {
            connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: port) ?? .any,
                using: .tcp
            )
        }

        func connect(timeout: TimeInterval = 5) async throws {
            let resumed = ResumeFlag()
            try await withCheckedThrowingContinuation { continuation in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if resumed.take() { continuation.resume() }
                    case .failed(let error):
                        if resumed.take() { continuation.resume(throwing: error) }
                    case .cancelled:
                        if resumed.take() {
                            continuation.resume(
                                throwing: MotoMirrorError.invalidInput("Connection cancelled.")
                            )
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    if resumed.take() {
                        continuation.resume(
                            throwing: MotoMirrorError.timeout(executable: "relay connect")
                        )
                    }
                }
            }
            receive()
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.drain()
                }
                if isComplete || error != nil {
                    self.finishLines()
                } else {
                    self.receive()
                }
            }
        }

        private func drain() {
            while let newline = buffer.firstIndex(of: 0x0A) {
                var line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                if let sessionKey {
                    let wrapper = try? CompanionJSON.object(from: Data(line.utf8))
                    if wrapper?["type"] as? String == "enc" {
                        guard let data = wrapper?["data"] as? String,
                              let plain = try? CompanionAuth.open(data, key: sessionKey)
                        else {
                            finishLines()
                            return
                        }
                        line = String(decoding: plain, as: UTF8.self)
                    } else {
                        // Post-handshake traffic is encrypted only; the key
                        // is installed after welcome, so any plaintext frame
                        // from here on is forged — drop the connection.
                        finishLines()
                        return
                    }
                }
                if let waiter {
                    self.waiter = nil
                    self.waiterID = nil
                    waiter.resume(returning: line)
                } else {
                    lines.append(line)
                }
            }
        }

        private func finishLines() {
            closed = true
            if let waiter {
                self.waiter = nil
                self.waiterID = nil
                waiter.resume(returning: nil)
            }
        }

        func send(_ object: [String: Any]) throws {
            var outgoing = object
            if let sessionKey, object["type"] as? String != "enc" {
                let plain = try JSONSerialization.data(withJSONObject: object)
                outgoing = ["type": "enc", "data": try CompanionAuth.seal(plain, key: sessionKey)]
            }
            let data = try CompanionJSON.line(outgoing)
            connection.send(content: data, completion: .contentProcessed { _ in })
        }

        func nextLine(timeout: TimeInterval = 15) async -> String? {
            // All buffer/waiter state is confined to the connection queue;
            // hop there instead of racing the receive callback.
            return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(returning: nil)
                        return
                    }
                    if !self.lines.isEmpty {
                        continuation.resume(returning: self.lines.removeFirst())
                        return
                    }
                    if self.closed {
                        continuation.resume(returning: nil)
                        return
                    }
                    let token = UUID()
                    self.waiter = continuation
                    self.waiterID = token
                    self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        // Identity check: a stale timer must never steal a
                        // later waiter's continuation.
                        guard let self, let waiter = self.waiter, self.waiterID == token else { return }
                        self.waiter = nil
                        self.waiterID = nil
                        waiter.resume(returning: nil)
                    }
                }
            }
        }

        func close() {
            connection.cancel()
        }
    }

    public init() {}

    private static func authenticate(
        _ connection: LineConnection, config: CompanionConfig
    ) async throws {
        let clientNonce = CompanionJSON.token()
        try connection.send(["type": "hello", "role": "control", "nonce": clientNonce])
        guard let challengeLine = await connection.nextLine(),
              let challenge = try? CompanionJSON.object(from: Data(challengeLine.utf8)),
              challenge["type"] as? String == "challenge",
              let serverNonce = challenge["nonce"] as? String
        else {
            throw MotoMirrorError.invalidInput("The relay rejected this control connection.")
        }
        // Mutual auth: the relay must prove knowledge of the token first.
        let expectedServerProof = CompanionAuth.serverProof(
            token: config.token, clientNonce: clientNonce, serverNonce: serverNonce
        )
        guard let relayProof = challenge["proof"] as? String,
              CompanionJSON.secureEquals(relayProof, expectedServerProof)
        else {
            throw MotoMirrorError.invalidInput(
                "Relay authentication failed: the relay did not prove knowledge of the token. " +
                "Refusing to send credentials to an unverified endpoint."
            )
        }
        try connection.send([
            "type": "auth",
            "proof": CompanionAuth.proof(
                token: config.token,
                serverNonce: serverNonce,
                clientNonce: clientNonce,
                role: "control"
            )
        ])
        guard let welcome = await connection.nextLine(),
              let object = try? CompanionJSON.object(from: Data(welcome.utf8)),
              object["type"] as? String == "welcome"
        else {
            throw MotoMirrorError.invalidInput("The relay rejected this control connection.")
        }
        let derivedKey = CompanionAuth.sessionKey(
            token: config.token, serverNonce: serverNonce, clientNonce: clientNonce
        )
        // Synchronous hop: the very next send must already encrypt, and
        // the drain must already decrypt — an async assignment loses
        // that race and the relay drops the plaintext frame.
        connection.queue.sync { connection.sessionKey = derivedKey }
    }

    /// A persistent authenticated (and encrypted) control connection.
    /// Reused by ping/wait-unlock/MCP so loops don't pay a fresh
    /// TCP+auth handshake per call.
    public final class Session: @unchecked Sendable {
        private let connection: LineConnection
        private let config: CompanionConfig

        private init(connection: LineConnection, config: CompanionConfig) {
            self.connection = connection
            self.config = config
        }

        public static func connect(config: CompanionConfig) async throws -> Session {
            let connection = LineConnection(host: config.host, port: UInt16(config.port))
            try await connection.connect()
            do {
                try await authenticate(connection, config: config)
            } catch {
                connection.close()
                throw error
            }
            return Session(connection: connection, config: config)
        }

        public func close() {
            connection.close()
        }

        public func send(_ command: CompanionCommand, timeout: TimeInterval = 30) async throws -> CompanionResponse {
            try connection.send(command.message)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                guard let line = await connection.nextLine(timeout: max(1, deadline.timeIntervalSinceNow)),
                      let reply = try? CompanionJSON.object(from: Data(line.utf8))
                else { break }
                if reply["id"] as? String == command.id {
                    return CompanionResponse.from(reply)
                }
            }
            throw MotoMirrorError.timeout(executable: "companion \(command.cmd)")
        }

        public func status() async throws -> [String: Any] {
            try connection.send(["type": "status"])
            guard let line = await connection.nextLine(),
                  let reply = try? CompanionJSON.object(from: Data(line.utf8))
            else {
                throw MotoMirrorError.timeout(executable: "relay status")
            }
            return reply
        }
    }

    public static func status(config: CompanionConfig) async throws -> [String: Any] {
        let connection = LineConnection(host: config.host, port: UInt16(config.port))
        try await connection.connect()
        defer { connection.close() }
        try await authenticate(connection, config: config)
        try connection.send(["type": "status"])
        guard let line = await connection.nextLine(),
              let reply = try? CompanionJSON.object(from: Data(line.utf8))
        else {
            throw MotoMirrorError.timeout(executable: "relay status")
        }
        return reply
    }

    public static func revokePhone(config: CompanionConfig) async throws {
        let connection = LineConnection(host: config.host, port: UInt16(config.port))
        try await connection.connect()
        defer { connection.close() }
        try await authenticate(connection, config: config)
        try connection.send(["type": "revokePhone"])
        guard let line = await connection.nextLine(timeout: 5),
              let reply = try? CompanionJSON.object(from: Data(line.utf8)),
              reply["type"] as? String == "revoked" else {
            throw MotoMirrorError.timeout(executable: "relay revocation")
        }
        guard reply["ok"] as? Bool == true else {
            throw MotoMirrorError.invalidInput(reply["error"] as? String ?? "Revocation failed.")
        }
    }

    /// Asks the relay to wake the phone by push. Returns the relay's
    /// wakeResult object (ok / alreadyConnected / pushSent / error).
    public static func wake(config: CompanionConfig, timeout: TimeInterval = 20) async throws -> [String: Any] {
        let connection = LineConnection(host: config.host, port: UInt16(config.port))
        try await connection.connect()
        defer { connection.close() }
        try await authenticate(connection, config: config)
        try connection.send(["type": "wake"])
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let line = await connection.nextLine(timeout: max(1, deadline.timeIntervalSinceNow)),
                  let reply = try? CompanionJSON.object(from: Data(line.utf8))
            else { break }
            if reply["type"] as? String == "wakeResult" {
                return reply
            }
        }
        throw MotoMirrorError.timeout(executable: "relay wake")
    }

    public static func send(
        _ command: CompanionCommand,
        config: CompanionConfig,
        timeout: TimeInterval = 30
    ) async throws -> CompanionResponse {
        let connection = LineConnection(host: config.host, port: UInt16(config.port))
        try await connection.connect()
        defer { connection.close() }
        try await authenticate(connection, config: config)
        try connection.send(command.message)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let line = await connection.nextLine(timeout: max(1, deadline.timeIntervalSinceNow)),
                  let reply = try? CompanionJSON.object(from: Data(line.utf8))
            else {
                break
            }
            if reply["id"] as? String == command.id {
                return CompanionResponse.from(reply)
            }
        }
        throw MotoMirrorError.timeout(executable: "companion \(command.cmd)")
    }
}
