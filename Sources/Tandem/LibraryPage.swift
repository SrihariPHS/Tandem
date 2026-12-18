import SwiftUI
import MacStream
import ServiceManagement

struct LibraryPage: View {
    @ObservedObject var model: Workspace
    @ObservedObject var access: TrustedSharing
    @ObservedObject var relay: Relay
    @ObservedObject var host: MacHost
    let setAccess: (Bool) -> Void
    @AppStorage("computerAccessOff") private var off = false
    @State private var confirmStop = false

    @State private var finding = false
    @State private var error = ""
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                switch model.page {
                case .home:
                    HStack {
                        heading("Your devices")
                        Spacer()
                        if access.checking { ProgressView().controlSize(.small) }
                        Button { finding.toggle() } label: { Label("Add computer",systemImage:"plus") }
                            .buttonStyle(.plain).foregroundStyle(Color.sea)
                            .popover(isPresented:$finding) {
                                VStack(alignment:.leading,spacing:14) {
                                    Text("Computers on Tailscale").font(.headline)
                                    if off {
                                        Button("Turn on Computer Access in Settings") { finding = false; model.select(.settings) }
                                    } else {
                                        ForEach(access.nearby) { peer in
                                            Button("Link "+peer.name) { access.link(peer) }.disabled(access.linking)
                                        }
                                        if access.nearby.isEmpty { Text("No new computers found. Open Tandem and Tailscale on the other computer.").foregroundStyle(Color.muted) }
                                        if !access.message.isEmpty { Text(access.message) }
                                        Button("Search again") { Task { await access.discover() } }
                                    }
                                }.padding(20).frame(width:310).task { if !off { await access.discover() } }
                            }
                    }
                    group {
                        DeviceTile("companion",relay.phoneName,.phone,relay.connected ? "Connected" : relay.running ? "Waiting for phone" : "Phone access off",online:relay.connected) {
                            Button(relay.connected ? "Open" : "Connect") { model.select(.access) }.buttonStyle(ActionStyle(primary:true))
                        }
                        ForEach(model.devices) { device in
                            Divider().padding(.leading,98)
                            DeviceTile("adb."+device.serial,device.displayName,.phone,device.transport == .usb ? "USB" : "Wi-Fi",online:device.isUsable) {
                                Button("Mirror") { model.select(.phone,device:device) }.buttonStyle(ActionStyle())
                            }
                        }
                        ForEach(access.directory?.computers ?? []) { peer in
                            Divider().padding(.leading,98)
                            computer(peer)
                        }
                    }
                    if !error.isEmpty { Text(error).foregroundStyle(Color.muted) }
                    DisclosureGroup("Other ways to connect") {
                        HStack(spacing:12) {
                            shortcut("Use a session token","key",.viewer)
                            shortcut("USB mirror","cable.connector",.phone)
                            shortcut("Pair over Wi-Fi","wifi",.wireless)
                        }.padding(.vertical,10)
                    }.disclosureGroupStyle(ConnectionDisclosureStyle())
                case .share:
                    heading("Share this Mac")
                    group {
                        row("Trusted Macs",access.automatic ? host.status : "Choose who can connect automatically","person.2.fill",live:access.automatic && host.running) { model.select(.standby) }
                        Divider().padding(.leading,84)
                        row("One-time session",host.running && !access.automatic ? host.status : "Share your screen over USB or a private network","rectangle.on.rectangle",live:host.running && !access.automatic) { model.select(.session) }
                        Divider().padding(.leading,84)
                        row("SSH and files","Manage Remote Login in macOS Settings","terminal") {
                            NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.Sharing-Settings.extension?RemoteLogin")!)
                        }
                    }
                default:
                    heading("Settings")
                    group {
                        VStack(alignment:.leading,spacing:16) {
                            setting("Computer Access","Device discovery and trusted screen sharing",Binding(get:{!off},set:setAccess))
                            Divider()
                            setting("Phone access","Reconnect paired phones while Tandem is running",Binding(get:{relay.running},set:{ enabled in
                                UserDefaults.standard.set(enabled,forKey:"relayOn")
                                if enabled { relay.start() } else { relay.stop() }
                            }))
                            Divider()
                            setting("Open at login","Start Tandem when you sign in",Binding(get:{access.login == .enabled},set:access.registerLogin))
                            if access.login == .requiresApproval { Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() } }
                            if !access.message.isEmpty { Text(access.message).foregroundStyle(Color.muted) }
                        }.padding(22)
                    }
                    Button("Stop all sessions",role:.destructive) { confirmStop = true }
                        .buttonStyle(ActionStyle(destructive:true))
                        .alert("Stop all sessions?",isPresented:$confirmStop) {
                            Button("Stop sessions",role:.destructive) { Task { await model.stopAll() } }
                            Button("Cancel",role:.cancel) {}
                        } message: { Text("This disconnects the phone and turns off automatic screen sharing. Computer Access and SSH stay unchanged.") }
                }
            }.frame(maxWidth:690,alignment:.leading).padding(.vertical,34).padding(.horizontal,28).frame(maxWidth:.infinity)
        }.scrollBounceBehavior(.basedOnSize).onAppear { access.refresh() }
            .task(id:model.page) {
                if model.page == .home && !model.previewLayout && !off { await access.checkDevices() }
            }
    }
    @ViewBuilder private func computer(_ peer:ScreenPeer) -> some View {
        let report = off ? nil : access.reports.first { $0.matches(peer) }
        let fallback = off ? "Computer Access off" : access.checking ? "Checking connection…" : access.checked ? "Status unavailable" : "Linked"
        DeviceTile("node."+peer.id,peer.name,.inferred(peer.name),report?.summary ?? fallback,online:report?.online == true) {
            Button("SSH") {
                error = ""
                var url = URLComponents()
                url.scheme = "ssh"
                url.host = peer.addr
                url.user = UserDefaults.standard.string(forKey:"sshUser.node."+peer.id)
                guard let destination = url.url, NSWorkspace.shared.open(destination) else {
                    error = "Could not open an SSH terminal for "+peer.name
                    return
                }
            }.buttonStyle(ActionStyle()).help("Open an SSH terminal")
            Button(report?.screenOff == true ? "Set up screen" : "Screen") {
                model.select(.linked(peer))
            }.buttonStyle(ActionStyle()).help("View screen or see how to enable sharing")
        }
    }
    private func heading(_ title:String) -> some View {
        Text(title).font(.system(size:32,weight:.bold,design:.rounded)).tracking(-0.7)
    }
    private func group<Content:View>(@ViewBuilder content:() -> Content) -> some View {
        VStack(spacing:0,content:content).background(Color.rail,in:RoundedRectangle(cornerRadius:25,style:.continuous))
            .shadow(color:.black.opacity(0.065),radius:12,y:6)
    }
    private func setting(_ title:String,_ hint:String,_ value:Binding<Bool>) -> some View {
        HStack {
            VStack(alignment:.leading,spacing:4) {
                Text(title).font(.headline)
                Text(hint).foregroundStyle(Color.muted)
            }
            Spacer()
            Toggle(title,isOn:value).labelsHidden().toggleStyle(.switch)
        }
    }
    private func shortcut(_ title:String,_ icon:String,_ page:Destination) -> some View {
        Button { model.select(page) } label: {
            Label(title,systemImage:icon).frame(maxWidth:.infinity)
        }.buttonStyle(ActionStyle())
    }
    private func row(_ title:String,_ hint:String,_ symbol:String,live:Bool = false,action:@escaping () -> Void) -> some View {
        Button(action:action) {
            HStack(spacing:14) {
                Image(systemName:symbol).font(.system(size:23,weight:.medium)).foregroundStyle(Color.sea)
                    .frame(width:54,height:54).background(Color.sea.opacity(0.09),in:RoundedRectangle(cornerRadius:16))
                VStack(alignment:.leading,spacing:5) {
                    Text(title).font(.system(size:16,weight:.semibold))
                    HStack(spacing:6) {
                        if live { Circle().fill(.green).frame(width:7,height:7) }
                        Text(hint).foregroundStyle(Color.muted)
                    }
                }
                Spacer()
                Image(systemName:"chevron.right").font(.headline).foregroundStyle(Color.muted)
            }.padding(.leading,16).padding(.trailing,24).padding(.vertical,13).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct ConnectionDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment:.leading, spacing:0) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(duration:0.24,bounce:0)) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack(spacing:9) {
                    Image(systemName:"chevron.right")
                        .font(.system(size:11,weight:.bold))
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                    configuration.label.font(.headline)
                }
                .padding(.horizontal,12)
                .frame(maxWidth:.infinity,minHeight:42,alignment:.leading)
                .background(Color.primary.opacity(hovering ? 0.055 : 0),in:RoundedRectangle(cornerRadius:12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content.transition(.opacity)
            }
        }
    }
}
