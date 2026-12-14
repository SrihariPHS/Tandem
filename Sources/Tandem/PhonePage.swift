import SwiftUI
import PhoneStream
import MotoMirrorCore
import UniformTypeIdentifiers

struct PhonePage: View {
    @ObservedObject var model: Workspace
    @ObservedObject var phone: PhoneViewer
    @State private var tool: PhoneTool?
    @State private var confirmInstall = false
    @State private var expanded = false
    var active: Bool { phone.connected || phone.connecting }
    var body: some View {
        Group {
            if let device = model.device, device.isUsable {
                VStack(spacing:0) {
                    HStack(spacing:14) {
                        VStack(alignment:.leading,spacing:4) {
                            Text(device.displayName).font(.title2.bold())
                            HStack(spacing:6) {
                                Circle().fill(Color.sea).frame(width:7,height:7)
                                Text(device.transport == .wireless ? "Wireless" : device.transport == .usb ? "USB connected" : "Connected")
                                if let version = model.details?.androidVersion { Text("·  Android \(version)") }
                                if let level = model.details?.battery?.level { Label("\(level)%",systemImage:model.details?.battery?.isCharging == true ? "battery.100.bolt" : "battery.75") }
                            }.font(.callout).foregroundStyle(Color.muted)
                        }
                        Spacer()
                        if phone.recording { Label("Recording",systemImage:"record.circle").foregroundStyle(.red) }
                        Button { expanded.toggle() } label: { Image(systemName:"sidebar.right").font(.title3) }
                            .buttonStyle(.plain).help("Toggle phone tools")
                        Button { if active { phone.disconnect() } else { model.startMirror() } } label: {
                            Label(active ? "Stop" : "Start mirroring",systemImage:active ? "stop.fill" : "play.fill")
                        }.buttonStyle(ActionStyle(primary:!active)).disabled(model.scrcpy == nil)
                    }.padding(.horizontal,24).padding(.vertical,18)
                    Divider()
                    HStack(spacing:0) {
                        VStack(spacing:12) {
                            ZStack {
                                if phone.connected {
                                    Surface(view:phone.view).aspectRatio(phone.size, contentMode:.fit).background(.black)
                                } else { Standby().padding(8) }
                            }.frame(maxWidth:.infinity,maxHeight:.infinity)
                            if !phone.connected {
                                HStack {
                                    if phone.connecting { ProgressView().controlSize(.small) }
                                    Text(model.scrcpy == nil ? "Install scrcpy 5.0.1 to start." : phone.status)
                                        .multilineTextAlignment(.center).foregroundStyle(Color.muted)
                                }
                            }
                            if !phone.movieStatus.isEmpty { Text(phone.movieStatus).foregroundStyle(Color.muted) }
                            HStack(spacing:12) {
                                nav("chevron.left","Back") { phone.key(4) }
                                nav("circle","Home") { phone.key(3) }
                                nav("square","Recent apps") { phone.key(187) }
                                Divider().frame(height:16)
                                nav("rotate.right","Rotate") { phone.rotate() }
                                nav("speaker.minus","Volume down") { phone.key(25) }
                                nav("speaker.plus","Volume up") { phone.key(24) }
                            }.padding(.horizontal,13).padding(.vertical,6)
                                .background(.white.opacity(0.07),in:Capsule()).disabled(!phone.connected || !phone.control)
                        }.padding(18).background(Backdrop())
                        if !expanded {
                            Divider()
                            inspector(device).frame(width:246)
                        }
                    }
                }
                .sheet(item:$tool) { selection in
                    if let actions = model.actions { ToolSheet(tool:selection,device:device,actions:actions) }
                }
                .alert("Install Tandem on \(device.displayName)?",isPresented:$confirmInstall) {
                    Button("Install") { model.install(device) }
                    Button("Cancel",role:.cancel) {}
                } message: { Text("Installs the bundled Android app for Mac viewing and optional agent access. Existing Tandem data is kept. No permissions are granted automatically.") }
            } else { onboarding }
        }
    }
    var onboarding: some View {
        HStack(spacing:50) {
            Standby().frame(width:218,height:456)
            VStack(alignment:.leading,spacing:18) {
                Label("ANDROID", systemImage:"cable.connector").font(.system(size:11,weight:.bold)).tracking(1.4).foregroundStyle(Color.sea)
                Text(model.device == nil ? "Connect your phone" : "Check your phone").font(.system(size:30,weight:.bold,design:.rounded))
                Text(model.issue ?? (model.device != nil ? "Unlock your phone and accept the USB debugging prompt for this Mac. If it’s offline, reconnect the cable." : "Use a USB-C data cable and turn on USB debugging in Developer options. Approve this Mac on your phone when asked."))
                    .font(.system(size:15)).foregroundStyle(Color.muted).lineSpacing(4).fixedSize(horizontal:false,vertical:true)
                HStack {
                    Button { Task { await model.refresh(force:true) } } label: { Label("Check USB", systemImage:"arrow.clockwise") }
                        .buttonStyle(ActionStyle(primary:true)).disabled(model.scanning)
                    Button("Use Wi-Fi") { model.select(.wireless) }.buttonStyle(ActionStyle())
                }.padding(.top,6)
                Divider().padding(.vertical,6)
                Text("No Android app is needed for mirroring. To see this Mac on your phone, choose Share this Mac.").foregroundStyle(Color.muted).lineSpacing(3)
            }.frame(maxWidth:320,alignment:.leading)
        }.padding(36).frame(maxWidth:.infinity,maxHeight:.infinity).background(Backdrop())
    }
    func nav(_ icon:String,_ name:String, action:@escaping ()->Void) -> some View {
        Button(action:action) { Image(systemName:icon).font(.system(size:15,weight:.medium)).frame(width:30,height:30).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(name).accessibilityLabel(name)
    }
    func inspector(_ d: AndroidDevice) -> some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                Text("Mirror").font(.headline)
                Picker("Longest side in pixels",selection:$model.quality) {
                    Text("720").tag(720)
                    Text("1440").tag(1440)
                    Text("Full").tag(0)
                }.labelsHidden().pickerStyle(.segmented).disabled(active)
                Toggle("Allow input", isOn:$phone.control).toggleStyle(.switch).controlSize(.small)
                Divider().padding(.vertical,4)
                Text("Tools").font(.headline)
                row("camera","Save screenshot") { model.screenshot(d) }
                row(phone.recording ? "stop.circle.fill" : "record.circle",phone.recording ? "Finish recording" : phone.saving ? "Saving…" : "Record video") {
                    if phone.recording { phone.stopRecording(); return }
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.mpeg4Movie]
                    panel.nameFieldStringValue = "Tandem \(Int(Date().timeIntervalSince1970)).mp4"
                    if panel.runModal() == .OK, let url = panel.url { phone.record(to:url) }
                }.disabled(!phone.connected || phone.saving)
                row("arrow.up.doc","Send file") { model.sendFile(d) }
                row("arrow.down.doc","Get a download") { tool = .files }
                row("square.grid.2x2","Open an app") { tool = .apps }.disabled(!phone.control)
                row("viewfinder","Inspect screen") { tool = .screen }
                row("arrow.down.app","Install Tandem") { confirmInstall = true }
                if let actions = model.actions {
                    row("sun.max","Wake screen") { model.perform { try await actions.wake(serial:d.serial); return "Wake request sent" } }.disabled(!phone.control)
                }
                if model.busy { ProgressView().controlSize(.small) }
                if !model.message.isEmpty { Text(model.message).font(.callout).foregroundStyle(Color.sea).textSelection(.enabled) }
                if let issue = model.issue { Text(issue).foregroundStyle(.orange) }
                Divider().padding(.vertical,4)
                if let screen = model.details?.screen {
                    LabeledContent("Display",value:"\(screen.width) × \(screen.height)")
                }
                if let storage = model.details?.storage {
                    LabeledContent("Free space",value: ByteCountFormatter.string(fromByteCount:storage.availableBytes,countStyle:.file))
                    ProgressView(value:min(1,max(0,storage.usedFraction))).tint(.sea)
                }
            }.padding(21)
        }.background(Color.rail.opacity(0.52))
    }
    func row(_ icon:String,_ title:String,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:11) {
                Image(systemName:icon).foregroundStyle(Color.sea).frame(width:18)
                Text(title)
                Spacer()
            }.frame(height:22).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(model.busy && !phone.recording)
    }
}
struct Backdrop: View {
    var body: some View {
        RadialGradient(colors:[Color(red:0.12,green:0.2,blue:0.27),Color.night],center:.center,startRadius:0,endRadius:440)
    }
}
struct Standby: View {
    var body: some View {
        ZStack(alignment:.top) {
            LinearGradient(colors:[Color(red:0.12,green:0.22,blue:0.35),Color(red:0.055,green:0.09,blue:0.17)],startPoint:.topLeading,endPoint:.bottomTrailing)
            Canvas { c,s in
                let w = s.width, h = s.height
                for i in 0..<65 {
                    let t = CGFloat(i)/64
                    var p = Path()
                    p.move(to:CGPoint(x:-w*0.2,y:h*(0.32+t*0.54)))
                    p.addCurve(to:CGPoint(x:w*1.2,y:h*(0.56-t*0.34)),
                               control1:CGPoint(x:w*(0.24+t*0.38),y:h*(1.22-t*0.43)),
                               control2:CGPoint(x:w*(0.58-t*0.32),y:h*(0.12+t*0.47)))
                    c.stroke(p,with:.linearGradient(Gradient(colors:[Color.blue.opacity(0.15),Color(red:0.39,green:0.59,blue:1),Color.sea,Color.sea.opacity(0.15)]),startPoint:.zero,endPoint:CGPoint(x:w,y:h*0.4)),lineWidth:max(0.65,w/275))
                }
            }
            Mark().frame(width:44,height:44).padding(.top,62)
            Circle().fill(.black.opacity(0.82)).frame(width:10,height:10).padding(.top,9)
            Capsule().fill(.white.opacity(0.68)).frame(width:68,height:3).frame(maxHeight:.infinity,alignment:.bottom).padding(.bottom,10)
        }.clipShape(RoundedRectangle(cornerRadius:27)).padding(6)
            .background(.black,in:RoundedRectangle(cornerRadius:33))
            .overlay(RoundedRectangle(cornerRadius:33).stroke(LinearGradient(colors:[.white.opacity(0.52),.gray.opacity(0.15),.white.opacity(0.4)],startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:2))
            .aspectRatio(0.48,contentMode:.fit).shadow(color:.black.opacity(0.45),radius:25,y:15).accessibilityHidden(true)
    }
}

enum PhoneTool: String, Identifiable {
    case files = "Downloads", apps = "Installed apps", screen = "Screen contents"
    var id: Self { self }
}
struct ToolSheet: View {
    let tool: PhoneTool
    let device: AndroidDevice
    let actions: DeviceActions
    @State private var entries = [String]()
    @State private var query = ""
    @State private var status = ""
    @State private var loading = true
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text(tool.rawValue).font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if loading { ProgressView().controlSize(.small) }
            if !status.isEmpty { Text(status).foregroundStyle(Color.muted).textSelection(.enabled) }
            if tool == .screen {
                ScrollView { Text(entries.first ?? "").font(.system(.body,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }
            } else {
                TextField("Search",text:$query).textFieldStyle(.roundedBorder)
                List(entries.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) },id:\.self) { item in
                    HStack {
                        Text(item).lineLimit(2)
                        Spacer()
                        Button(tool == .apps ? "Open" : "Save…") { run(item) }.disabled(loading)
                    }
                }
            }
            Spacer(minLength:0)
        }.padding(24).frame(width:560,height:480)
        .task {
            defer { loading = false }
            do {
                switch tool {
                case .apps: entries = try await actions.packages(serial:device.serial,includeSystem:false).map(\.package)
                case .files: entries = try await actions.listFiles(serial:device.serial,remote:"/sdcard/Download/")
                case .screen: entries = [try await actions.snapshot(serial:device.serial).render()]
                }
                if entries.isEmpty { status = "No items found." }
            } catch { status = error.localizedDescription }
        }
    }
    func run(_ item:String) {
        Task {
            loading = true
            defer { loading = false }
            do {
                if tool == .apps {
                    _ = try await actions.launchApp(serial:device.serial,package:item)
                    dismiss()
                } else {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = item
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID())")
                    _ = try await actions.pull(serial:device.serial,remote:"/sdcard/Download/"+item,local:tmp.path)
                    if FileManager.default.fileExists(atPath:url.path) {
                        _ = try FileManager.default.replaceItemAt(url, withItemAt:tmp)
                    } else { try FileManager.default.moveItem(at:tmp,to:url) }
                    status = "Saved \(url.lastPathComponent)"
                }
            } catch { status = error.localizedDescription }
        }
    }
}
