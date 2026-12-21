import SwiftUI
import MotoMirrorCore
import MacStream
import PhoneStream

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Workspace()
    // A login agent owns its own lifetime. Never spawn a second node over it.
    private var managed: Bool {
        FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Library/LaunchAgents/com.srihari.tandem-node.plist")
    }
    private let service = "gui/\(getuid())/com.srihari.tandem-node"
    private func launchctl(_ args: String...) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 }
        catch { return false }
    }
    func setComputerAccess(_ enabled: Bool) {
        if managed {
            let domain = "gui/\(getuid())"
            let plist = NSHomeDirectory() + "/Library/LaunchAgents/com.srihari.tandem-node.plist"
            guard launchctl(enabled ? "enable" : "disable", service) else { NSSound.beep(); return }
            if enabled {
                if !launchctl("print",service) && !launchctl("bootstrap",domain,plist) { NSSound.beep(); return }
            } else if launchctl("print",service) && !launchctl("bootout",service) {
                _ = launchctl("enable",service)
                NSSound.beep()
                return
            }
        } else if enabled { startNode() }
        else if node?.isRunning == true { node?.terminate() }
        UserDefaults.standard.set(!enabled, forKey:"computerAccessOff")
        if model.trust.automatic {
            if enabled { model.trust.resume(model.host) }
            else { model.host.stop(); model.trust.message = "Computer Access is off." }
        }
    }
    private var node: Process?
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !model.previewLayout && UserDefaults.standard.bool(forKey: "relayOn") { model.relay.start() }
        restoreComputerAccess()
        if !model.previewLayout { model.trust.resume(model.host) }
    }
    // The plist can outlive its launchd registration. Respect explicit disables
    // by using bootstrap alone, leaving enable to the user's toggle.
    private func restoreComputerAccess() {
        guard !model.previewLayout, !UserDefaults.standard.bool(forKey:"computerAccessOff") else { return }
        guard managed else { startNode(); return }
        if !launchctl("print", service) {
            let plist = NSHomeDirectory() + "/Library/LaunchAgents/com.srihari.tandem-node.plist"
            if !launchctl("bootstrap", "gui/\(getuid())", plist) {
                NSLog("Tandem could not restore the Computer Access service")
            }
        }
    }
    private func startNode() {
        guard node?.isRunning != true, !model.previewLayout, let url = Bundle.main.url(forAuxiliaryExecutable: "tandem-node") else { return }
        let p = Process()
        p.executableURL = url
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil { node = p }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep trusted phone access available without leaving a window open.
        !model.relay.running && !model.trust.automatic && !model.host.running
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows visible: Bool) -> Bool {
        restoreComputerAccess()
        if !visible { sender.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil) }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if node?.isRunning == true { node?.terminate() }
        Task {
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
@main struct TandemApp: App {
    @AppStorage("computerAccessOff") private var computerAccessOff = false
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("Tandem", id: "primary") {
            Dashboard(model: delegate.model, host: delegate.model.host, relay: delegate.model.relay, setAccess:delegate.setComputerAccess)
                .frame(minWidth: 930, minHeight: 630)

        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 736)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Connection") {
                Toggle("Computer Access", isOn: Binding(get: { !computerAccessOff }, set: { delegate.setComputerAccess($0) }))
                Divider()
                Button("Refresh Devices") { Task { await delegate.model.refresh(force:true) } }.keyboardShortcut("r")
                Button("Stop All Sessions") { Task { await delegate.model.stopAll() } }.keyboardShortcut(".",modifiers:[.command,.shift])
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
        return Dictionary(uniqueKeysWithValues:["phone","icon-192"].compactMap { name in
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
    var setAccess: (Bool) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var selection
    var body: some View {
        VStack(spacing:0) {
            ZStack {
                HStack(spacing:9) {
                    Mark().frame(width:29,height:29)
                    Text("Tandem").font(.system(size:19,weight:.bold)).tracking(-0.6)
                    if model.page != model.page.root {
                        Button { model.select(model.page.root) } label: {
                            Label("Back", systemImage:"chevron.left")
                        }.keyboardShortcut("[",modifiers:.command)
                    }
                    Spacer()
                    Button { Task { model.trust.refresh(); await model.trust.checkDevices(); await model.refresh(force:true) } } label: {
                        Image(systemName:"arrow.clockwise").frame(width:32,height:32)
                    }.buttonStyle(.plain).help("Refresh devices").accessibilityLabel("Refresh devices")
                }
                HStack(spacing:2) {
                    mode("Access","rectangle.connected.to.line.below",.home)
                    mode("Share","square.and.arrow.up",.share)
                    mode("Settings","gearshape",.settings)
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
                case .home, .share, .settings:
                    LibraryPage(model:model, access:model.trust, relay:relay, host:host, setAccess:setAccess)
                case .phone: PhonePage(model:model, phone:model.phone)
                case .wireless: WirelessPage(model:model)
                case .linked(let peer): ViewerPage(viewer:model.viewer, access:model.trust, target:peer)
                case .viewer: ViewerPage(viewer:model.viewer, access:model.trust, target:nil)
                case .standby, .session: SharePage(model:model, host:host, link:model.sharing)
                case .access: AgentPage(relay:relay)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }.background(Color.night.ignoresSafeArea()).tint(.sea)
        .task {
            guard !model.previewLayout else { return }
            while !Task.isCancelled {
                if (NSApp.isActive && [.home,.phone,.wireless,.session].contains(model.page)) || model.recovering || model.phone.connected || model.sharing.serial != nil {
                    await model.refresh()
                }
                try? await Task.sleep(for:.seconds(4))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            if !model.previewLayout { Task { await model.refresh() } }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.didWakeNotification)) { _ in
            if model.trust.automatic && !host.running && !host.starting { model.trust.resume(host) }
            Task { await model.refresh(force:true) }
        }
        .onReceive(Timer.publish(every:1,on:.main,in:.common).autoconnect()) { _ in relay.tick() }
        .onChange(of:host.running || host.starting) { _, active in
            if !active { Task { await model.sharing.close() } }
        }
    }
    func mode(_ title:String,_ symbol:String,_ page:Destination) -> some View {
        let active = model.page.root == page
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
