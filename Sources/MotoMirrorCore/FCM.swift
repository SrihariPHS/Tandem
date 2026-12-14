import Foundation

// MARK: - Firebase Cloud Messaging (wake-on-push sender)
//
// The companion app idles with no persistent connection and is woken by a
// high-priority FCM data message, Find-My-Device style. This sender uses
// the FCM HTTP v1 API: a service-account JSON key mints a short-lived OAuth
// token (RS256 JWT signed with openssl, no extra dependencies), then one
// POST per wake. Without the key file every entry point fails cleanly with
// "FCM is not configured" instead of pretending a push was sent.

public struct FCMServiceAccount: Codable, Equatable, Sendable {
    public let type: String
    public let projectID: String
    public let privateKeyID: String?
    public let privateKey: String
    public let clientEmail: String
    public let clientID: String?
    public let authURI: String?
    public let tokenURI: String?
    public let authProviderX509CertURL: String?
    public let clientX509CertURL: String?

    public init(
        type: String,
        projectID: String,
        privateKeyID: String?,
        privateKey: String,
        clientEmail: String,
        clientID: String?,
        authURI: String?,
        tokenURI: String?,
        authProviderX509CertURL: String?,
        clientX509CertURL: String?
    ) {
        self.type = type
        self.projectID = projectID
        self.privateKeyID = privateKeyID
        self.privateKey = privateKey
        self.clientEmail = clientEmail
        self.clientID = clientID
        self.authURI = authURI
        self.tokenURI = tokenURI
        self.authProviderX509CertURL = authProviderX509CertURL
        self.clientX509CertURL = clientX509CertURL
    }

    enum CodingKeys: String, CodingKey {
        case type
        case projectID = "project_id"
        case privateKeyID = "private_key_id"
        case privateKey = "private_key"
        case clientEmail = "client_email"
        case clientID = "client_id"
        case authURI = "auth_uri"
        case tokenURI = "token_uri"
        case authProviderX509CertURL = "auth_provider_x509_cert_url"
        case clientX509CertURL = "client_x509_cert_url"
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/tandem/fcm-service-account.json")
    }

    public static func load(from url: URL = FCMServiceAccount.defaultURL) throws -> FCMServiceAccount {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MotoMirrorError.invalidInput(
                "FCM is not configured: no service-account key at \(url.path). " +
                "Add the Firebase service-account JSON there to enable wake-on-push."
            )
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 != 0 {
            throw MotoMirrorError.invalidInput(
                "FCM service-account key at \(url.path) is accessible by group/others " +
                "(mode \(String(mode, radix: 8))). Run: chmod 600 \(url.path)"
            )
        }
        let data = try Data(contentsOf: url)
        let account = try JSONDecoder().decode(FCMServiceAccount.self, from: data)
        guard account.type == "service_account", !account.projectID.isEmpty,
              !account.privateKey.isEmpty, !account.clientEmail.isEmpty
        else {
            throw MotoMirrorError.parseFailure("FCM service-account file at \(url.path) is incomplete.")
        }
        return account
    }

    public var oauthTokenURL: String {
        tokenURI ?? "https://oauth2.googleapis.com/token"
    }
}

/// RS256 JWT used to mint an FCM OAuth access token.
public enum FCMJWT {
    public static let scope = "https://www.googleapis.com/auth/firebase.messaging"

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// header.payload (base64url), ready to sign.
    public static func signingInput(account: FCMServiceAccount, now: Date = Date()) -> String {
        let header: [String: Any] = ["alg": "RS256", "typ": "JWT"]
        let iat = Int(now.timeIntervalSince1970)
        let claims: [String: Any] = [
            "iss": account.clientEmail,
            "sub": account.clientEmail,
            "aud": account.oauthTokenURL,
            "iat": iat,
            "exp": iat + 3600,
            "scope": scope
        ]
        func encode(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return base64URL(data)
        }
        return encode(header) + "." + encode(claims)
    }

