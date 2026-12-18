import SwiftUI
import MacStream
import MotoMirrorCore
import SystemConfiguration

struct SetupPage<Content:View>: View {
    let title:String
    let symbol:String
    let summary:String
    @ViewBuilder let content: () -> Content
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:19) {
                Image(systemName:symbol).font(.system(size:34,weight:.medium)).foregroundStyle(Color.sea)
                Text(title).font(.system(size:28,weight:.bold)).tracking(-0.7)
                Text(summary).foregroundStyle(Color.muted).font(.system(size:15)).lineSpacing(4).fixedSize(horizontal:false,vertical:true)
                Divider().padding(.vertical,5)
                content()
            }.frame(maxWidth:494,alignment:.leading).padding(32)
                .background(Color.rail,in:RoundedRectangle(cornerRadius:26))
                .overlay(RoundedRectangle(cornerRadius:26).strokeBorder(.white.opacity(0.085)))
                .shadow(color:.black.opacity(0.045),radius:2,y:1)
                .shadow(color:.black.opacity(0.065),radius:15,y:8)
                .padding(.horizontal,30).padding(.vertical,40)
                .frame(maxWidth:.infinity,alignment:.center)
                .textFieldStyle(.roundedBorder).controlSize(.large)
        }.scrollBounceBehavior(.basedOnSize)
    }
}

struct WirelessPage: View {
    @ObservedObject var model: Workspace
    @State private var address = ""
    @State private var pairingPort = ""
    @State private var code = ""
    @State private var port = ""
    @State private var services = [ADBMDNSService]()
    @State private var status = ""
    @State private var busy = false
    var body: some View {
        SetupPage(title:"Connect over Wi-Fi",symbol:"wifi",summary:"On Android, open Developer options → Wireless debugging. Pair once with a code. To reconnect, use the port on the Wireless debugging screen.") {
            HStack {
                TextField("Phone IP or Tailscale name",text:$address)
                Button("Find nearby") { discover() }.buttonStyle(ActionStyle())
            }
            if !services.isEmpty {
                ForEach(services) { s in
                    Button("\(s.kind == .pairing ? "Pair" : "Connect")  ·  \(s.hostPort)") {
                        address = s.host
                        fill(s.host)
                    }.buttonStyle(.link)
                }
            }
            Text("First connection").font(.headline)
            HStack {
                TextField("Pairing port",text:$pairingPort)
                SecureField("Six-digit code",text:$code)
                Button("Pair") { run(pair:true) }.buttonStyle(ActionStyle()).disabled(code.isEmpty || busy)
            }
            Text("Already paired").font(.headline)
            HStack {
                TextField("Connection port",text:$port)
                Button("Connect") { run(pair:false) }.buttonStyle(ActionStyle(primary:true)).disabled(port.isEmpty || busy)
            }
            if busy { ProgressView().controlSize(.small) }
            Text(model.adb == nil ? "Install adb to continue." : status).foregroundStyle(Color.muted)
        }
    }
    func fill(_ host:String) {
        if let pair = services.first(where:{ $0.host == host && $0.kind == .pairing }) { pairingPort = String(pair.port) }
        if let target = services.first(where:{ $0.host == host && $0.kind == .connect }) { port = String(target.port) }
    }
    func discover() {
        guard let client = model.client, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                services = try await client.mdnsServices().filter { $0.kind != .unknown }
                status = services.isEmpty ? "No phones advertised. Enter the address manually." : ""
                if let first = services.first, Set(services.map(\.host)).count == 1 { address = first.host; fill(address) }
            } catch { status = error.localizedDescription }
        }
    }
    func run(pair: Bool) {
        guard let client = model.client, !busy else { return }
        let host = address
        let number = Int(pair ? pairingPort : port) ?? 0
        let input = code
        busy = true
        Task {
            defer { busy = false }
            do {
                if pair {
                    _ = try await client.pair(host:host,port:number,code:input)
                    code = ""
                    status = "Paired. Enter the connection port to finish."
                } else {
                    status = try await client.connect(host:host,port:number)
                    await model.refresh(force:true)
                    let target = try WirelessAddress(host:host,port:number)
                    if let d = model.devices.first(where: { $0.serial == target.hostPort }) { model.select(.phone,device:d) }
                }
            } catch { status = error.localizedDescription }
        }
    }
}

