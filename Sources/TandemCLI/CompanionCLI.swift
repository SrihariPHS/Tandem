import Foundation
import MotoMirrorCore
import Network

// MARK: - Companion app control

enum CompanionCLI {
    static func run(_ arguments: [String]) async throws -> Int32 {
        guard let subcommand = arguments.first else {
            throw CLIError.usage(usage)
        }
        let rest = Array(arguments.dropFirst())
        if PocketDeckSSH.destination != nil {
            guard !["serve", "pair", "addresses", "revoke-phone"].contains(subcommand),
                  !rest.contains(where: { ["--token", "--port", "--host", "--bind-any"].contains(String($0.split(separator: "=").first ?? "")) }) else {
                throw CLIError.usage("Unset TANDEM_POCKETDECK_SSH to configure a local relay.")
            }
            // Parse shortcuts locally so screenshot paths and action files stay on the Air.
            if ["status", "wake", "ping", "benchmark", "wait-unlock", "call"].contains(subcommand) {
                let output = try await PocketDeckSSH.run(arguments)
                FileHandle.standardOutput.write(output.stdout)
                if !output.stderr.isEmpty { writeStandardError(output.stderr) }
                return output.status
            }
        }
        switch subcommand {
        case "revoke-phone":
            guard rest.isEmpty, var config = CompanionConfig.load() else {
                throw CLIError.usage("Run tandemctl companion revoke-phone on the paired relay Mac.")
            }
            config.host = "127.0.0.1"
            try await CompanionControlClient.revokePhone(config: config)
            writeStandardOutput("Phone access revoked. Restart the relay for a new pairing code.")
            return 0
        case "serve": return try await serve(rest)
        case "addresses": return try await addresses(rest)
        case "status": return try await status(rest)
        case "wake": return try await wake(rest)
        case "benchmark": return try await benchmark(rest)
        case "call": return try await call(rest)
        case "pair": return try await pair(rest)
        case "snapshot", "state", "tap", "text", "key", "scroll", "swipe", "longpress",
             "pinch", "screenshot", "notifications", "apps", "open", "clipboard",
             "current", "wait", "volume", "media", "paste", "unlock", "unlock-request",
             "wait-unlock", "act", "ping", "awake", "release":
            return try await shortcut(subcommand, rest)
        default:
            throw CLIError.usage(usage)
        }
    }

    static let usage = """
    tandemctl companion serve [--port 8765] [--token TOKEN] [--host HOST]
                                  [--advertise auto|lan|tailscale] [--json]
    tandemctl companion addresses [--json]
    tandemctl companion revoke-phone
    tandemctl companion status [--host H] [--port P] [--token T]
    tandemctl companion pair --host H [--port P] [--token T]
    tandemctl companion call CMD [--args JSON] [--timeout SECS] [--json] [--host/--port/--token]
    tandemctl companion wait (--text T | --id ID | --desc D) [--timeout SECS]
    tandemctl companion snapshot|tap|text|key|scroll|swipe|longpress|pinch
    tandemctl companion screenshot --out PATH
    tandemctl companion notifications|apps|open|clipboard|current
    tandemctl companion volume [get|set --level N]
    tandemctl companion media [play|pause|playPause|next|previous]
    tandemctl companion paste TEXT
    tandemctl companion awake [--seconds N]|release
    tandemctl companion unlock-request [REASON] [--timeout SECONDS]
                                          [--grant-minutes N]
                                          (waits for the user; clean denied/timeout errors)
    tandemctl companion wait-unlock [--timeout SECONDS]
    tandemctl companion state [--max N] [--json]   (alias of snapshot)
    tandemctl companion act --file ACTIONS.json | --args JSON [--json]
                                          (batched actions + change report)
    tandemctl companion ping [--json]  (5 relay->phone ping RTTs, median)
    tandemctl companion wake [--json]  (FCM push-wake the phone via relay)
    tandemctl companion benchmark [--json]  (TCP connect per relay address
                                          + phone transport/RTT)
    """

    // MARK: serve