    /// Signs with the account's PEM key via openssl; returns the full JWT.
    public static func signed(account: FCMServiceAccount, now: Date = Date()) throws -> String {
        let input = signingInput(account: account, now: now)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("motomirror-fcm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        // The PEM arrives with literal \n escapes in JSON; decoded already.
        let keyURL = directory.appendingPathComponent("key.pem")
        let claimsURL = directory.appendingPathComponent("claims.txt")
        let signatureURL = directory.appendingPathComponent("sig.bin")
        try Data(account.privateKey.utf8).write(to: keyURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: keyURL.path
        )
        try Data(input.utf8).write(to: claimsURL, options: .atomic)

        let openssl = URL(fileURLWithPath: "/usr/bin/openssl")
        guard FileManager.default.isExecutableFile(atPath: openssl.path) else {
            throw MotoMirrorError.toolMissing("openssl (needed to sign the FCM service-account JWT)")
        }
        // ProcessRunner has no stdin; run openssl file-to-file synchronously.
        let process = Process()
        process.executableURL = openssl
        process.arguments = [
            "dgst", "-sha256", "-sign", keyURL.path,
            "-out", signatureURL.path, claimsURL.path
        ]
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let err = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw MotoMirrorError.commandFailed(
                executable: "openssl dgst", code: process.terminationStatus, stderr: err
            )
        }
        let signature = try Data(contentsOf: signatureURL)
        return input + "." + base64URL(signature)
    }
}

public final class FCMClient: @unchecked Sendable {
    public let account: FCMServiceAccount
    private let session: URLSession
    private let lock = NSLock()
    private var cachedToken: String?
    private var cachedTokenExpiresAt: Date?

    public init(account: FCMServiceAccount, session: URLSession = .shared) {
        self.account = account
        self.session = session
    }

    public static func load(from url: URL = FCMServiceAccount.defaultURL) throws -> FCMClient {
        FCMClient(account: try FCMServiceAccount.load(from: url))
    }

    /// Exchanges the signed JWT for an OAuth access token. Cached until
    /// 5 minutes before expiry so repeated wakes cost one POST, not a
    /// fresh openssl signing + token exchange each time.
    public func accessToken() async throws -> String {
        if let token = lock.withLock({ () -> String? in
            guard let expires = cachedTokenExpiresAt, expires.timeIntervalSinceNow > 300 else { return nil }
            return cachedToken
        }) { return token }
        let jwt = try FCMJWT.signed(account: account)
        guard let tokenURL = URL(string: account.oauthTokenURL) else {
            throw MotoMirrorError.parseFailure("FCM service account has an invalid token_uri.")
        }
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=\(jwt)"
        request.httpBody = Data(form.utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["access_token"] as? String
        else {
            // (error reproduced below)
            let detail = String(decoding: data, as: UTF8.self)
            throw MotoMirrorError.commandFailed(
                executable: "FCM OAuth token exchange",
                code: Int32((response as? HTTPURLResponse)?.statusCode ?? -1),
                stderr: detail
            )
        }
        let expiresIn = (object["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        lock.withLock {
            cachedToken = token
            cachedTokenExpiresAt = Date().addingTimeInterval(expiresIn)
        }
        return token
    }

    /// Sends one high-priority wake data message. Returns the FCM message id.
    public func sendWake(deviceToken: String, action: String = "wake") async throws -> String {
        let token = try await accessToken()
        let sentAtMs = Int(Date().timeIntervalSince1970 * 1000)
        let payload: [String: Any] = [
            "message": [
                "token": deviceToken,
                "data": ["action": action, "sentAt": String(sentAtMs)],
                "android": [
                    "priority": "high",
                    "ttl": "60s",
                    "collapse_key": "wake"
                ]
            ]
        ]
        guard let sendURL = URL(string: "https://fcm.googleapis.com/v1/projects/\(account.projectID)/messages:send") else {
            throw MotoMirrorError.parseFailure("Invalid FCM project id \(account.projectID).")
        }
        var request = URLRequest(url: sendURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = object["name"] as? String
        else {
            let detail = String(decoding: data, as: UTF8.self)
            throw MotoMirrorError.commandFailed(
                executable: "FCM send",
                code: Int32((response as? HTTPURLResponse)?.statusCode ?? -1),
                stderr: detail
            )
        }
        return message
    }
}
