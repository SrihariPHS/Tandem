import SwiftUI
import MotoMirrorCore
import MacStream
import PhoneStream

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Workspace()
    /// The bundled tandem-node: links this Mac with your other computers and
    /// phones, and serves the Tandem web app. If one is already running
    /// (installed as a login agent), this copy exits at once: the port is taken.
    private var node: Process?
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !model.previewLayout && UserDefaults.standard.bool(forKey: "relayOn") { model.relay.start() }
        guard !model.previewLayout, let url = Bundle.main.url(forAuxiliaryExecutable: "tandem-node") else { return }
        let p = Process()
        p.executableURL = url
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil { node = p }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        node?.terminate()
        Task {
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
@main struct TandemApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("Tandem", id: "primary") {
            Dashboard(model: delegate.model, host: delegate.model.host, relay: delegate.model.relay)
                .frame(minWidth: 930, minHeight: 630)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 736)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Connection") {
                Button("Refresh Devices") { Task { await delegate.model.refresh(force:true) } }.keyboardShortcut("r")
                Button("Stop All Sessions") { Task { await delegate.model.shutdown() } }.keyboardShortcut(".",modifiers:[.command,.shift])
            }
        }
    }
}

extension Color {
    static let sea = Color(red:0.52, green:0.89, blue:0.80)
    static let night = Color(red:0.082, green:0.086, blue:0.114)
    static let rail = Color(red:0.125, green:0.13, blue:0.165)
    static let muted = Color(red:0.72, green:0.74, blue:0.81)
}
struct Mark: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            RoundedRectangle(cornerRadius:w*0.16).stroke(Color(red:0.41,green:0.58,blue:1),lineWidth:w*0.105)
                .frame(width:w*0.71,height:w*0.59).offset(x:w*0.06,y:w*0.08)
            RoundedRectangle(cornerRadius:w*0.16).stroke(Color.sea,lineWidth:w*0.105)
                .frame(width:w*0.56,height:w*0.62).offset(x:w*0.38,y:w*0.31)
        }.aspectRatio(1,contentMode:.fit).accessibilityHidden(true)
    }
}
struct Surface: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
struct ActionStyle: ButtonStyle {
    var primary = false
    var destructive = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size:13,weight:.semibold))
            .padding(.horizontal,17).frame(height:40)
            .foregroundStyle(primary ? Color.night : Color.white)
            .background(destructive ? Color.red.opacity(0.62) : primary ? Color.sea : Color.white.opacity(0.095), in: RoundedRectangle(cornerRadius:10))
            .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(.white.opacity(primary ? 0.22 : 0.09)))
            .shadow(color:.black.opacity(c.isPressed ? 0 : 0.16),radius:4,y:2)
            .opacity(enabled ? (c.isPressed ? 0.78 : 1) : 0.46)
            .contentShape(Rectangle())
    }
}
struct Dashboard: View {
    @ObservedObject var model: Workspace
    @ObservedObject var host: MacHost
    @ObservedObject var relay: Relay
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment:.leading,spacing:5) {
                HStack(spacing:10) {
                    Mark().frame(width:31,height:31)
                    Text("Tandem").font(.system(size:23,weight:.bold,design:.rounded))
                }.padding(.leading,10).padding(.bottom,28)
                section("Phones")
                ScrollView {
                    VStack(spacing:4) {
                        if model.devices.isEmpty {
                            link("Android phone","iphone",.phone)
                        }
                        ForEach(model.devices) { d in
                            link(d.displayName,d.transport == .wireless ? "wifi" : "iphone", .phone, d, d.isUsable)
                        }
                        link("Connect over Wi-Fi","wifi",.wireless)
                    }
                }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: min(200,CGFloat(1+max(1,model.devices.count))*49))
                section("Computers")
                link("View a Mac","desktopcomputer",.viewer)
                link("Share this Mac","rectangle.on.rectangle",.share,nil,host.running)
                Button { if let url = URL(string:"http://localhost:48480") { NSWorkspace.shared.open(url) } } label: {
                    HStack(spacing:11) {
                        Image(systemName:"square.grid.2x2").font(.system(size:15,weight:.medium)).frame(width:19)
                        Text("All devices").font(.system(size:13)).lineLimit(1)
                        Spacer(minLength:1)
                        Image(systemName:"arrow.up.right").font(.system(size:10,weight:.semibold)).foregroundStyle(Color.muted)
                    }.padding(.horizontal,12).frame(height:40).foregroundStyle(Color.white.opacity(0.87)).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Open every computer and phone, including Linux and Windows, in your browser")
                section("Automation")
                link("Agent access","point.3.connected.trianglepath.dotted",.access,nil,relay.running)
                Spacer()
                if host.running || relay.running {
                    Button("Stop all sessions") { Task { await model.shutdown() } }.buttonStyle(ActionStyle(destructive:true))
                }
                Divider().padding(.vertical,10)
                HStack {
                    Text(model.scanning ? "Checking devices…" : "\(model.devices.filter(\.isUsable).count) connected")
                        .font(.callout).foregroundStyle(Color.muted)
                    Spacer()
                    Button { Task { await model.refresh(force:true) } } label: {
                        Image(systemName:"arrow.clockwise").frame(width:26,height:26)
                    }.buttonStyle(.plain).help("Refresh devices  ⌘R")
                }.padding(.horizontal,10)
            }.padding(.horizontal,14).padding(.top,38).padding(.bottom,20)
                .frame(width:224).frame(maxHeight:.infinity).background(LinearGradient(colors:[Color.rail,Color.night],startPoint:.top,endPoint:.bottom))
            Divider()
            Group {
                switch model.page {
                case .phone: PhonePage(model:model, phone:model.phone)
                case .wireless: WirelessPage(model:model)
                case .viewer: ViewerPage(viewer:model.viewer)
                case .share: SharePage(model:model, host:host, link:model.sharing)
                case .access: AgentPage(relay:relay)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }.background(Color.night).tint(.sea)
        .task {
            guard !model.previewLayout else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for:.seconds(4))
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.didWakeNotification)) { _ in
            Task { await model.refresh(force:true) }
        }
        .onReceive(Timer.publish(every:1,on:.main,in:.common).autoconnect()) { _ in relay.tick() }
        .onChange(of:host.running || host.starting) { _, active in
            if !active { Task { await model.sharing.close() } }
        }
    }
    func section(_ title: String) -> some View {
        Text(title).font(.system(size:12,weight:.semibold))
            .foregroundStyle(Color.muted).padding(.leading,12).padding(.top,18).padding(.bottom,5)
    }
    func link(_ title:String, _ symbol:String, _ page:Destination, _ device:AndroidDevice? = nil, _ live:Bool = false) -> some View {
        let active = model.page == page && (device == nil || device == model.device)
        return Button { model.select(page,device:device) } label: {
            HStack(spacing:11) {
                Image(systemName:symbol).font(.system(size:15,weight:.medium)).frame(width:19)
                Text(title).font(.system(size:13,weight:active ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength:1)
                if live { Circle().fill(Color.sea).frame(width:6,height:6).accessibilityLabel("Connected") }
            }.padding(.horizontal,12).frame(height:40)
                .foregroundStyle(active ? Color.sea : Color.white.opacity(0.87))
                .background(active ? Color.sea.opacity(0.14) : .clear,in: RoundedRectangle(cornerRadius:10))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(device.map { "\($0.transport.rawValue.uppercased()) • \($0.serial)" } ?? title)
    }
}