    private static func serve(_ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(
            arguments,
            valueOptions: ["port", "token", "host", "advertise", "pairing-code"],
            flagOptions: ["json", "bind-any"]
        )
        let port = try options.integer("port", default: 8765)
        guard (1...65535).contains(port) else {
            throw CLIError.usage("--port must be 1..65535.")
        }
        let existingConfig = CompanionConfig.load()
        if existingConfig == nil && FileManager.default.fileExists(atPath: CompanionConfig.fileURL.path) {
            throw CLIError.failure("Cannot read existing pairing. Check companion.json before starting the relay.")
        }
        let token = options.string("token") ?? existingConfig?.token ?? CompanionJSON.token()
        let pairingCode = options.string("pairing-code")
            ?? String(format: "%06d", Int.random(in: 0...999_999))
        // Wake-on-push only when a Firebase service-account key is present;
        // otherwise wake/unlock-while-offline fail cleanly (see STATUS.md).
        let wakePhone: CompanionRelay.WakeHandler?
        if let fcm = try? FCMClient.load() {
            wakePhone = { deviceToken in
                _ = try await fcm.sendWake(deviceToken: deviceToken, action: "wake")
            }
            writeStandardError("FCM wake-on-push enabled (project \(fcm.account.projectID))")
        } else {
            wakePhone = nil
            writeStandardError(
                "FCM wake-on-push disabled: no service-account key at \(FCMServiceAccount.defaultURL.path)"
            )
        }
        // Phone-scoped credential: persisted once, handed out at pairing.
        // The master token stays on this Mac (control clients only).
        // Migration: phones paired before scoping hold the master token;
        // the relay dual-accepts it for the phone role (see Companion.swift)
        // until the phone re-pairs and receives the scoped credential.
        let phoneToken = existingConfig?.phoneToken ?? CompanionJSON.token()
        // Legacy fallback (master token accepted for phone role) stays on
        // only until a phone pairs and receives the scoped credential.
        let legacyFallback = !(existingConfig?.phoneScopedIssued ?? false)
        let relay = CompanionRelay(
            port: UInt16(port), token: token, phoneToken: phoneToken,
            allowLegacyPhoneToken: legacyFallback,
            persistRevocation: { try CompanionConfig.rotatePhoneToken(previous: $0, replacement: $1) },
            onPhoneTokenIssued: {
                guard var current = CompanionConfig.load() else { return }
                current.phoneScopedIssued = true
                try? current.save()
            },
            restrictBindToPrivateInterfaces: !options.flags.contains("bind-any"),
            pairingCode: pairingCode,
            wakePhone: wakePhone,
            log: { message in writeStandardError(message) }
        )
        try relay.start()

        let addresses = localAddresses()
        let advertise = (options.string("advertise") ?? "auto").lowercased()
        let tailscale = addresses.first(where: isTailscaleAddress)
        let lan = addresses.first { !isTailscaleAddress($0) }
        let chosenHost: String
        switch advertise {
        case "tailscale":
            chosenHost = tailscale ?? lan ?? "127.0.0.1"
        case "lan":
            chosenHost = lan ?? tailscale ?? "127.0.0.1"
        default:
            chosenHost = lan ?? tailscale ?? "127.0.0.1"
        }
        let chosen = options.string("host") ?? chosenHost
        if advertise == "auto" || advertise == "lan", let tailscale {
            writeStandardError(
                "Tailscale address available for anywhere access: \(tailscale) "
                    + "(use --advertise tailscale)"
            )
        }
        let config = CompanionConfig(
            host: chosen, port: port, token: token, phoneToken: phoneToken,
            phoneScopedIssued: existingConfig?.phoneScopedIssued
        )
        try config.save()

        if options.flags.contains("json") {
            let payload: [String: Any] = [
                "host": chosen,
                "port": port,
                "pairingCode": pairingCode,
                "addresses": addresses,
                "config": CompanionConfig.fileURL.path
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        } else {
            writeStandardOutput("Relay listening on port \(port)")
            writeStandardOutput("Addresses: \(addresses.joined(separator: ", "))")
            writeStandardOutput("Pairing code: \(pairingCode) (one-time, 5 min, for the companion app's Pair button)")
            writeStandardOutput("Saved config (0600) to \(CompanionConfig.fileURL.path)")
            writeStandardOutput("In the companion app, tap Pair with code and enter the code above.")
        }
        while true {
            try await Task.sleep(nanoseconds: 3_600 * 1_000_000_000)
        }
    }

    // MARK: addresses

    private static func addresses(_ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(arguments, flagOptions: ["json"])
        let all = localAddresses()
        let tailscale = all.filter(isTailscaleAddress)
        let lan = all.filter { !isTailscaleAddress($0) }
        if options.flags.contains("json") {
            let payload: [String: Any] = ["all": all, "lan": lan, "tailscale": tailscale]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        } else {
            for address in all {
                writeStandardOutput("\(address)\t\(isTailscaleAddress(address) ? "tailscale" : "lan")")
            }
        }
        return 0
    }

    // MARK: control

    private static func status(_ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(arguments, valueOptions: ["host", "port", "token"], flagOptions: ["json"])
        let config = try resolveConfig(options)
        let reply = try await CompanionControlClient.status(config: config)
        if options.flags.contains("json") {
            let data = try JSONSerialization.data(withJSONObject: reply, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        } else if reply["phoneConnected"] as? Bool == true {
            let device = reply["device"] as? [String: Any] ?? [:]
            let model = device["model"] as? String ?? "phone"
            writeStandardOutput("phone connected: \(model)")
        } else {
            writeStandardOutput("relay reachable, no phone connected")
        }
        return 0
    }

    private static func pair(_ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(arguments, valueOptions: ["host", "port", "token"], flagOptions: ["json"])
        let config = try resolveConfig(options, forControl: false)
        try config.save()
        writeStandardOutput("saved \(config.host):\(config.port) to \(CompanionConfig.fileURL.path)")
        return 0
    }

    private static func call(_ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(
            arguments, valueOptions: ["args", "host", "port", "token", "timeout"], flagOptions: ["json"]
        )
        guard let command = options.positionals.first else {
            throw CLIError.usage("Use companion call CMD [--args JSON].")
        }
        let config = try resolveConfig(options)
        let response = try await CompanionControlClient.send(
            CompanionCommand(cmd: command, argsJSON: options.string("args") ?? "{}"),
            config: config,
            timeout: try options.double("timeout", default: 30)
        )
        if options.flags.contains("json") {
            let data = try JSONSerialization.data(withJSONObject: response.raw, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        } else {
            writeStandardOutput(response.text)
        }
        return response.ok ? 0 : 1
    }

    // MARK: wake & benchmark

    private static func wake(_ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(arguments, valueOptions: ["host", "port", "token"], flagOptions: ["json"])
        let config = try resolveConfig(options)
        let reply = try await CompanionControlClient.wake(config: config)
        let ok = reply["ok"] as? Bool == true
        if options.flags.contains("json") {
            let data = try JSONSerialization.data(withJSONObject: reply, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        } else if ok, reply["alreadyConnected"] as? Bool == true {
            writeStandardOutput("phone already connected")
        } else if ok {
            writeStandardOutput("wake push sent")
        } else {
            writeStandardOutput("wake failed: \(reply["error"] as? String ?? "unknown")")
        }
        return ok ? 0 : 1
    }

    private static func benchmark(_ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(arguments, valueOptions: ["host", "port", "token"], flagOptions: ["json"])
        let config = try resolveConfig(options)
        var hosts: [String] = []
        for candidate in [CompanionConfig.load()?.host ?? "", config.host] + localAddresses() {
            if !candidate.isEmpty, !hosts.contains(candidate) { hosts.append(candidate) }
        }
        var rows: [[String: Any]] = []
        for host in hosts {
            let ms = await connectMs(host: host, port: UInt16(config.port))
            let label = transportLabel(host)
            rows.append([
                "host": host, "port": config.port, "transport": label,
                "connectMs": ms as Any? ?? NSNull()
            ])
            if !options.flags.contains("json") {
                let value = ms.map { String(format: "%.1f ms", $0) } ?? "unreachable"
                writeStandardOutput("\(label)\t\(host):\(config.port)\t\(value)")
            }
        }
        var phoneInfo: [String: Any] = [:]
        var relayRttMs: Double?
        var relayRttAgeS: Double?
        if let info = try? await CompanionControlClient.send(
            CompanionCommand(cmd: "deviceInfo"), config: config, timeout: 15
        ), info.ok {
            phoneInfo = info.raw["result"] as? [String: Any] ?? [:]
            if !options.flags.contains("json") {
                let transport = phoneInfo["transport"] as? String ?? "?"
                let rtt = phoneInfo["rttMs"] as? Int ?? 0
                let connect = phoneInfo["connectMs"] as? Int ?? 0
                let wakeMs = phoneInfo["pushWakeMs"] as? Int ?? 0
                let relayRttText = relayRttMs.map { ", relay cmd rtt \(String(format: "%.1f", $0)) ms" } ?? ""
                writeStandardOutput(
                    "phone\ttransport \(transport) via \(phoneInfo["relayHost"] as? String ?? "?"):" +
                    "\(phoneInfo["relayPort"] as? Int ?? 0)\trtt \(rtt) ms (idle-probe), connect \(connect) ms" +
                    relayRttText +
                    (wakeMs > 0 ? ", last push wake \(wakeMs) ms" : "")
                )
            }
        }
        // Read relay RTT after the deviceInfo round-trip so the sample is
        // fresh (stamped when the phone answered that command).
        if let session = try? await CompanionControlClient.Session.connect(config: config) {
            if let status = try? await session.status(),
               let rtt = status["lastCommandRttMs"] as? Double {
                relayRttMs = rtt
                if let at = status["lastCommandRttAt"] as? Double {
                    relayRttAgeS = max(0, Date().timeIntervalSince1970 * 1000 - at) / 1000
                }
            }
            session.close()
        }
        if options.flags.contains("json") {
            var payload: [String: Any] = ["connects": rows, "phone": phoneInfo]
            if let relayRttMs {
                payload["relayCommandRttMs"] = relayRttMs
                if let relayRttAgeS { payload["relayCommandRttAgeS"] = relayRttAgeS }
            }
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        }
        return 0
    }

    private static func transportLabel(_ host: String) -> String {
        if isTailscaleAddress(host) { return "tailscale" }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4 {
            if parts[0] == 127 { return "lan" }
            if parts[0] == 192 && parts[1] == 168 { return "lan" }
            if parts[0] == 10 { return "lan" }
            if parts[0] == 172 && (16...31).contains(parts[1]) { return "lan" }
            return "tunnel"
        }
        return host == "localhost" ? "lan" : "tunnel"
    }

    private static func connectMs(host: String, port: UInt16) async -> Double? {
        await withCheckedContinuation { continuation in
            let started = Date()
            let connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: port) ?? .any,
                using: .tcp
            )
            let queue = DispatchQueue(label: "motomirror.benchmark")
            final class Done: @unchecked Sendable {
                private let lock = NSLock()
                private var value: Bool?
                func take(_ new: Bool) -> Bool? {
                    lock.lock(); defer { lock.unlock() }
                    if value != nil { return nil }
                    value = new
                    return new
                }
            }
            let done = Done()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if done.take(true) != nil {
                        continuation.resume(returning: Date().timeIntervalSince(started) * 1000)
                        connection.cancel()
                    }
                case .failed, .cancelled:
                    if done.take(false) != nil {
                        continuation.resume(returning: nil)
                        connection.cancel()
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) {
                if done.take(false) != nil {
                    continuation.resume(returning: nil)
                    connection.cancel()
                }
            }
        }
    }

    // MARK: shortcuts

    private static func shortcut(_ name: String, _ arguments: [String]) async throws -> Int32 {
        let options = try CommandOptions(
            arguments,
            valueOptions: [
                "host", "port", "token", "args", "timeout", "out", "max",
                "x", "y", "index", "text", "id", "desc", "duration", "scale",
                "package", "action", "level", "seconds", "format", "quality",
                "reason", "grant-minutes", "file", "eid"
            ],
            flagOptions: ["json"]
        )
        var command = "snapshot"
        var args: [String: Any] = [:]
        var clientTimeout = try options.double("timeout", default: 30)

        switch name {
        case "snapshot", "state":
            command = "snapshot"
            if let max = try options.optionalInteger("max") { args["maxNodes"] = max }
        case "tap":
            command = "tap"
            args = try selectorArgs(options, includeDuration: false)
        case "longpress":
            command = "longPress"
            args = try selectorArgs(options, includeDuration: true)
        case "text":
            command = "type"
            args["text"] = options.positionals.joined(separator: " ")
        case "key":
            command = "key"
            guard let action = options.positionals.first else {
                throw CLIError.usage("Use companion key back|home|recents|notifications|quickSettings|lock|screenshot.")
            }
            args["action"] = action
        case "scroll":
            command = "scroll"
            args["direction"] = options.positionals.first ?? "down"
        case "swipe":
            command = "swipe"
            guard options.positionals.count >= 4 else {
                throw CLIError.usage("Use companion swipe X1 Y1 X2 Y2 [--duration MS].")
            }
            args["x1"] = Int(options.positionals[0]) ?? 0
            args["y1"] = Int(options.positionals[1]) ?? 0
            args["x2"] = Int(options.positionals[2]) ?? 0
            args["y2"] = Int(options.positionals[3]) ?? 0
            args["duration"] = try options.integer("duration", default: 300)
        case "pinch":
            command = "pinch"
            args["scale"] = try options.double("scale", default: Double(options.positionals.first ?? "") ?? 2.0)
        case "wait":
            command = "wait"
            args = try selectorArgs(options, includeDuration: false)
            let waitSeconds = try options.integer("timeout", default: 15)
            args["timeout"] = waitSeconds
            clientTimeout = max(clientTimeout, Double(waitSeconds + 15))
        case "screenshot":
            command = "screenshot"
            if let max = try options.optionalInteger("max") { args["max"] = max }
            if let format = options.string("format") { args["format"] = format }
            args["quality"] = try options.integer("quality", default: 70)
        case "notifications":
            command = "notifications"
        case "apps":
            command = "apps"
            args["action"] = options.positionals.first ?? "current"
            if options.positionals.count > 1 { args["package"] = options.positionals[1] }
        case "open":
            command = "openUrl"
            guard let url = options.positionals.first else { throw CLIError.usage("Use companion open URL.") }
            args["url"] = url
        case "clipboard":
            command = "clipboard"
            args["action"] = options.positionals.first ?? "get"
            if options.positionals.count > 1 {
                args["text"] = options.positionals.dropFirst().joined(separator: " ")
            }
        case "current":
            command = "current"
        case "volume":
            command = "volume"
            args["action"] = options.positionals.first ?? "get"
            if let level = try options.optionalInteger("level") { args["level"] = level }
        case "media":
            command = "media"
            args["action"] = options.positionals.first ?? "playPause"
        case "paste":
            command = "paste"
            let text = options.string("text") ?? options.positionals.joined(separator: " ")
            guard !text.isEmpty else { throw CLIError.usage("Use companion paste TEXT.") }
            args["text"] = text
        case "unlock", "unlock-request":
            command = "unlock"
            let promptSeconds = try options.optionalInteger("timeout") ?? 120
            args["timeoutSeconds"] = promptSeconds
            // The phone waits on a human; never cut it off client-side first.
            clientTimeout = max(clientTimeout, Double(promptSeconds + 20))
            if let reason = options.string("reason") ?? positionalText(options) {
                args["reason"] = reason
            }
            if let minutes = try options.optionalInteger("grant-minutes") {
                args["grantMinutes"] = minutes
            }
        case "act":
            command = "act"
            clientTimeout = max(clientTimeout, 150)
            args["actions"] = try actActions(options)
        case "wait-unlock", "ping":
            // Handled below: they are loops of calls, not one command.
            break
        case "awake":
            command = "keepAwake"
            args["seconds"] = try options.integer("seconds", default: 600)
        case "release":
            command = "releaseAwake"
        default:
            break
        }

        if name == "wait-unlock" {
            return try await waitUnlock(config: resolveConfig(options), options: options)
        }
        if name == "ping" {
            return try await ping(config: resolveConfig(options), options: options)
        }

        let argsJSON: String
        if name != "act", options.string("args") != nil {
            argsJSON = options.string("args")!
        } else {
            let data = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
            argsJSON = String(decoding: data, as: UTF8.self)
        }
        let response: CompanionResponse
        if PocketDeckSSH.destination != nil {
            response = try await PocketDeckSSH.command(command, payload: argsJSON, timeout: clientTimeout)
        } else {
            response = try await CompanionControlClient.send(
                CompanionCommand(cmd: command, argsJSON: argsJSON),
                config: resolveConfig(options), timeout: clientTimeout
            )
        }
        if name == "screenshot" {
            guard let base64 = response.imageBase64, let png = Data(base64Encoded: base64) else {
                throw CLIError.failure(response.text)
            }
            let resultDict = response.raw["result"] as? [String: Any] ?? [:]
            let actualFormat = (resultDict["format"] as? String) ?? "jpg"
            let path = expandedPath(
                options.string("out") ?? "/tmp/motomirror-companion.\(actualFormat == "png" ? "png" : "jpg")"
            )
            try ensureParentDirectory(for: path)
            try png.write(to: URL(fileURLWithPath: path), options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: path
            )
            writeStandardOutput("Screenshot: \(path) (\(png.count) bytes)")
            return 0
        }
        if options.flags.contains("json") {
            let data = try JSONSerialization.data(withJSONObject: response.raw, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        } else {
            writeStandardOutput(response.text)
        }
        if name == "act", response.ok,
           let result = response.raw["result"] as? [String: Any],
           result["failed"] as? Bool == true {
            return 1
        }
        return response.ok ? 0 : 1
    }

    private static func positionalText(_ options: CommandOptions) -> String? {
        let text = options.positionals.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Actions may come from --file, --args, or a positional JSON string.
    /// Accepts a bare array or an {"actions": [...]} object.
    private static func actActions(_ options: CommandOptions) throws -> Any {
        let source: String
        if let file = options.string("file") {
            let path = expandedPath(file)
            source = try String(contentsOfFile: path, encoding: .utf8)
        } else if let args = options.string("args") {
            source = args
        } else if let positional = positionalText(options) {
            source = positional
        } else {
            throw CLIError.usage("Use companion act --file ACTIONS.json or --args '[{...}]'.")
        }
        let parsed = try JSONSerialization.jsonObject(with: Data(source.utf8))
        if let array = parsed as? [Any] {
            return array
        }
        if let object = parsed as? [String: Any], let actions = object["actions"] as? [Any] {
            return actions
        }
        throw CLIError.usage("Actions must be a JSON array or {\"actions\": [...]}.")
    }

    private static func waitUnlock(config: CompanionConfig, options: CommandOptions) async throws -> Int32 {
        let total = try options.double("timeout", default: 120)
        let deadline = Date().addingTimeInterval(total)
        let session = try await CompanionControlClient.Session.connect(config: config)
        defer { session.close() }
        while true {
            let response = try await session.send(CompanionCommand(cmd: "unlockStatus"), timeout: 15)
            guard response.ok else {
                throw CLIError.failure("unlockStatus failed: \(response.text)")
            }
            let result = response.raw["result"] as? [String: Any] ?? [:]
            let locked = result["locked"] as? Bool ?? true
            if !locked {
                if options.flags.contains("json") {
                    let data = try JSONSerialization.data(withJSONObject: response.raw, options: [.prettyPrinted, .sortedKeys])
                    writeStandardOutput(String(decoding: data, as: UTF8.self))
                } else {
                    writeStandardOutput("unlocked")
                }
                return 0
            }
            if Date() >= deadline {
                throw CLIError.failure("timeout: phone still locked after \(Int(total))s")
            }
            try await Task.sleep(nanoseconds: 2 * 1_000_000_000)
        }
    }

    private static func ping(config: CompanionConfig, options: CommandOptions) async throws -> Int32 {
        // One persistent authenticated connection for all samples, so the
        // median measures phone RTT, not repeated handshakes.
        let session = try await CompanionControlClient.Session.connect(config: config)
        defer { session.close() }
        var samples: [Double] = []
        for _ in 0..<5 {
            let started = Date()
            let response = try await session.send(CompanionCommand(cmd: "ping"), timeout: 15)
            guard response.ok else { throw CLIError.failure(response.text) }
            samples.append(Date().timeIntervalSince(started) * 1000)
        }
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]
        if options.flags.contains("json") {
            let payload: [String: Any] = ["samplesMs": samples, "medianMs": median]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            writeStandardOutput(String(decoding: data, as: UTF8.self))
        } else {
            let each = samples.map { String(format: "%.1f", $0) }.joined(separator: ", ")
            writeStandardOutput("ping median \(String(format: "%.1f", median)) ms (samples: \(each))")
        }
        return 0
    }

    private static func selectorArgs(
        _ options: CommandOptions, includeDuration: Bool
    ) throws -> [String: Any] {
        var args: [String: Any] = [:]
        if let x = try options.optionalInteger("x") { args["x"] = x }
        if let y = try options.optionalInteger("y") { args["y"] = y }
        if let index = try options.optionalInteger("index") { args["index"] = index }
        if let eid = options.string("eid") { args["eid"] = eid }
        if let text = options.string("text") { args["text"] = text }
        if let id = options.string("id") { args["id"] = id }
        if let desc = options.string("desc") { args["desc"] = desc }
        if includeDuration { args["duration"] = try options.integer("duration", default: 800) }
        guard !args.isEmpty else {
            throw CLIError.usage("Give --index, --x/--y, or --text/--id/--desc.")
        }
        return args
    }

    // MARK: config

    private static func resolveConfig(
        _ options: CommandOptions, forControl: Bool = true
    ) throws -> CompanionConfig {
        let saved = CompanionConfig.load()
        // Control clients run on the relay machine, so localhost is the right
        // default; the saved host is the address the phone should dial.
        let defaultHost = forControl ? "127.0.0.1" : (saved?.host ?? "127.0.0.1")
        let host = options.string("host") ?? defaultHost
        let port = try options.optionalInteger("port") ?? saved?.port ?? 8765
        guard let token = options.string("token") ?? saved?.token else {
            throw CLIError.usage("No pairing token. Run companion serve first, or pass --token.")
        }
        // Preserve scoped-credential state: saving a config built only
        // from host/port/token must not clobber phoneToken/issued.
        return CompanionConfig(
            host: host, port: port, token: token,
            phoneToken: saved?.phoneToken, phoneScopedIssued: saved?.phoneScopedIssued
        )
    }

    /// Tailscale uses the 100.64.0.0/10 range for its addresses.
    private static func isTailscaleAddress(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127
    }

    /// Every address the relay could be reached on, best first.
    private static func localAddresses() -> [String] {
        var addresses: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                address, socklen_t(address.pointee.sa_len),
                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            ) == 0 {
                let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !text.isEmpty && !addresses.contains(text) {
                    addresses.append(text)
                }
            }
        }
        // Prefer the LAN, then Tailscale, then everything else.
        return addresses.sorted { lhs, rhs in
            func rank(_ value: String) -> Int {
                if value.hasPrefix("100.") { return 1 }
                if value.hasPrefix("192.168.") || value.hasPrefix("10.") { return 0 }
                return 2
            }
            return rank(lhs) < rank(rhs)
        }
    }
}
