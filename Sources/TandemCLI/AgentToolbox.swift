import Foundation
import MotoMirrorCore

struct AgentToolSpec {
    let name: String
    let description: String
    let inputSchema: [String: Any]
}

struct AgentToolResult {
    let text: String
    let imageBase64: String?
    let isError: Bool

    init(text: String, imageBase64: String? = nil, isError: Bool = false) {
        self.text = text
        self.imageBase64 = imageBase64
        self.isError = isError
    }
}

actor AgentToolbox {
    let client: ADBClient
    let actions: DeviceActions
    let scrcpy: ScrcpyController?
    private var companionSession: CompanionControlClient.Session?

    init(adbURL: URL, scrcpyURL: URL?) {
        client = ADBClient(adbURL: adbURL, runner: ProcessRunner())
        actions = DeviceActions(adbURL: adbURL, runner: ProcessRunner())
        if let scrcpyURL {
            scrcpy = ScrcpyController(scrcpyURL: scrcpyURL, adbURL: adbURL, runner: ProcessRunner())
        } else {
            scrcpy = nil
        }
    }

    func tools() -> [AgentToolSpec] {
        let serial: [String: Any] = ["type": "string", "description": "ADB serial. Defaults to the first device."]
        func schema(_ properties: [(String, [String: Any])], required: [String] = []) -> [String: Any] {
            ["type": "object", "properties": Dictionary(uniqueKeysWithValues: properties), "required": required]
        }
        return [
            AgentToolSpec(name: "devices_list", description: "List connected Android devices.", inputSchema: schema([])),
            AgentToolSpec(name: "device_info", description: "Model, Android version, battery, storage, and screen.", inputSchema: schema([("serial", serial)])),
            AgentToolSpec(name: "screenshot", description: "Capture a PNG screenshot and return its path plus base64.", inputSchema: schema([("serial", serial), ("path", ["type": "string"])])),
            AgentToolSpec(name: "apps_list", description: "List installed app packages.", inputSchema: schema([("serial", serial), ("includeSystem", ["type": "boolean"])])),
            AgentToolSpec(name: "apps_current", description: "Return the foreground app package and activity.", inputSchema: schema([("serial", serial)])),
            AgentToolSpec(name: "apps_launch", description: "Launch an app by package.", inputSchema: schema([("serial", serial), ("package", ["type": "string"])], required: ["package"])),
            AgentToolSpec(name: "apps_stop", description: "Force-stop an app by package.", inputSchema: schema([("serial", serial), ("package", ["type": "string"])], required: ["package"])),
            AgentToolSpec(name: "apps_install", description: "Install an APK from this Mac.", inputSchema: schema([("serial", serial), ("apk", ["type": "string"])], required: ["apk"])),
            AgentToolSpec(name: "apps_uninstall", description: "Uninstall a package.", inputSchema: schema([("serial", serial), ("package", ["type": "string"])], required: ["package"])),
            AgentToolSpec(name: "open_url", description: "Open a URL or deep link on the phone.", inputSchema: schema([("serial", serial), ("url", ["type": "string"])], required: ["url"])),
            AgentToolSpec(name: "ui_dump", description: "Dump the accessibility UI hierarchy.", inputSchema: schema([("serial", serial)])),
            AgentToolSpec(name: "ui_snapshot", description: "Short numbered list of interactable elements, in reading order. Use the index with ui_tap. Optionally capture a screenshot.", inputSchema: schema([("serial", serial), ("maxItems", ["type": "integer"]), ("includeScreenshot", ["type": "boolean"]), ("path", ["type": "string"])])),
            AgentToolSpec(name: "ui_find", description: "Find UI elements by text, resource id, or content description.", inputSchema: schema([("serial", serial), ("text", ["type": "string"]), ("id", ["type": "string"]), ("desc", ["type": "string"])])),
            AgentToolSpec(name: "ui_tap", description: "Tap a UI element by snapshot index, text/id/desc, or coordinates.", inputSchema: schema([("serial", serial), ("index", ["type": "integer"]), ("text", ["type": "string"]), ("id", ["type": "string"]), ("desc", ["type": "string"]), ("x", ["type": "integer"]), ("y", ["type": "integer"])])),
            AgentToolSpec(name: "ui_longpress", description: "Press and hold an element or coordinates.", inputSchema: schema([("serial", serial), ("text", ["type": "string"]), ("id", ["type": "string"]), ("desc", ["type": "string"]), ("x", ["type": "integer"]), ("y", ["type": "integer"]), ("durationMS", ["type": "integer"])])),
            AgentToolSpec(name: "ui_scroll", description: "Scroll the screen to reveal content up, down, left, or right.", inputSchema: schema([("serial", serial), ("direction", ["type": "string", "enum": ["up", "down", "left", "right"]]), ("amount", ["type": "number"])], required: ["direction"])),
            AgentToolSpec(name: "ui_drag", description: "Drag between two points, for sliders and reordering.", inputSchema: schema([("serial", serial), ("x1", ["type": "integer"]), ("y1", ["type": "integer"]), ("x2", ["type": "integer"]), ("y2", ["type": "integer"]), ("durationMS", ["type": "integer"])], required: ["x1", "y1", "x2", "y2"])),
            AgentToolSpec(name: "ui_wait", description: "Wait until an element matching text/id/desc appears.", inputSchema: schema([("serial", serial), ("text", ["type": "string"]), ("id", ["type": "string"]), ("desc", ["type": "string"]), ("timeout", ["type": "number"])])),
            AgentToolSpec(name: "ui_navigate", description: "Press the system back, home, or recents navigation.", inputSchema: schema([("serial", serial), ("action", ["type": "string", "enum": ["back", "home", "recents"]])], required: ["action"])),
            AgentToolSpec(name: "notifications", description: "Read active notifications (package, title, text).", inputSchema: schema([("serial", serial), ("limit", ["type": "integer"])])),
            AgentToolSpec(name: "companion_status", description: "Status of the companion relay and the phone connected to it.", inputSchema: schema([])),
            AgentToolSpec(name: "companion_snapshot", description: "UI snapshot from the companion app (no adb, no wireless debugging).", inputSchema: schema([("maxNodes", ["type": "integer"])])),
            AgentToolSpec(name: "companion_tap", description: "Tap through the companion app by snapshot index (against the last snapshot), eid (e12), selector, or coordinates.", inputSchema: schema([("index", ["type": "integer"]), ("eid", ["type": "string"]), ("text", ["type": "string"]), ("id", ["type": "string"]), ("desc", ["type": "string"]), ("x", ["type": "integer"]), ("y", ["type": "integer"])])),
            AgentToolSpec(name: "companion_text", description: "Type unicode text through the companion app.", inputSchema: schema([("text", ["type": "string"])], required: ["text"])),
            AgentToolSpec(name: "companion_key", description: "Global action through the companion app: back, home, recents, notifications, quickSettings, lock, screenshot.", inputSchema: schema([("action", ["type": "string"])], required: ["action"])),
            AgentToolSpec(name: "companion_screenshot", description: "Screenshot through the companion app, returned as JPEG.", inputSchema: schema([("path", ["type": "string"])])),
            AgentToolSpec(name: "companion_notifications", description: "Notifications read by the companion app.", inputSchema: schema([])),
            AgentToolSpec(name: "companion_unlock", description: "Request unlock with consent: the user taps Allow on the phone, then authenticates to Android directly; the agent never sees the credential. Waits (default 120s) and returns a clean denied/timeout error.", inputSchema: schema([("reason", ["type": "string"]), ("timeoutSeconds", ["type": "integer"]), ("grantMinutes", ["type": "integer"])])),
            AgentToolSpec(name: "companion_unlock_status", description: "Lock state, active consent grant, and the recent unlock audit log.", inputSchema: schema([])),
            AgentToolSpec(name: "companion_act", description: "Run a batch of companion commands in one call (tap/type/swipe/key/launch...) and get a change report (package + appeared/gone elements) as verification.", inputSchema: schema([("actions", ["type": "array", "items": ["type": "object"]])], required: ["actions"])),
            AgentToolSpec(name: "companion_wake", description: "Wake a parked/idle phone by FCM push via the relay (no-op success if already connected).", inputSchema: schema([])),
            AgentToolSpec(name: "companion_keep_awake", description: "Hold a partial wake lock so the relay stays reachable while the agent works.", inputSchema: schema([("seconds", ["type": "integer"])])),
            AgentToolSpec(name: "input_text", description: "Type text into the focused field.", inputSchema: schema([("serial", serial), ("text", ["type": "string"])], required: ["text"])),
            AgentToolSpec(name: "input_key", description: "Send an Android key event name.", inputSchema: schema([("serial", serial), ("key", ["type": "string"])], required: ["key"])),
            AgentToolSpec(name: "swipe", description: "Swipe between two points.", inputSchema: schema([("serial", serial), ("x1", ["type": "integer"]), ("y1", ["type": "integer"]), ("x2", ["type": "integer"]), ("y2", ["type": "integer"]), ("durationMS", ["type": "integer"])], required: ["x1", "y1", "x2", "y2"])),
            AgentToolSpec(name: "files_push", description: "Copy a file from the Mac to the phone.", inputSchema: schema([("serial", serial), ("local", ["type": "string"]), ("remote", ["type": "string"])], required: ["local", "remote"])),
            AgentToolSpec(name: "files_pull", description: "Copy a file from the phone to the Mac.", inputSchema: schema([("serial", serial), ("remote", ["type": "string"]), ("local", ["type": "string"])], required: ["remote", "local"])),
            AgentToolSpec(name: "files_ls", description: "List a directory on the phone.", inputSchema: schema([("serial", serial), ("remote", ["type": "string"])], required: ["remote"])),
            AgentToolSpec(name: "shell", description: "Run an adb shell command on the phone.", inputSchema: schema([("serial", serial), ("command", ["type": "string"]), ("timeout", ["type": "number"])], required: ["command"])),
            AgentToolSpec(name: "screen", description: "Wake, sleep, or rotate the screen.", inputSchema: schema([("serial", serial), ("action", ["type": "string", "enum": ["wake", "sleep", "rotate"]]), ("rotation", ["type": "integer"])], required: ["action"])),
            AgentToolSpec(name: "volume", description: "Get or set media volume.", inputSchema: schema([("serial", serial), ("action", ["type": "string", "enum": ["get", "set"]]), ("level", ["type": "integer"])], required: ["action"])),
            AgentToolSpec(name: "logcat", description: "Read recent logcat lines.", inputSchema: schema([("serial", serial), ("lines", ["type": "integer"])])),
            AgentToolSpec(name: "wait_for_app", description: "Wait until a package is foreground.", inputSchema: schema([("serial", serial), ("package", ["type": "string"]), ("timeout", ["type": "number"])], required: ["package"])),
            AgentToolSpec(name: "mirror_start", description: "Start a mirror session.", inputSchema: schema([("serial", serial), ("preset", ["type": "string", "enum": ["quality", "balanced", "batterySaver"]])])),
            AgentToolSpec(name: "mirror_stop", description: "Stop the current mirror session.", inputSchema: schema([])),
            AgentToolSpec(name: "mirror_status", description: "Return mirror session status.", inputSchema: schema([]))
        ]
    }

    func call(_ name: String, arguments: [String: Any]) async throws -> AgentToolResult {
        do {
            // Companion tools go through the relay, not adb, so they must work
            // with no Android device attached at all.
            let serial = name.hasPrefix("companion_")
                ? ""
                : try await resolveSerial(arguments["serial"] as? String)
            switch name {
            case "devices_list":
                let devices = try await client.devices()
                return .init(text: try encode(devices))
            case "device_info":
                return .init(text: try encode(try await client.details(for: serial)))
            case "screenshot":
                let data = try await client.screenshot(serial: serial)
                let requested = (arguments["path"] as? String)?.trimmingCharacters(in: .whitespaces)
                let path = requested?.isEmpty == false
                    ? expandedPath(requested!)
                    : "/tmp/motomirror-mcp-\(Int(Date().timeIntervalSince1970)).png"
                try ensureParent(path)
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
                return .init(
                    text: "Screenshot: \(path) (\(data.count) bytes)",
                    imageBase64: data.base64EncodedString()
                )
            case "apps_list":
                let includeSystem = arguments["includeSystem"] as? Bool ?? false
                return .init(text: try encode(try await actions.packages(serial: serial, includeSystem: includeSystem)))
            case "apps_current":
                return .init(text: try encode(try await actions.foregroundApp(serial: serial)))
            case "apps_launch":
                let package = try requiredString("package", arguments)
                return .init(text: "Launched \(package) (\(try await actions.launchApp(serial: serial, package: package)))")
            case "apps_stop":
                let package = try requiredString("package", arguments)
                try await actions.stopApp(serial: serial, package: package)
                return .init(text: "Stopped \(package)")
            case "apps_install":
                return .init(text: try await actions.install(serial: serial, apk: try requiredString("apk", arguments)))
            case "apps_uninstall":
                return .init(text: try await actions.uninstall(serial: serial, package: try requiredString("package", arguments)))
            case "open_url":
                try await actions.openURL(serial: serial, url: try requiredString("url", arguments))
                return .init(text: "Opened URL")
            case "ui_dump":
                return .init(text: try encode(try await actions.hierarchy(serial: serial)))
            case "ui_snapshot":
                let snapshot = try await actions.snapshot(
                    serial: serial, maximumItems: argumentInt("maxItems", arguments) ?? 200
                )
                guard arguments["includeScreenshot"] as? Bool == true else {
                    return .init(text: snapshot.render())
                }
                let data = try await client.screenshot(serial: serial)
                let requested = (arguments["path"] as? String)?.trimmingCharacters(in: .whitespaces)
                let path = requested?.isEmpty == false
                    ? expandedPath(requested!)
                    : "/tmp/motomirror-mcp-\(Int(Date().timeIntervalSince1970)).png"
                try ensureParent(path)
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
                return .init(
                    text: snapshot.render() + "\nScreenshot: \(path)",
                    imageBase64: data.base64EncodedString()
                )
            case "ui_find", "ui_tap", "ui_longpress":
                if name == "ui_tap", let index = argumentInt("index", arguments) {
                    let item = try await actions.tap(serial: serial, index: index)
                    return .init(text: "Tapped #\(item.index) \(item.label) at \(item.centerX),\(item.centerY)")
                }
                if name == "ui_tap", let x = argumentInt("x", arguments), let y = argumentInt("y", arguments) {
                    try await actions.tap(serial: serial, x: x, y: y)
                    return .init(text: "Tapped \(x),\(y)")
                }
                let hierarchy = try await actions.hierarchy(serial: serial)
                let matches = hierarchy.elements.filter {
                    $0.matches(
                        text: arguments["text"] as? String,
                        id: arguments["id"] as? String,
                        desc: arguments["desc"] as? String
                    )
                }
                if name != "ui_find" {
                    guard let first = matches.first else {
                        throw MotoMirrorError.invalidInput("No UI element matched.")
                    }
                    if name == "ui_longpress" {
                        try await actions.longPress(
                            serial: serial, x: first.bounds.centerX, y: first.bounds.centerY,
                            durationMS: argumentInt("durationMS", arguments) ?? 800
                        )
                        return .init(text: "Long-pressed \(first.label) at \(first.bounds.centerX),\(first.bounds.centerY)")
                    }
                    try await actions.tap(serial: serial, x: first.bounds.centerX, y: first.bounds.centerY)
                    return .init(text: "Tapped \(first.label) at \(first.bounds.centerX),\(first.bounds.centerY)")
                }
                return .init(text: try encode(matches))
            case "ui_scroll":
                let raw = ((arguments["direction"] as? String) ?? "down").lowercased()
                guard let direction = ScrollDirection(rawValue: raw) else {
                    throw MotoMirrorError.invalidInput("direction must be up, down, left, or right.")
                }
                return .init(text: try await actions.scroll(
                    serial: serial, direction: direction,
                    amount: (arguments["amount"] as? Double) ?? 0.6
                ))
            case "ui_drag":
                try await actions.drag(
                    serial: serial,
                    x1: try requiredInt("x1", arguments), y1: try requiredInt("y1", arguments),
                    x2: try requiredInt("x2", arguments), y2: try requiredInt("y2", arguments),
                    durationMS: argumentInt("durationMS", arguments) ?? 600
                )
                return .init(text: "Dragged")
            case "ui_wait":
                let element = try await actions.waitForElement(
                    serial: serial,
                    text: arguments["text"] as? String,
                    id: arguments["id"] as? String,
                    desc: arguments["desc"] as? String,
                    timeout: (arguments["timeout"] as? Double) ?? 15
                )
                return .init(text: "Found \(element.label) at \(element.bounds.centerX),\(element.bounds.centerY)")
            case "ui_navigate":
                let action = try requiredString("action", arguments)
                try await actions.nav(serial: serial, action: action)
                return .init(text: "Pressed \(action)")
            case "notifications":
                return .init(text: try encode(try await actions.notifications(
                    serial: serial, limit: argumentInt("limit", arguments) ?? 50
                )))
            case "companion_status":
                let reply = try await PocketDeckSSH.destination != nil
                    ? PocketDeckSSH.json(["status"])
                    : CompanionControlClient.status(config: companionConfig())
                let data = try JSONSerialization.data(
                    withJSONObject: reply, options: [.prettyPrinted, .sortedKeys]
                )
                return .init(text: String(decoding: data, as: UTF8.self))
            case "companion_snapshot":
                return .init(text: try await companion("snapshot", [
                    "maxNodes": argumentInt("maxNodes", arguments) ?? 400
                ]).text)
            case "companion_tap":
                var args: [String: Any] = [:]
                for key in ["text", "id", "desc", "eid"] {
                    if let value = arguments[key] as? String, !value.isEmpty { args[key] = value }
                }
                for key in ["index", "x", "y"] {
                    if let value = argumentInt(key, arguments) { args[key] = value }
                }
                guard !args.isEmpty else {
                    throw MotoMirrorError.invalidInput("Give index, eid, x/y, or text/id/desc.")
                }
                return .init(text: try await companion("tap", args).text)
            case "companion_text":
                return .init(text: try await companion("type", [
                    "text": try requiredString("text", arguments)
                ]).text)
            case "companion_key":
                return .init(text: try await companion("key", [
                    "action": try requiredString("action", arguments)
                ]).text)
            case "companion_screenshot":
                let response = try await companion("screenshot", [:])
                guard let base64 = response.imageBase64, let data = Data(base64Encoded: base64) else {
                    throw MotoMirrorError.parseFailure(response.text)
                }
                let requested = (arguments["path"] as? String)?.trimmingCharacters(in: .whitespaces)
                let format = (response.raw["result"] as? [String: Any])?["format"] as? String ?? "jpg"
                let path = requested?.isEmpty == false
                    ? expandedPath(requested!)
                    : "/tmp/motomirror-companion-\(Int(Date().timeIntervalSince1970)).\(format == "png" ? "png" : "jpg")"
                try ensureParent(path)
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                return .init(
                    text: "Screenshot: \(path) (\(data.count) bytes)",
                    imageBase64: base64
                )
            case "companion_notifications":
                return .init(text: try await companion("notifications", [:]).text)
            case "companion_unlock":
                let promptSeconds = argumentInt("timeoutSeconds", arguments) ?? 120
                var unlockArgs: [String: Any] = ["timeoutSeconds": promptSeconds]
                if let reason = arguments["reason"] as? String, !reason.isEmpty {
                    unlockArgs["reason"] = reason
                }
                if let minutes = argumentInt("grantMinutes", arguments) {
                    unlockArgs["grantMinutes"] = minutes
                }
                let unlockResponse = try await companion(
                    "unlock", unlockArgs, timeout: TimeInterval(promptSeconds + 20)
                )
                return .init(text: unlockResponse.text, isError: !unlockResponse.ok)
            case "companion_unlock_status":
                return .init(text: try await companion("unlockStatus", [:]).text)
            case "companion_act":
                guard let actions = arguments["actions"] as? [[String: Any]] else {
                    throw MotoMirrorError.invalidInput("Missing argument actions (array of {cmd,args}).")
                }
                let actResponse = try await companion(
                    "act", ["actions": actions], timeout: 150
                )
                let actFailed = ((actResponse.raw["result"] as? [String: Any])?["failed"] as? Bool) ?? false
                return .init(text: actResponse.text, isError: !actResponse.ok || actFailed)
            case "companion_wake":
                let reply = try await PocketDeckSSH.destination != nil
                    ? PocketDeckSSH.json(["wake"])
                    : CompanionControlClient.wake(config: companionConfig())
                let ok = reply["ok"] as? Bool == true
                let text = ok
                    ? "wake push sent"
                    : (reply["error"] as? String ?? "wake failed")
                return .init(text: text, isError: !ok)
            case "companion_keep_awake":
                return .init(text: try await companion("keepAwake", [
                    "seconds": argumentInt("seconds", arguments) ?? 600
                ]).text)
            case "input_text":
                try await actions.inputText(serial: serial, text: try requiredString("text", arguments))
                return .init(text: "Typed text")
            case "input_key":
                try await actions.key(serial: serial, key: try requiredString("key", arguments))
                return .init(text: "Sent key")
            case "swipe":
                try await actions.swipe(
                    serial: serial,
                    x1: try requiredInt("x1", arguments), y1: try requiredInt("y1", arguments),
                    x2: try requiredInt("x2", arguments), y2: try requiredInt("y2", arguments),
                    durationMS: argumentInt("durationMS", arguments) ?? 300
                )
                return .init(text: "Swiped")
            case "files_push":
                return .init(text: try await actions.push(
                    serial: serial,
                    local: try requiredString("local", arguments),
                    remote: try requiredString("remote", arguments)
                ))
            case "files_pull":
                return .init(text: try await actions.pull(
                    serial: serial,
                    remote: try requiredString("remote", arguments),
                    local: try requiredString("local", arguments)
                ))
            case "files_ls":
                return .init(text: try encode(try await actions.listFiles(
                    serial: serial, remote: try requiredString("remote", arguments)
                )))
            case "shell":
                let output = try await actions.shell(
                    serial: serial,
                    command: try requiredString("command", arguments),
                    timeout: (arguments["timeout"] as? Double) ?? 30
                )
                return .init(
                    text: "exit=\(output.status)\n\(output.stdout)\(output.stderr)",
                    isError: !output.succeeded
                )
            case "screen":
                let action = try requiredString("action", arguments)
                switch action {
                case "wake": try await actions.wake(serial: serial)
                case "sleep": try await actions.sleep(serial: serial)
                case "rotate": try await actions.rotate(serial: serial, rotation: try requiredInt("rotation", arguments))
                default: throw MotoMirrorError.invalidInput("screen action must be wake, sleep, or rotate.")
                }
                return .init(text: "Screen \(action)")
            case "volume":
                let action = try requiredString("action", arguments)
                if action == "get" {
                    return .init(text: try encode(try await actions.volume(serial: serial)))
                }
                guard action == "set" else {
                    throw MotoMirrorError.invalidInput("volume action must be get or set.")
                }
                try await actions.setVolume(serial: serial, level: try requiredInt("level", arguments))
                return .init(text: "Volume set")
            case "logcat":
                return .init(text: try await actions.logcat(
                    serial: serial, lines: argumentInt("lines", arguments) ?? 200
                ))
            case "wait_for_app":
                try await actions.waitForApp(
                    serial: serial,
                    package: try requiredString("package", arguments),
                    timeout: (arguments["timeout"] as? Double) ?? 15
                )
                return .init(text: "App is foreground")
            case "mirror_start":
                guard let scrcpy else { throw MotoMirrorError.toolMissing("scrcpy") }
                let preset = MirrorPreset(rawValue: (arguments["preset"] as? String) ?? "balanced") ?? .balanced
                guard let options = preset.options else {
                    throw MotoMirrorError.invalidInput("Custom preset has no fixed options.")
                }
                try await scrcpy.start(serial: serial, options: options, recordPath: nil)
                return .init(text: "Mirror started with \(preset.rawValue)")
            case "mirror_stop":
                await scrcpy?.stop()
                return .init(text: "Mirror stopped")
            case "mirror_status":
                return .init(text: try encode(await scrcpy?.status() ?? ScrcpyStatus()))
            default:
                throw MotoMirrorError.invalidInput("Unknown tool \(name).")
            }
        } catch {
            return .init(text: error.localizedDescription, isError: true)
        }
    }

    private func companionConfig() throws -> CompanionConfig {
        guard let config = CompanionConfig.load() else {
            throw MotoMirrorError.invalidInput(
                "No companion relay is configured. Run tandemctl companion serve first."
            )
        }
        return config
    }

    private func companion(
        _ command: String, _ arguments: [String: Any], timeout: TimeInterval = 30
    ) async throws -> CompanionResponse {
        let data = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        let payload = String(decoding: data, as: UTF8.self)
        if PocketDeckSSH.destination != nil {
            let reply = try await PocketDeckSSH.command(command, payload: payload, timeout: timeout)
            guard reply.ok else { throw MotoMirrorError.invalidInput(reply.text) }
            return reply
        }
        let config = try companionConfig()
        func sendOnce() async throws -> CompanionResponse {
            if companionSession == nil {
                companionSession = try await CompanionControlClient.Session.connect(config: config)
            }
            return try await companionSession!.send(
                CompanionCommand(cmd: command, argsJSON: payload), timeout: timeout
            )
        }
        do {
            return try await sendOnce()
        } catch {
            // A lost response cannot tell us whether the phone executed input.
            // Reconnect on the next request, never replay the current one.
            companionSession?.close()
            companionSession = nil
            throw error
        }
    }

    private func resolveSerial(_ requested: String?) async throws -> String {
        if let requested = requested?.trimmingCharacters(in: .whitespaces), !requested.isEmpty {
            return requested
        }
        let devices = try await client.devices()
        guard let device = devices.first(where: { $0.state == .device }) else {
            throw MotoMirrorError.deviceNotFound("any device")
        }
        return device.serial
    }

    private func requiredString(_ key: String, _ args: [String: Any]) throws -> String {
        guard let value = args[key] as? String, !value.isEmpty else {
            throw MotoMirrorError.invalidInput("Missing argument \(key).")
        }
        return value
    }

    private func requiredInt(_ key: String, _ args: [String: Any]) throws -> Int {
        guard let value = argumentInt(key, args) else {
            throw MotoMirrorError.invalidInput("Missing integer argument \(key).")
        }
        return value
    }

    private func argumentInt(_ key: String, _ args: [String: Any]) -> Int? {
        if let value = args[key] as? Int { return value }
        if let value = args[key] as? NSNumber { return value.intValue }
        if let value = args[key] as? String { return Int(value) }
        return nil
    }

    private func expandedPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    private func ensureParent(_ path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        if !directory.isEmpty {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
    }

    private func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }
}
