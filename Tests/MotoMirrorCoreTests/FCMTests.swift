import XCTest
@testable import MotoMirrorCore

final class FCMTests: XCTestCase {
    private var fixture: FCMServiceAccount {
        FCMServiceAccount(
            type: "service_account",
            projectID: "motomirror-companion",
            privateKeyID: "abc123",
            privateKey: "-----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY-----\n",
            clientEmail: "firebase-admin@motomirror-companion.iam.gserviceaccount.com",
            clientID: "1234567890",
            authURI: "https://accounts.google.com/o/oauth2/auth",
            tokenURI: "https://oauth2.googleapis.com/token",
            authProviderX509CertURL: "https://www.googleapis.com/oauth2/v1/certs",
            clientX509CertURL: "https://www.googleapis.com/robot/v1/metadata/x509/x"
        )
    }

    func testServiceAccountDecodesSnakeCaseKeys() throws {
        let json = #"""
        {
          "type": "service_account",
          "project_id": "motomirror-companion",
          "private_key_id": "abc123",
          "private_key": "-----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY-----\n",
          "client_email": "firebase-admin@motomirror-companion.iam.gserviceaccount.com",
          "client_id": "1234567890",
          "auth_uri": "https://accounts.google.com/o/oauth2/auth",
          "token_uri": "https://oauth2.googleapis.com/token",
          "auth_provider_x509_cert_url": "https://www.googleapis.com/oauth2/v1/certs",
          "client_x509_cert_url": "https://www.googleapis.com/robot/v1/metadata/x509/x"
        }
        """#
        let decoded = try JSONDecoder().decode(FCMServiceAccount.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, fixture)
        XCTAssertEqual(decoded.oauthTokenURL, "https://oauth2.googleapis.com/token")
    }

    func testLoadMissingFileFailsCleanlyInsteadOfPretending() {
        let missing = URL(fileURLWithPath: "/tmp/motomirror-no-such-fcm-key.json")
        XCTAssertThrowsError(try FCMServiceAccount.load(from: missing)) { error in
            XCTAssertTrue(
                (error as? MotoMirrorError) == .invalidInput(
                    "FCM is not configured: no service-account key at \(missing.path). " +
                    "Add the Firebase service-account JSON there to enable wake-on-push."
                ) || error.localizedDescription.contains("FCM is not configured")
            )
        }
    }

    func testSigningInputCarriesOAuthClaims() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let input = FCMJWT.signingInput(account: fixture, now: now)
        let segments = input.split(separator: ".")
        XCTAssertEqual(segments.count, 2)
        func decode(_ segment: Substring) throws -> [String: Any] {
            var base64 = String(segment)
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            while base64.count % 4 != 0 { base64 += "=" }
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(base64Encoded: base64)!) as? [String: Any]
            )
        }
        let header = try decode(segments[0])
        XCTAssertEqual(header["alg"] as? String, "RS256")
        let claims = try decode(segments[1])
        XCTAssertEqual(claims["iss"] as? String, fixture.clientEmail)
        XCTAssertEqual(claims["aud"] as? String, fixture.oauthTokenURL)
        XCTAssertEqual(claims["scope"] as? String, FCMJWT.scope)
        XCTAssertEqual(claims["iat"] as? Int, 1_700_000_000)
        XCTAssertEqual(claims["exp"] as? Int, 1_700_003_600)
    }

    func testBase64URLIsUnpaddedAndTranslated() {
        XCTAssertEqual(FCMJWT.base64URL(Data([0xFB, 0xFF, 0xFE])), "-__-")
        XCTAssertEqual(FCMJWT.base64URL(Data("hi".utf8)), "aGk")
    }
}
