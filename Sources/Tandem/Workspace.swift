import AppKit
import AVFoundation
import SwiftUI
import MacStream
import PhoneStream
import MotoMirrorCore

enum Destination: Hashable { case linked(ScreenPeer)
    case home, phone, wireless, viewer, share, access, settings, standby, session
    var root: Destination {
        switch self {
        case .session, .standby, .share: return .share
        case .settings: return .settings
        default: return .home
        }
    }
}

@MainActor final class Workspace: ObservableObject {
    var previewLayout = false
    @Published var page = Destination.home
    @Published var serial: String?
    @Published var devices = [AndroidDevice]()
    @Published var details: DeviceDetails?
    @Published var issue: String?
    @Published var scanning = false
    @Published var scanned = false
    @Published var message = ""
    @Published var busy = false
    @Published var quality = 1440
    @Published var usbOnly = true
    @Published var shareToken = ""
    @Published var allowControl = false
    let phone = PhoneViewer()
    let viewer = MacViewer()
    let trust = TrustedSharing()
    let host = MacHost()
    let sharing = USBLink()
    let relay = Relay()
    let adb = BinaryLocator.locate("adb")
    let scrcpy = BinaryLocator.locate("scrcpy")
    lazy var client = adb.map { ADBClient(adbURL: $0) }
    lazy var actions = adb.map { DeviceActions(adbURL: $0) }
    private var lastDetails = Date.distantPast

    nonisolated static func preferred(_ devices: [AndroidDevice], selected: String?) -> AndroidDevice? {
        if let selected { return devices.first { $0.serial == selected } }
        return devices.first(where: { $0.isUsable && $0.transport == .usb }) ?? devices.first(where: \.isUsable) ?? devices.first
    }
    var device: AndroidDevice? { recovering ? nil : Self.preferred(devices, selected: serial) }
    var wired: [AndroidDevice] { devices.filter { $0.isUsable && $0.transport == .usb } }
    // Only a previously live USB session may resume, and only on the same phone.
    @Published private(set) var recovery: USBRecovery?
    var recovering: Bool { recovery?.deadline != nil }
    func stopMirror() {
        recovery = nil
        phone.disconnect()
    }
    func select(_ next: Destination, device: AndroidDevice? = nil) {
        if page != next || (device != nil && serial != device?.serial) {
            stopMirror()
            viewer.disconnect()
            message = ""
        }
        page = next
        if let device {
            if serial != device.serial { details = nil }
            serial = device.serial
            Task { await refresh(force: true) }
        }
    }
    func refresh(force: Bool = false) async {
        guard !scanning else { return }
        guard let client else { issue = "Install Android platform tools to connect your phone."; scanned = true; return }
        scanning = true
        defer { scanning = false; scanned = true }
        do {
            var found = try await client.devices()
            if found.contains(where: { $0.transport == .unknown }), let adb,
               let usb = try? await ProcessRunner().run(adb, arguments:["-d","get-serialno"], timeout:3),
               usb.succeeded, let index = found.firstIndex(where: { $0.serial == usb.stdout.trimmingCharacters(in:.whitespacesAndNewlines) }) {
                found[index].transport = .usb
            }
            if var intent = recovery {
                let available = found.contains { $0.serial == intent.serial && $0.isUsable && $0.transport == .usb }
                let action = intent.update(available:available, now:Date())
                switch action {
                case .wait:
                    recovery = intent
                    serial = intent.serial
                case .resume:
                    recovery = nil
                    serial = intent.serial
                    if let adb, let scrcpy {
                        phone.connect(serial:intent.serial, adb:adb, scrcpy:scrcpy, maxSize:quality)
                    }
                case .expire:
                    recovery = nil
                    serial = nil
                case .none: break
                }
            }
            devices = found
            issue = nil
            if !wired.contains(where: { $0.serial == sharing.serial }), sharing.serial != nil {
                stopSharing()
                sharing.error = "The USB phone disconnected. Sharing stopped."
            }
            if device?.isUsable != true {
                if phone.connected || phone.connecting { phone.disconnect() }
                details = nil
                if !recovering && (found.isEmpty || device == nil) { serial = nil }
            }
            guard let d = device, d.isUsable else { return }
            serial = d.serial
            if force || d.serial != details?.serial || Date().timeIntervalSince(lastDetails) > 30 {
                let updated = try await client.details(for: d.serial)
                if serial == d.serial { details = updated; lastDetails = Date() }
            }
        } catch { issue = error.localizedDescription }
    }
    func mirrorBecameLive() {
        guard let d = device, d.transport == .usb, phone.connected else { return }
        recovery = USBRecovery(serial:d.serial)
    }
    func startMirror() {
        recovery = nil
        guard let d = device, d.isUsable, let adb, let scrcpy else { return }
        phone.connect(serial: d.serial, adb: adb, scrcpy: scrcpy, maxSize: quality)
    }
    func perform(_ work: @escaping @MainActor () async throws -> String) {
        guard !busy else { return }
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do { message = try await work() }
            catch { message = error.localizedDescription }
        }
    }
    func screenshot(_ d: AndroidDevice) {
        guard let client else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Tandem \(Int(Date().timeIntervalSince1970)).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform {
            let data = try await client.screenshot(serial: d.serial)
            try data.write(to: url, options: .atomic)
            return "Saved \(url.lastPathComponent)"
        }
    }
    func sendFile(_ d: AndroidDevice) {
        let panel = NSOpenPanel()
        guard let actions, panel.runModal() == .OK, let url = panel.url else { return }
        perform {
            let folder = "/sdcard/Download/"
            let existing = try await actions.listFiles(serial: d.serial, remote: folder)
            let name = url.lastPathComponent
            if existing.contains(name) { return "\(name) already exists in Downloads. Rename it first." }
            _ = try await actions.push(serial: d.serial, local: url.path, remote: folder + name)
            return "Sent \(name) to Downloads"
        }
    }
    func install(_ d: AndroidDevice) {
        guard let actions, let url = Bundle.main.url(forResource: "Tandem", withExtension: "apk") else {
            message = "The Android APK is missing from this build."
            return
        }
        perform {
            _ = try await actions.install(serial: d.serial, apk: url.path)
            return "Tandem installed on \(d.displayName)"
        }
    }
    func stopSharing() {
        host.stop()
        Task { await sharing.close() }
    }
    func stopAll() async {
        trust.automatic = false
        await shutdown()
    }
    func shutdown() async {
        stopMirror()
        viewer.disconnect()
        relay.stop()
        host.stop()
        await sharing.close()
        await phone.finishPendingWork()
    }
}