struct ViewerPage: View {
    @ObservedObject var viewer: MacViewer
    @ObservedObject var access: TrustedSharing
    let target: ScreenPeer?
    @State private var verifying = false
    @State private var problem = ""
    private var screenOff:Bool {
        guard let target else { return false }
        return access.reports.first { $0.matches(target) }?.screenOff == true
    }
    private var deviceTitle:String {
        guard let target else { return "Use a session token" }
        let name = UserDefaults.standard.string(forKey:"deviceName.node."+target.id) ?? ""
        return name.isEmpty ? target.name : name
    }
    private var icon:String {
        guard let target else { return "key" }
        let saved = UserDefaults.standard.string(forKey:"deviceIcon.node."+target.id) ?? ""
        return (DeviceGlyph(rawValue:saved) ?? .inferred(target.name)).rawValue
    }
    @MainActor private func connect(_ peer:ScreenPeer) async {
        guard !verifying else { return }
        verifying = true
        defer { verifying = false }
        problem = ""
        if peer.os != "mac" {
            guard let tool = Bundle.main.url(forAuxiliaryExecutable:"tandem-node"),
                  let result = try? await ProcessRunner().run(tool,arguments:["check",peer.addr],timeout:9),
                  result.succeeded,
                  let verified = try? JSONDecoder().decode(ScreenPeer.self,from:Data(result.stdout.utf8)),
                  verified == peer else {
                problem = "Couldn’t verify this computer. Check that Tandem and Tailscale are running on it."
                return
            }
        }
        guard !Task.isCancelled else { return }
        access.refresh()
        guard let directory = access.directory, directory.computers.contains(peer) else {
            problem = "This link has changed. Return to Access and refresh your devices."
            return
        }
        viewer.connect(host:peer.addr,token:peer.os == "mac" ? directory.credential(from:directory.id,to:peer.id) : directory.key)
    }
    @State private var attempt = 0
    @State private var startedAttempt = -1
    @AppStorage("macHost") private var host = ""
    @State private var token = ""
    @State private var legacy = false
    var body: some View {
        if viewer.connected {
            VStack(spacing:0) {
                HStack {
                    Label(target == nil ? viewer.status : deviceTitle,systemImage:icon).font(.headline)
                    Spacer()
                    Toggle("Allow input",isOn:$viewer.control).toggleStyle(.switch)
                    Button("Disconnect") { viewer.disconnect() }.buttonStyle(ActionStyle())
                }.padding(20)
                Surface(view:viewer.view).background(.black)
            }
        } else {
            SetupPage(title:deviceTitle,symbol:icon,summary:screenOff ? "Screen sharing is off on this computer." : "Sessions start in view-only mode.") {
                if viewer.status != "Disconnected" { Text(target.map { viewer.status.replacingOccurrences(of:$0.addr,with:deviceTitle) } ?? viewer.status).foregroundStyle(Color.muted) }
                if viewer.connecting {
                    Button("Cancel") { viewer.disconnect() }.buttonStyle(ActionStyle())
                } else if let target {
                    if verifying { ProgressView("Verifying computer…") }
                    if !problem.isEmpty { Text(problem).foregroundStyle(Color.muted) }
                    if target.os == "mac" {
                        Text("On \(deviceTitle), open Tandem → Share → Trusted Macs. Allow the Mac you’re connecting from and turn on “Keep this Mac available”.").foregroundStyle(Color.muted)
                    }
                    Button(screenOff ? "Try again" : "Reconnect") { attempt += 1 }
                        .buttonStyle(ActionStyle(primary:true)).disabled(verifying)
                } else {
                    TextField("Mac name or IP address",text:$host)
                    SecureField("Session token",text:$token)
                    DisclosureGroup("Compatibility") {
                        Toggle("Use original MiniCast ports",isOn:$legacy)
                    }
                    Text("Use Tailscale or a trusted LAN. Video and tokens travel without encryption.").foregroundStyle(Color.muted)
                    Button("Connect") {
                        viewer.connect(host:host,token:token,basePort:legacy ? 47474 : 48474)
                        token = ""
                    }.buttonStyle(ActionStyle(primary:true)).disabled(host.isEmpty || token.isEmpty)
                }
            }.task(id:attempt) {
                guard let target, startedAttempt != attempt, !viewer.connecting, !viewer.connected,
                      attempt > 0 || !screenOff else { return }
                startedAttempt = attempt
                await connect(target)
            }
        }
    }
}

