import SwiftUI
import MotoMirrorCore

enum DeviceGlyph: String, CaseIterable {
    case mini = "macmini", desktop = "desktopcomputer", laptop = "laptopcomputer"
    case phone = "iphone", tablet = "ipad", server = "server.rack"
    var title: String {
        switch self {
        case .mini: "Mac mini"
        case .desktop: "Desktop"
        case .laptop: "Laptop"
        case .phone: "Phone"
        case .tablet: "Tablet"
        case .server: "Server"
        }
    }
    static func inferred(_ name:String) -> Self {
        let key = name.lowercased().filter(\.isLetter)
        if key.contains("macmini") { return .mini }
        if key.contains("macbook") { return .laptop }
        return .desktop
    }
}

struct DeviceTile<Actions:View>: View {
    let id: String
    let name: String
    let defaultIcon: DeviceGlyph
    let detail: String
    let online: Bool
    @ViewBuilder let actions: () -> Actions
    @AppStorage private var symbol: String
    @AppStorage private var alias: String
    @State private var editing = false
    @State private var draft = ""
    @State private var choice = ""
    @Environment(\.accessibilityReduceMotion) private var reduced

    init(_ id:String, _ name:String, _ icon:DeviceGlyph, _ detail:String, online:Bool,
         @ViewBuilder actions:@escaping () -> Actions) {
        self.id = id
        self.name = name
        defaultIcon = icon
        self.detail = detail
        self.online = online
        self.actions = actions
        _symbol = AppStorage(wrappedValue:"","deviceIcon."+id)
        _alias = AppStorage(wrappedValue:"","deviceName."+id)
    }
    var title:String { alias.isEmpty ? name : alias }
    func edit() { editing = true }
    var body: some View {
        HStack(spacing:16) {
            Button(action:edit) {
                Image(systemName:(DeviceGlyph(rawValue:symbol) ?? defaultIcon).rawValue)
                    .font(.system(size:29,weight:.medium)).foregroundStyle(Color.sea)
                    .frame(width:62,height:62)
                    .background(Color.sea.opacity(0.105),in:RoundedRectangle(cornerRadius:19))
                    .contentTransition(.symbolEffect(.replace))
                    .animation(reduced ? nil : .easeOut(duration:0.2),value:symbol)
            }.buttonStyle(.plain).help("Change name or icon").accessibilityLabel("Customize "+title)
            VStack(alignment:.leading,spacing:7) {
                Text(title).font(.system(size:17,weight:.semibold)).lineLimit(1).help(title)
                HStack(spacing:7) {
                    Circle().fill(online ? Color.green : Color.secondary.opacity(0.55)).frame(width:7,height:7)
                    Text(detail).foregroundStyle(Color.muted).font(.system(size:13))
                }
            }
            Spacer(minLength:4)
            actions()
            Button(action:edit) { Image(systemName:"ellipsis").frame(width:28,height:32).contentShape(Rectangle()) }
                .buttonStyle(.plain).help("Edit device").accessibilityLabel("Edit "+title)
                .popover(isPresented:$editing,arrowEdge:.leading) {
                    VStack(alignment:.leading,spacing:16) {
                        Text("Customize device").font(.headline)
                        TextField(name,text:$draft).textFieldStyle(.roundedBorder)
                        HStack(spacing:5) {
                            ForEach(DeviceGlyph.allCases,id:\.rawValue) { glyph in
                                let selected = (DeviceGlyph(rawValue:choice) ?? defaultIcon) == glyph
                                Button { choice = glyph.rawValue } label: {
                                    Image(systemName:glyph.rawValue).font(.title2).frame(width:42,height:42)
                                        .foregroundStyle(selected ? Color.sea : Color.primary)
                                        .background(Color.sea.opacity(selected ? 0.16 : 0),in:RoundedRectangle(cornerRadius:11))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).help(glyph.title).accessibilityLabel(glyph.title)
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                        HStack {
                            Button("Reset") { choice = ""; draft = "" }.buttonStyle(.link)
                            Spacer()
                            Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                            Button("Done") {
                                alias = String(draft.trimmingCharacters(in:.whitespacesAndNewlines).prefix(64))
                                symbol = choice
                                editing = false
                            }.keyboardShortcut(.defaultAction)
                        }
                    }.padding(20).frame(width:330)
                    .onAppear { draft = alias; choice = symbol }
                }
        }.padding(.horizontal,20).padding(.vertical,19)
    }
}

struct DeviceReport: Decodable {
    let id: String
    let status: String?
    let manual: String?
    func matches(_ peer:ScreenPeer) -> Bool { id == "screen:"+peer.id && manual == peer.addr }
    var online:Bool { status != "Not responding" && status?.hasPrefix("Uses a different key") != true }
    var screenOff:Bool {
        guard let status else { return false }
        return status.contains("Turn on screen sharing") || status.contains("Start MiniCastHost")
    }
    var summary:String {
        guard online else { return status == "Not responding" ? "Unreachable" : "Link needs attention" }
        if screenOff {
            return "Online · Screen sharing off"
        }
        return "Online"
    }
}
