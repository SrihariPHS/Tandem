import AppKit
import CryptoKit
import MacStream
import MotoMirrorCore
import Network
import ServiceManagement
import SwiftUI
import UserNotifications

struct ScreenPeer: Codable, Identifiable, Hashable {
    let nodeID: String
    let name: String
    let addr: String
    var os = "mac"
    var id: String { nodeID }
    var eligible: Bool {
        guard !nodeID.isEmpty, let ip = IPv4Address(addr) else { return false }
        let bytes = ip.rawValue
        return bytes[0] == 100 && (64...127).contains(bytes[1]) && ip.debugDescription == addr
    }
}

struct ScreenDirectory: Decodable {
    let id: String
    let key: String
    let computers: [ScreenPeer]
    var peers:[ScreenPeer] { computers.filter { $0.os == "mac" } }
    enum CodingKeys: CodingKey { case id, key, peers }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        key = try c.decode(String.self, forKey: .key)
        let rows = try c.decodeIfPresent([Row].self, forKey: .peers) ?? []
        let localID = id
        computers = rows.compactMap { row in
            guard let nodeID = row.nodeID, nodeID != localID, let os = row.os, ["mac","linux","windows"].contains(os) else { return nil }
            let p = ScreenPeer(nodeID: nodeID, name: row.name, addr: row.addr, os:os)
            return p.eligible ? p : nil
        }
    }
    private struct Row: Decodable {
        let nodeID, os: String?
        let name, addr: String
    }
    static func load() -> Self? {
        let url = URL.applicationSupportDirectory.appending(path: "tandem/node.json")
        guard let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(Self.self, from: data),
              !value.id.isEmpty, value.key.utf8.count >= 12 else { return nil }
        return value
    }
    // Separate ordered credentials for each direction. Never send the household key.
    func credential(from: String, to: String) -> String {
        let message = try! JSONEncoder().encode(["tandem-screen-v1", from, to])
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(key.utf8)))).base64EncodedString()
    }
}

@MainActor final class TrustedSharing: ObservableObject {
    @Published private(set) var directory = ScreenDirectory.load()
    @Published private(set) var approved = UserDefaults.standard.dictionary(forKey: "trustedMacAddresses") as? [String:String] ?? [:]
    @Published var automatic = UserDefaults.standard.bool(forKey: "trustedScreenStandby") {
        didSet { UserDefaults.standard.set(automatic, forKey: "trustedScreenStandby") }
    }
    @Published var input = UserDefaults.standard.bool(forKey: "trustedScreenInput") {
        didSet { UserDefaults.standard.set(input, forKey: "trustedScreenInput") }
    }
    @Published var message = ""
    @Published var login = SMAppService.mainApp.status
    @Published var lastEvent = ""
    @Published var reports = [DeviceReport]()
    @Published var checking = false
    @Published var checked = false
    func checkDevices() async {
        guard !checking, !UserDefaults.standard.bool(forKey:"computerAccessOff"),
              let tool = Bundle.main.url(forAuxiliaryExecutable:"tandem-node") else { return }
        checking = true
        defer { checking = false; checked = true }
        refresh()
        guard let output = try? await ProcessRunner().run(tool,arguments:["devices"],timeout:9),
              output.succeeded, let entries = try? JSONDecoder().decode([DeviceReport].self,from:Data(output.stdout.utf8))
        else { reports = []; return }
        reports = entries
    }
    @Published var nearby: [ScreenPeer] = []
    @Published var linking = false
    func discover() async {
        struct Tailnet: Decodable {
            struct Device: Decodable {
                let HostName, OS: String
                let Online: Bool
                let TailscaleIPs: [String]?
            }
            let Peer: [String:Device]
        }
        refresh()
        nearby = []
        guard let tool = ["/usr/local/bin/tailscale","/opt/homebrew/bin/tailscale","/Applications/Tailscale.app/Contents/MacOS/Tailscale"].first(where: FileManager.default.isExecutableFile(atPath:)),
              let output = try? await ProcessRunner().run(URL(fileURLWithPath:tool), arguments:["status","--json"], timeout:5),
              output.succeeded, let net = try? JSONDecoder().decode(Tailnet.self,from:Data(output.stdout.utf8)) else { return }
        for (id, device) in net.Peer where device.Online && ["macOS","linux","windows"].contains(device.OS) {
            guard let ip = device.TailscaleIPs?.first(where:{ IPv4Address($0) != nil }),
                  directory?.computers.contains(where: { $0.addr == ip }) != true else { continue }
            let peer = ScreenPeer(nodeID:id,name:device.HostName,addr:ip,os:device.OS == "macOS" ? "mac" : device.OS)
            if peer.eligible { nearby.append(peer) }
        }
    }
    func link(_ candidate: ScreenPeer) {
        guard let tool = Bundle.main.url(forAuxiliaryExecutable:"tandem-node"), !linking else { return }
        linking = true
        Task {
            defer { linking = false }
            let result = try? await ProcessRunner().run(tool,arguments:["link",candidate.addr],timeout:10)
            guard result?.succeeded == true else {
                message = "Could not verify this computer. Check Computer Access and the household key on both Macs."
                return
            }
            message = ""
            await discover()
            await checkDevices()
        }
    }
    var permitted: [ScreenPeer] { directory?.peers.filter { approved[$0.id] == $0.addr } ?? [] }
    func refresh() { directory = ScreenDirectory.load(); login = SMAppService.mainApp.status }
    func set(_ peer: ScreenPeer, allowed: Bool, host: MacHost) {
        approved[peer.id] = allowed ? peer.addr : nil
        UserDefaults.standard.set(approved, forKey: "trustedMacAddresses")
        if automatic { resume(host) }
    }
    func resume(_ host: MacHost) {
        guard automatic else { return }
        host.stop()
        refresh()
        guard !UserDefaults.standard.bool(forKey:"computerAccessOff") else {
            message = "Turn on Computer Access in Settings."
            return
        }
        guard let directory, !permitted.isEmpty else {
            message = "Choose a linked Mac to allow access."
            return
        }
        message = ""
        var clients = [String:Data]()
        var names = [String:String]()
        for peer in permitted {
            clients[peer.addr] = Data(directory.credential(from: peer.id, to: directory.id).utf8)
            names[peer.addr] = peer.name
        }
        host.onViewer = { [weak self] address, joined in
            let text = (names[address] ?? "A viewer") + (joined ? " connected to your screen" : " disconnected")
            self?.lastEvent = text
            let content = UNMutableNotificationContent()
            content.title = "Tandem"
            content.body = text
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:UUID().uuidString,content:content,trigger:nil)) { _ in }
        }
        host.start(token: "", usbOnly: false, allowInput: input, trusted: clients)
    }
    func registerLogin(_ enabled: Bool) {
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                message = ""
            } catch { message = error.localizedDescription }
            login = SMAppService.mainApp.status
        }
    }
}