@MainActor final class USBLink: ObservableObject {
    @Published private(set) var serial: String?
    @Published private(set) var busy = false
    @Published var error = ""
    private var ports = [Int]()
    private var cancelled = false
    nonisolated static func owned(_ list: String, port: Int) -> Bool {
        list.split(whereSeparator: \.isNewline).contains { line in
            let pair = line.split(whereSeparator: \.isWhitespace).suffix(2).map(String.init)
            return pair == ["tcp:\(port)", "tcp:\(port)"]
        }
    }
    private func reverse(_ serial: String, _ arguments: [String]) async throws -> String {
        guard let adb = BinaryLocator.locate("adb") else { throw MotoMirrorError.invalidInput("Install adb first.") }
        return try await ProcessRunner().run(adb, arguments: ["-s",serial,"reverse"] + arguments, timeout: 5)
            .requireSuccess("adb reverse").stdout
    }
    func open(_ device: AndroidDevice) async -> Bool {
        guard !busy, serial == nil, device.isUsable, device.transport == .usb else { return false }
        serial = device.serial
        busy = true
        error = ""
        cancelled = false
        do {
            for p in [48474,48475] {
                _ = try await reverse(device.serial, ["--no-rebind","tcp:\(p)","tcp:\(p)"])
                ports.append(p)
                if cancelled { throw CancellationError() }
            }
            busy = false
            return true
        } catch {
            if !cancelled { self.error = error.localizedDescription }
            busy = false
            await close()
            return false
        }
    }
    func close() async {
        cancelled = true
        while busy { try? await Task.sleep(for: .milliseconds(40)) }
        guard let serial else { return }
        busy = true
        defer { busy = false; self.serial = nil; ports = [] }
        do {
            let list = try await reverse(serial, ["--list"])
            for p in ports where Self.owned(list, port: p) {
                _ = try await reverse(serial, ["--remove","tcp:\(p)"])
            }
        } catch { self.error = "Could not clear the USB link. Unplug the cable to reset it." }
    }
}