struct SharePage: View {
    @ObservedObject var model: Workspace
    @ObservedObject var host: MacHost
    @ObservedObject var link: USBLink
    @State private var serial = ""
    @AppStorage("trustedScreenStandby") private var automatic = false
    @State private var confirm = false
    var selected: AndroidDevice? {
        model.wired.first { $0.serial == serial } ?? (model.wired.count == 1 ? model.wired[0] : nil)
    }
    var active:Bool { host.running || host.starting || link.busy }
    var body: some View {
        SetupPage(title:model.page == .standby ? "Trusted Macs" : "One-time session",symbol:"rectangle.on.rectangle",summary:"macOS requires Screen Recording permission to share your display.") {
            if model.page == .standby {
            TrustedPanel(access:model.trust, host:host)
            } else if automatic {
                Text("Turn off automatic sharing in Trusted Macs to start a one-time session.")
                Button("Trusted Macs") { model.select(.standby) }
            } else {
            Group {
                Picker("Connection",selection:$model.usbOnly) {
                    Text("USB only").tag(true)
                    Text("Private network").tag(false)
                }.labelsHidden().pickerStyle(.segmented)
                if model.usbOnly {
                    if model.wired.count > 1 {
                        Picker("Phone",selection:$serial) {
                            Text("Choose phone").tag("")
                            ForEach(model.wired) { d in Text("\(d.displayName) • \(d.serial)").tag(d.serial) }
                        }
                    } else { Text(selected?.displayName ?? "Connect an authorised Android phone by USB.").foregroundStyle(Color.muted) }
                    if let selected {
                        Button("Install Android app…") { confirm = true }.buttonStyle(.link).disabled(model.busy)
                            .alert("Install Tandem on \(selected.displayName)?",isPresented:$confirm) {
                                Button("Install") { model.install(selected) }
                                Button("Cancel",role:.cancel) {}
                            } message: { Text("This installs or updates the bundled Android app. Permissions remain under your control.") }
                    }
                    if model.busy { ProgressView().controlSize(.small) }
                    if !model.message.isEmpty { Text(model.message).foregroundStyle(Color.sea) }
                } else {
                    Text("Use Tailscale or a trusted LAN. Video and tokens use plain TCP. Keep these ports private.").foregroundStyle(.orange)
                }
                Toggle("Allow mouse and keyboard control",isOn:$model.allowControl).toggleStyle(.switch)
            }.disabled(active)
            if host.running {
                if model.usbOnly { Label("Connected by USB",systemImage:"cable.connector") }
                else { LabeledContent("Host",value:(SCDynamicStoreCopyLocalHostName(nil) as String? ?? ProcessInfo.processInfo.hostName.replacingOccurrences(of:".local",with:"")) + ".local").textSelection(.enabled) }
                LabeledContent("Session token") {
                    Text(model.shareToken).font(.system(size:18,weight:.semibold,design:.monospaced)).textSelection(.enabled).foregroundStyle(Color.sea)
                }
                Text("On the other Mac, choose Access → Use a session token.").foregroundStyle(Color.muted)
            }
            HStack {
                Button(active ? "Stop sharing" : "Start sharing") { if active { model.stopSharing() } else { start() } }
                    .buttonStyle(ActionStyle(primary:!active,destructive:active)).disabled(!active && model.usbOnly && selected == nil)
                Text(link.error.isEmpty ? host.status : link.error).foregroundStyle(Color.muted)
            }
            }
            HStack {
                Button("Screen recording settings") { open("ScreenCapture") }.buttonStyle(.link)
                if model.allowControl || automatic { Button("Accessibility settings") { open("Accessibility") }.buttonStyle(.link) }
            }
        }
    }
    func start() {
        link.error = ""
        let target = selected, wired = model.usbOnly, input = model.allowControl
        Task {
            if wired {
                guard let target, await link.open(target) else { return }
            }
            let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
            model.shareToken = String((0..<16).map { _ in alphabet.randomElement()! })
            host.start(token:model.shareToken,usbOnly:wired,allowInput:input)
            if !host.starting && !host.running { await link.close() }
        }
    }
    func open(_ pane:String) {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") { NSWorkspace.shared.open(url) }
    }
}

struct AgentPage: View {
    @ObservedObject var relay: Relay
    var body: some View {
        SetupPage(title:"Phone access",symbol:"iphone",summary:"Paired phones connect automatically while Tandem is running. You can close this window and keep using your phone.") {
            HStack {
                Button(relay.running ? "Turn off phone access" : "Connect phone") {
                    // Remembered, so a paired phone reconnects after Tandem restarts.
                    UserDefaults.standard.set(!relay.running, forKey: "relayOn")
                    if relay.running { relay.stop() } else { relay.start() }
                }.buttonStyle(ActionStyle(primary:!relay.running,destructive:relay.running))
                Text(relay.connected ? "Phone connected" : relay.status).foregroundStyle(relay.connected ? Color.sea : Color.muted)
            }
            if relay.connected {
                HStack {
                    Button("Read screen") { relay.request("snapshot") }.buttonStyle(ActionStyle())
                    Button("Request unlock") { relay.request("unlock") }.buttonStyle(ActionStyle())
                }.disabled(relay.waiting)
                Text(relay.response).font(.system(.callout,design:.monospaced)).textSelection(.enabled)
                Group { if relay.sharing {
                    Surface(view:relay.screen).aspectRatio(relay.screenSize,contentMode:.fit)
                        .frame(maxHeight:520).clipShape(RoundedRectangle(cornerRadius:16,style:.continuous))
                        .accessibilityLabel("Live phone screen")
                        .transition(.opacity.combined(with:.scale(scale:0.97)))
                } else {
                    Text("To see the phone here, tap Share phone screen with Mac in Tandem on Android.").foregroundStyle(Color.muted)
                } }.animation(.easeOut(duration:0.2),value:relay.sharing)
            } else if relay.running {
                if !relay.code.isEmpty {
                    Text(relay.code).tracking(7).font(.system(size:38,weight:.semibold,design:.monospaced)).foregroundStyle(Color.sea)
                    Text("In Tandem on Android, enter this code under Phone access. It works once for five minutes on your local network.").foregroundStyle(Color.muted)
                } else {
                    Button("Pair a new phone") { relay.start(pairingRequested:true) }.buttonStyle(ActionStyle())
                }
            }
        }
    }
}
