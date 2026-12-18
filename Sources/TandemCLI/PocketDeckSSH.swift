import Foundation
import MotoMirrorCore

/// Run the paired PocketDeck client where its credentials already live.
/// SSH carries JSON on stdin. No phone-supplied text becomes shell syntax.
enum PocketDeckSSH {
    static var destination: String? { ProcessInfo.processInfo.environment["TANDEM_POCKETDECK_SSH"] }

    static func run(_ arguments: [String], timeout: TimeInterval = 180) async throws -> ProcessDataOutput {
        guard let host = destination, host.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]*$"#, options: .regularExpression) != nil else {
            throw CLIError.usage("Set TANDEM_POCKETDECK_SSH to a trusted SSH host alias.")
        }
        let remote = """
        /usr/bin/python3 -c 'import os,sys,json
        client=os.path.expanduser("~/.local/bin/motomirrorctl")
        os.execv(client,[client,"companion"]+json.load(sys.stdin))'
        """
        return try await ProcessRunner().runData(
            URL(fileURLWithPath: "/usr/bin/ssh"), input: JSONEncoder().encode(arguments),
            arguments: ["-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                        "-oClearAllForwardings=yes", "-oForwardAgent=no", "-oConnectTimeout=6",
                        "-oServerAliveInterval=10", "-oServerAliveCountMax=2", host, remote],
            timeout: timeout + 10)
    }

    static func json(_ arguments: [String], timeout: TimeInterval = 30) async throws -> [String: Any] {
        let output = try await run(arguments + ["--json"], timeout: timeout)
        guard output.status == 0 || output.status == 1,
              let object = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any] else {
            throw CLIError.failure(output.stderr.isEmpty ? "PocketDeck returned no reply. Check the SSH host and relay." : output.stderr)
        }
        return object
    }

    static func command(_ command: String, payload: String, timeout: TimeInterval) async throws -> CompanionResponse {
        let result = try await json(["call", command, "--args", payload, "--timeout", String(timeout)], timeout: timeout)
        return CompanionResponse.from(result)
    }
}