struct TrustedPanel: View {
    @ObservedObject var access: TrustedSharing
    @ObservedObject var host: MacHost
    @AppStorage("computerAccessOff") var off = false
    private func setting(_ label: String, _ value: Binding<Bool>) -> some View {
        HStack {
            Text(label)
            Spacer()
            Toggle(label, isOn:value).labelsHidden()
        }.accessibilityElement(children:.combine)
    }
    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            HStack {
                Label("Automatic sharing",systemImage:"desktopcomputer").font(.headline)
                Spacer()
                Button { Task { await access.discover() } } label: { Image(systemName:"arrow.clockwise") }
                    .buttonStyle(.plain).help("Find Macs on Tailscale").accessibilityLabel("Find Macs on Tailscale")
            }
            Text("Only selected Macs on Tailscale can connect. Capture starts when a viewer connects.").foregroundStyle(Color.muted)
            ForEach(access.directory?.peers ?? []) { peer in
                setting(peer.name, Binding(get:{ access.approved[peer.id] == peer.addr },
                    set:{ access.set(peer, allowed:$0, host:host) }))
            }
            ForEach(access.nearby.filter { $0.os == "mac" }) { candidate in
                Button("Link " + candidate.name) { access.link(candidate) }.disabled(access.linking || off)
            }
            if access.directory?.peers.isEmpty != false {
                Text("Link a Mac on both computers to enable standby.").foregroundStyle(Color.muted)
            }
            setting("Allow keyboard and mouse in standby", $access.input).disabled(access.automatic)
            setting("Keep this Mac available", Binding(get:{ access.automatic },set:{ enabled in
                access.automatic = enabled
                if enabled {
                    access.resume(host)
                    UNUserNotificationCenter.current().requestAuthorization(options:[.alert]) { _,_ in }
                } else { host.stop(); access.message = "" }
            })).disabled(!access.automatic && (off || access.permitted.isEmpty || host.running || host.starting))
            if access.automatic {
                Text(access.message.isEmpty ? host.status : access.message).foregroundStyle(Color.sea)
            }
            if !access.lastEvent.isEmpty { Text(access.lastEvent).font(.callout) }
            if !access.automatic && !access.message.isEmpty { Text(access.message) }
        }.toggleStyle(.switch).task { await access.discover() }
    }
}
