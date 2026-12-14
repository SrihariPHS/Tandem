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
                Text(title).font(.system(size:30,weight:.bold,design:.rounded))
                Text(summary).foregroundStyle(Color.muted).font(.system(size:15)).lineSpacing(4).fixedSize(horizontal:false,vertical:true)
                Divider().padding(.vertical,5)
                content()
            }.frame(maxWidth:494,alignment:.leading).padding(32)
                .background(LinearGradient(colors:[Color.rail,Color.night],startPoint:.top,endPoint:.bottom),in:RoundedRectangle(cornerRadius:26))
                .overlay(RoundedRectangle(cornerRadius:26).strokeBorder(.white.opacity(0.085)))
                .shadow(color:.black.opacity(0.19),radius:18,y:10)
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
        SetupPage(title:"Connect over Wi-Fi",symbol:"wifi",summary:"On Android, open Developer options → Wireless debugging. Use the pairing code once, then connect with the separate port on the main Wireless debugging screen.") {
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
    @AppStorage("macHost") private var host = ""
    @State private var token = ""
    @State private var legacy = false
    var body: some View {
        if viewer.connected {
            VStack(spacing:0) {
                HStack {
                    Text(viewer.status).font(.headline)
                    Spacer()
                    Toggle("Allow input",isOn:$viewer.control).toggleStyle(.switch)
                    Button("Disconnect") { viewer.disconnect() }.buttonStyle(ActionStyle())
                }.padding(20)
                Surface(view:viewer.view).background(.black)
            }
        } else {
            SetupPage(title:"View a Mac",symbol:"desktopcomputer",summary:"On the other Mac, open Share this Mac and choose Private network. Enter the host name and session token shown there.") {
                TextField("Mac name or IP address",text:$host)
                SecureField("Session token",text:$token)
                Toggle("Use original MiniCast ports",isOn:$legacy)
                Text("Starts in view-only mode. Use Tailscale or a trusted LAN because MiniCast sends video and tokens without encryption.").foregroundStyle(Color.muted)
                HStack {
                    if viewer.connecting { ProgressView().controlSize(.small) }
                    Button(viewer.connecting ? "Cancel" : "Connect") {
                        if viewer.connecting { viewer.disconnect() }
                        else { viewer.connect(host:host,token:token,basePort:legacy ? 47474 : 48474); token = "" }
                    }.buttonStyle(ActionStyle(primary:true))
                    Text(viewer.status).foregroundStyle(Color.muted)
                }
            }
        }
    }
}

struct SharePage: View {
    @ObservedObject var model: Workspace
    @ObservedObject var host: MacHost
    @ObservedObject var link: USBLink
    @State private var serial = ""
    @State private var confirm = false
    var selected: AndroidDevice? {
        model.wired.first { $0.serial == serial } ?? (model.wired.count == 1 ? model.wired[0] : nil)
    }
    var active:Bool { host.running || host.starting || link.busy }
    var body: some View {
        SetupPage(title:"Share this Mac",symbol:"rectangle.on.rectangle",summary:"View the main display on a phone or another Mac. Screen recording permission is required. Sharing stays active across tabs until you stop it or quit.") {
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
                LabeledContent("Host",value:model.usbOnly ? "127.0.0.1" : (SCDynamicStoreCopyLocalHostName(nil) as String? ?? ProcessInfo.processInfo.hostName.replacingOccurrences(of:".local",with:"")) + ".local").textSelection(.enabled)
                LabeledContent("Session token") {
                    Text(model.shareToken).font(.system(size:18,weight:.semibold,design:.monospaced)).textSelection(.enabled).foregroundStyle(Color.sea)
                }
                Text("Open View a Mac on the other device and enter the token.").foregroundStyle(Color.muted)
            }
            HStack {
                Button(active ? "Stop sharing" : "Start sharing") { if active { model.stopSharing() } else { start() } }
                    .buttonStyle(ActionStyle(primary:!active,destructive:active)).disabled(!active && model.usbOnly && selected == nil)
                Text(link.error.isEmpty ? host.status : link.error).foregroundStyle(Color.muted)
            }
            HStack {
                Button("Screen recording settings") { open("ScreenCapture") }.buttonStyle(.link)
                if model.allowControl { Button("Accessibility settings") { open("Accessibility") }.buttonStyle(.link) }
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
        SetupPage(title:"Agent access",symbol:"point.3.connected.trianglepath.dotted",summary:"Pair the Android app to use phone tools without USB debugging. Only grant the permissions you need. Unlock requests require your approval on the phone.") {
            HStack {
                Button(relay.running ? "Stop relay" : "Start relay") {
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
                } else { Text("Restart the relay to get a new code. Paired phones can reconnect without a code.") }
            }
            Divider()
            Text("Command line").font(.headline)
            Text("Use the included client for device actions, diagnostics and MCP.").foregroundStyle(Color.muted)
            Text("\"\(Bundle.main.bundlePath)/Contents/MacOS/tandemctl\" --help").font(.system(.callout,design:.monospaced)).textSelection(.enabled)
        }
    }
}
