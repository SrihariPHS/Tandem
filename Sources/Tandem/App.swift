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
    static func adaptive(_ light:Int, _ dark:Int) -> Color {
        Color(nsColor:NSColor(name:nil) { appearance in
            let rgb = appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed:CGFloat(rgb >> 16)/255,green:CGFloat((rgb >> 8)&255)/255,blue:CGFloat(rgb&255)/255,alpha:1)
        })
    }
    static let sea = adaptive(0x5145cd,0xb9afff)
    static let night = adaptive(0xf4f4f7,0x151518)
    static let rail = adaptive(0xffffff,0x242428)
    static let muted = adaptive(0x62626d,0xb5b5bf)
}
struct DeviceArt: View {
    let name:String
    private static let images:[String:NSImage] = {
        let source = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("node/web")
        return Dictionary(uniqueKeysWithValues:["pair","phone","laptop","icon-192"].compactMap { name in
            let url = Bundle.main.url(forResource:name,withExtension:"png") ?? source.appendingPathComponent(name+".png")
            return NSImage(contentsOf:url).map { (name,$0) }
        })
    }()
    var body: some View {
        if let image = Self.images[name] {
            Image(nsImage:image).resizable().interpolation(.high).scaledToFit().accessibilityHidden(true)
        }
    }
}
struct Mark: View {
    var body: some View { DeviceArt(name:"icon-192") }
}
struct Surface: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
struct ActionStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    var primary = false
    var destructive = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size:13,weight:.semibold))
            .padding(.horizontal,17).frame(height:40)
            .foregroundStyle(primary || destructive ? Color.white : Color.primary)
            .background(destructive ? Color.red : primary ? Color(red:0.337,green:0.275,blue:0.808) : Color.rail, in: RoundedRectangle(cornerRadius:13))
            .overlay(RoundedRectangle(cornerRadius:13).strokeBorder(.white.opacity(primary ? 0.22 : 0.09)))
            .shadow(color:.black.opacity(c.isPressed ? 0 : 0.16),radius:4,y:2)
            .opacity(enabled ? (c.isPressed ? 0.78 : 1) : 0.46)
            .scaleEffect(c.isPressed && enabled && !reduced ? 0.96 : 1)
            .animation(.easeOut(duration:0.15),value:c.isPressed)
            .contentShape(Rectangle())
    }
}
struct Dashboard: View {
    @ObservedObject var model: Workspace
    @ObservedObject var host: MacHost
    @ObservedObject var relay: Relay
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var selection
    var body: some View {
        VStack(spacing:0) {
            ZStack {
                HStack(spacing:9) {
                    Mark().frame(width:29,height:29)
                    Text("Tandem").font(.system(size:19,weight:.bold)).tracking(-0.6)
                    Spacer()
                    if host.running || relay.running {
                        Button { Task { await model.shutdown() } } label: { Label("Stop all",systemImage:"stop.circle.fill") }.buttonStyle(.plain).foregroundStyle(.red).help("Stop all sessions")
                    }
                    Menu {
                        Button("All devices in browser",systemImage:"safari") {
                            if let url = URL(string:"http://localhost:48480") { NSWorkspace.shared.open(url) }
                        }
                        Button("Pair over Wi-Fi",systemImage:"wifi") { model.select(.wireless) }
                        Button("Agent access",systemImage:"point.3.connected.trianglepath.dotted") { model.select(.access) }
                        Divider()
                        Button("Refresh devices",systemImage:"arrow.clockwise") { Task { await model.refresh(force:true) } }
                    } label: {
                        Image(systemName:"ellipsis.circle").imageScale(.large).font(.system(size:21)).frame(width:36,height:36)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("All devices and agent access").accessibilityLabel("More options")
                }
                HStack(spacing:2) {
                    mode("Phone","iphone",.phone)
                    mode("View a Mac","laptopcomputer",.viewer)
                    mode("Share","rectangle.on.rectangle",.share)
                }.padding(4).background(Color.primary.opacity(0.055),in:Capsule())
            }.padding(.horizontal,28).padding(.top,26).padding(.bottom,10)
            if model.page == .phone && model.devices.count > 1 {
                Menu(model.device?.displayName ?? "Select phone") {
                    ForEach(model.devices) { device in
                        Button(device.displayName) { model.select(.phone,device:device) }
                    }
                }.fixedSize()
            }
            Group {
                switch model.page {
                case .phone: PhonePage(model:model, phone:model.phone)
                case .wireless: WirelessPage(model:model)
                case .viewer: ViewerPage(viewer:model.viewer)
                case .share: SharePage(model:model, host:host, link:model.sharing)
                case .access: AgentPage(relay:relay)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }.background(Color.night.ignoresSafeArea()).tint(.sea)
        .overlay(alignment:.topTrailing) {
            if relay.running { Circle().fill(.green).frame(width:7,height:7).padding(.top,32).padding(.trailing,28).allowsHitTesting(false) }
        }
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
    func mode(_ title:String,_ symbol:String,_ page:Destination) -> some View {
        let active = model.page == page || (page == .phone && model.page == .wireless)
        return Button { model.select(page) } label: {
            Label(title,systemImage:symbol).font(.system(size:13,weight:.semibold))
                .padding(.horizontal,17).frame(height:33)
                .foregroundStyle(active ? Color.primary : Color.muted)
                .background {
                    if active {
                        Capsule().fill(Color.rail).shadow(color:.black.opacity(0.12),radius:3,y:1)
                            .matchedGeometryEffect(id:"current",in:selection)
                    }
                }.contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
        .animation(reduced || model.previewLayout ? nil : .spring(duration:0.4,bounce:0),value:active)
    }
}
