import SwiftUI

// MARK: Mac list

struct HostListView: View {
    @ObservedObject var store: HostStore
    @State private var editorOpen = false
    @State private var editing: Host?
    @State private var viewing: Host?

    private var welcome: some View {
        VStack(spacing:16) {
            if let file = Bundle.main.path(forResource:"laptop",ofType:"png"),
               let art = UIImage(contentsOfFile:file) {
                Image(uiImage:art).renderingMode(.original).resizable().scaledToFit()
                    .frame(maxWidth:300,maxHeight:205)
                    .shadow(color:.black.opacity(0.14),radius:10,y:8).accessibilityHidden(true)
            }
            Text("Connect to your Mac").font(.title2.bold())
            Text("Choose Share this Mac in Tandem, then enter your Mac’s private address here.")
                .font(.body).foregroundStyle(.secondary).frame(maxWidth:325)
            Button("Add a Mac",systemImage:"plus") { openEditor(nil) }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.top,4)
        }.multilineTextAlignment(.center).padding(24).frame(maxWidth:.infinity)
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.hosts.isEmpty {
                    ViewThatFits(in:.vertical) {
                        welcome
                        ScrollView { welcome }
                    }
                } else {
                    List {
                        ForEach(store.hosts) { host in
                            Button {
                                viewing = host
                            } label: {
                                HostRow(host: host)
                            }
                            .swipeActions(edge: .trailing) {
                                Button("Edit") { openEditor(host) }.tint(.blue)
                            }
                        }
                        .onDelete(perform: store.delete)
                    }
                }
            }
            .navigationTitle("Tandem")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { openEditor(nil) } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add a Mac")
                }
            }
            .sheet(isPresented: $editorOpen) {
                HostEditor(store: store, host: editing)
            }
            .fullScreenCover(item: $viewing) { host in
                RemoteView(host: host, token: store.token(for: host))
            }
        }
    }

    private func openEditor(_ host: Host?) {
        editing = host
        editorOpen = true
    }
}

private struct HostRow: View {
    let host: Host

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "display")
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name).font(.headline)
                Text(host.address)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

// MARK: Add or edit a Mac

struct HostEditor: View {
    let store: HostStore
    let existing: Host?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var address: String
    @State private var token: String

    init(store: HostStore, host: Host?) {
        self.store = store
        self.existing = host
        _name = State(initialValue: host?.name ?? "")
        _address = State(initialValue: host?.address ?? "")
        _token = State(initialValue: host.map { store.token(for: $0) } ?? "")
    }

    private var canSave: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name, such as Mac mini", text: $name)
                    TextField("Tailscale IP or name", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Mac")
                } footer: {
                    Text("On the Mac, run `tailscale ip -4` to get its address.")
                }
                Section {
                    SecureField("Pairing token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Pairing token")
                } footer: {
                    Text("Enter the token from Share this Mac. Update it after restarting sharing. Use Tailscale or a trusted LAN because video and tokens are unencrypted.")
                }
            }
            .navigationTitle(existing == nil ? "Add a Mac" : "Edit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
                        let host = Host(id: existing?.id ?? UUID(),
                                        name: name.trimmingCharacters(in: .whitespaces).isEmpty ? trimmedAddress : name,
                                        address: trimmedAddress)
                        store.save(host, token: token.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}

// MARK: Remote screen

struct RemoteView: View {
    let host: Host
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session: RemoteSession

    init(host: Host, token: String) {
        self.host = host
        _session = StateObject(wrappedValue: RemoteSession(host: host.address, token: token))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteVideo(session: session)
                .ignoresSafeArea()
            if session.status != .streaming {
                StatusCard(message: statusMessage, showsSpinner: session.status == .connecting) {
                    session.start()
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .padding(12)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(.top, 8)
            .padding(.trailing, 12)
            .accessibilityLabel("Close")
        }
        .overlay(alignment: .bottom) {
            controlBar
                .padding(.bottom, 12)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { session.start() }
        .onDisappear { session.stop() }
    }

    private var statusMessage: String {
        switch session.status {
        case .connecting, .stopped: return "Connecting to \(host.name)…"
        case .streaming: return ""
        case .failed(let message): return message
        }
    }

    private var controlBar: some View {
        HStack(spacing: 22) {
            ControlButton(systemImage: "keyboard", label: "Keyboard") {
                session.toggleKeyboard()
            }
            ControlButton(systemImage: session.remoteControlOn ? "hand.point.up.left.fill" : "eye.fill",
                          label: session.remoteControlOn ? "Control on" : "View only") {
                session.remoteControlOn.toggle()
            }
            if case .failed = session.status {
                ControlButton(systemImage: "arrow.clockwise", label: "Retry") {
                    session.start()
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

private struct ControlButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(label)
    }
}

private struct StatusCard: View {
    let message: String
    let showsSpinner: Bool
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            if showsSpinner {
                ProgressView()
                    .tint(.white)
            }
            Text(message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
            if !showsSpinner {
                Button("Try again", action: retry)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: 320)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct RemoteVideo: UIViewRepresentable {
    let session: RemoteSession

    func makeUIView(context: Context) -> InputView {
        let view = InputView()
        session.attach(view)
        return view
    }

    func updateUIView(_ view: InputView, context: Context) {
        view.setStreamSize(session.streamSize)
    }
}