@MainActor final class Relay: ObservableObject {
    @Published var phoneName = UserDefaults.standard.string(forKey:"lastPhoneModel") ?? "Android phone"
    @Published var status = "Phone access off"
    @Published var code = ""
    @Published var running = false
    @Published var connected = false
    @Published var response = ""
    @Published var waiting = false
    @Published var sharing = false
    @Published var screenSize = CGSize(width:9,height:19.5)
    let screen = ScreenView()
    private var decoder: H264Decoder?
    private var expires = Date.distantPast
    private var server: CompanionRelay?
    private var config: CompanionConfig?
    private var generation = UUID()
    func start(pairingRequested: Bool = false) {
        stop()
        do {
            var settings: CompanionConfig
            if let saved = CompanionConfig.load() { settings = saved }
            else {
                guard !FileManager.default.fileExists(atPath: CompanionConfig.fileURL.path) else {
                    throw MotoMirrorError.invalidInput("Check the existing Tandem relay configuration.")
                }
                settings = CompanionConfig(host: "127.0.0.1", token: CompanionJSON.token(), phoneToken: CompanionJSON.token(), phoneScopedIssued: true)
                try settings.save()
            }
            guard ["localhost","127.0.0.1","::1"].contains(settings.host), let port = UInt16(exactly: settings.port), port > 0,
                  let scoped = settings.phoneToken, scoped.count >= 16, scoped != settings.token, settings.token.count >= 16 else {
                throw MotoMirrorError.invalidInput("Use tandemctl for custom relay configurations.")
            }
            config = settings
            let pairing = pairingRequested ? String(format:"%06d", Int.random(in:0...999999)) : ""
            let id = generation
            var wake: CompanionRelay.WakeHandler?
            if let fcm = try? FCMClient.load() { wake = { token in _ = try await fcm.sendWake(deviceToken: token) } }
            let decoder = H264Decoder()
            self.decoder = decoder
            decoder.onFrame = { [weak self] sample in
                DispatchQueue.main.async {
                    guard let self, self.generation == id else { return }
                    if let size = sample.formatDescription?.dimensions {
                        let next = CGSize(width:Int(size.width),height:Int(size.height))
                        if next != self.screenSize { self.screenSize = next }
                    }
                    self.screen.display.sampleBufferRenderer.enqueue(sample)
                    if !self.sharing { self.sharing = true }
                }
            }
            let onScreen: CompanionRelay.ScreenHandler = { [weak self] event in
                switch event {
                case let .frame(data, isKey, pts): decoder.submit(data, isKey: isKey, ptsUs: pts)
                case .ended:
                    decoder.reset()
                    Task { @MainActor [weak self] in if self?.generation == id { self?.endShare() } }
                }
            }
            let relay = CompanionRelay(port: port, token: settings.token, phoneToken: scoped,
                persistRevocation: { try CompanionConfig.rotatePhoneToken(previous: $0, replacement: $1) },
                pairingCode: pairing.isEmpty ? nil : pairing, wakePhone: wake, onScreen: onScreen) { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == id else { return }
                    if event.hasPrefix("Phone connected: ") {
                        let name = String(event.dropFirst("Phone connected: ".count).prefix(64))
                        if !name.isEmpty && name != "Android" {
                            self.phoneName = name
                            UserDefaults.standard.set(name,forKey:"lastPhoneModel")
                        }
                    }
                    if event.hasPrefix("Relay listening") { self.status = "Waiting for your phone"; self.code = pairing }
                    if event.hasPrefix("Relay failed") { self.stop(); self.status = event }
                    if event.hasPrefix("Paired") || event.hasPrefix("Pairing code") { self.code = "" }
                }
            }
            try relay.start()
            server = relay
            status = "Connecting…"
            expires = Date().addingTimeInterval(300)
            running = true
        } catch { status = error.localizedDescription }
    }
    func tick() {
        if expires <= Date() && !code.isEmpty { code = "" }
        let active = server?.phoneConnected == true
        if active != connected { connected = active }
    }
    func request(_ command: String) {
        guard let config, connected, !waiting else { return }
        waiting = true
        let id = generation
        response = "Waiting for the phone…"
        Task {
            defer { if id == generation { waiting = false } }
            let request = CompanionCommand(cmd: command, argsJSON: command == "unlock" ? #"{"reason":"Requested from Tandem on your Mac","timeoutSeconds":60}"# : "{}")
            do {
                let reply = try await CompanionControlClient.send(request, config: config, timeout: 70)
                if id == generation { response = reply.text }
            } catch { if id == generation { response = error.localizedDescription } }
        }
    }
    private func endShare() {
        sharing = false
        screen.display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
    func stop() {
        generation = UUID()
        server?.stop()
        server = nil
        decoder?.reset()
        decoder = nil
        endShare()
        running = false
        connected = false
        waiting = false
        response = ""
        status = "Phone access off"
        code = ""
    }
}

/// Layer-backed view for decoded phone frames.
final class ScreenView: NSView {
    let display = AVSampleBufferDisplayLayer()
    init() {
        super.init(frame:.zero)
        display.videoGravity = .resizeAspect
        display.backgroundColor = NSColor.black.cgColor
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    override func makeBackingLayer() -> CALayer { display }
}


struct USBRecovery {
    enum Action { case none, wait, resume, expire }
    let serial: String
    private(set) var deadline: Date?
    mutating func update(available: Bool, now: Date) -> Action {
        if let deadline {
            if now >= deadline { return .expire }
            return available ? .resume : .wait
        }
        if available { return .none }
        deadline = now.addingTimeInterval(60)
        return .wait
    }
}
