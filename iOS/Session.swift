import Combine
import CoreGraphics
import Foundation
import Network

/// One connection to one Mac: control and video sockets, auth, decode, and input.
final class RemoteSession: ObservableObject {
    enum Status: Equatable {
        case connecting
        case streaming
        case failed(String)
        case stopped
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var streamSize = CGSize(width: 16, height: 9)
    @Published var remoteControlOn = false

    let host: String
    private let token: Data
    private let queue = DispatchQueue(label: "tandem.session")
    private let decoder = H264Decoder()
    private var control: NWConnection?
    private var video: NWConnection?
    private var connectionID = 0 // queue-only: bumped on every (re)connect so stale callbacks are ignored
    private var lastMoveSent = Date.distantPast // main-thread only
    private weak var input: InputView?

    init(host: String, token: String) {
        self.host = host
        self.token = Data(token.utf8)
        decoder.onFrame = { [weak self] sample in
            DispatchQueue.main.async { self?.input?.show(sample) }
        }
        decoder.onNeedKeyframe = { [weak self] in
            self?.sendControl(Msg.keyframeReq, Data())
        }
    }

    /// Wire the video view to this session: frames in, touches and keys out.
    func attach(_ view: InputView) {
        input = view
        view.onMove = { [weak self] x, y in self?.move(x, y) }
        view.onButton = { [weak self] down, button, x, y, clicks in
            self?.button(down: down, button: button, x: x, y: y, clicks: clicks)
        }
        view.onScroll = { [weak self] dx, dy in self?.scroll(dx, dy) }
        view.onKey = { [weak self] down, code, flags, text in self?.key(down: down, code: code, flags: flags, text: text) }
    }

    func toggleKeyboard() {
        input?.toggleKeyboard()
    }

    // MARK: Connection lifecycle

    func start() {
        queue.async { self.connect() }
    }

    func stop() {
        queue.async { self.teardown() }
        DispatchQueue.main.async { self.status = .stopped }
    }

    private func connect() {
        teardown()
        connectionID += 1
        let id = connectionID
        DispatchQueue.main.async { self.status = .connecting }

        let c = NWConnection(host: NWEndpoint.Host(host),
                             port: NWEndpoint.Port(rawValue: 48474)!,
                             using: minicastTCP())
        control = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self, id == self.connectionID else { return }
            switch state {
            case .ready:
                guard case let .hostPort(address, _)? = c.currentPath?.remoteEndpoint,
                      StreamWire.allows(address,loopbackOnly:false) else {
                    self.fail("Use a local network or Tailscale address.")
                    return
                }
                c.send(content: frame(Msg.auth, self.token), completion: .contentProcessed { _ in })
            case .failed:
                self.fail("Can't reach \(self.host).")
            default:
                break
            }
        }
        c.start(queue: queue)
        receive(c, id: id, parser: FrameParser()) { [weak self] type, payload in
            self?.handleControl(type, payload, id: id)
        }
    }

    private func handleControl(_ type: UInt8, _ payload: Data, id: Int) {
        switch type {
        case Msg.authOK:
            guard payload.count >= 4 else { return }
            var r = Reader(payload)
            let width = CGFloat(r.u16())
            let height = CGFloat(r.u16())
            DispatchQueue.main.async {
                self.streamSize = CGSize(width: width, height: height)
                self.status = .streaming
            }
            startVideo(id: id)
        case Msg.authFail:
            fail("This Mac rejected the token.")
        default:
            break
        }
    }

    private func startVideo(id: Int) {
        let v = NWConnection(host: NWEndpoint.Host(host),
                             port: NWEndpoint.Port(rawValue: 48475)!,
                             using: minicastTCP())
        video = v
        v.stateUpdateHandler = { [weak self] state in
            guard let self, id == self.connectionID else { return }
            switch state {
            case .ready:
                guard case let .hostPort(address, _)? = v.currentPath?.remoteEndpoint,
                      StreamWire.allows(address,loopbackOnly:false) else {
                    self.fail("Use a local network or Tailscale address.")
                    return
                }
                v.send(content: frame(Msg.auth, self.token), completion: .contentProcessed { _ in })
            case .failed:
                self.fail("Video connection failed.")
            default:
                break
            }
        }
        v.start(queue: queue)
        receive(v, id: id, parser: FrameParser()) { [weak self] type, payload in
            self?.handleVideo(type, payload)
        }
    }

    private func handleVideo(_ type: UInt8, _ payload: Data) {
        guard type == Msg.frameKey || type == Msg.frameDelta, payload.count > 8 else { return }
        var r = Reader(payload)
        let ptsUs = r.i64()
        let annexB = r.bytes(r.remaining)
        decoder.submit(annexB, isKey: type == Msg.frameKey, ptsUs: ptsUs)
    }

    private func receive(_ c: NWConnection, id: Int, parser: FrameParser, handler: @escaping (UInt8, Data) -> Void) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { [weak self] data, _, complete, error in
            guard let self, id == self.connectionID else { return }
            if let data, !data.isEmpty {
                guard let messages = try? parser.feed(data) else { self.fail("Invalid video stream."); return }
                for message in messages { handler(message.type, message.payload) }
            }
            if error != nil || complete {
                self.fail("Disconnected from \(self.host).")
                return
            }
            self.receive(c, id: id, parser: parser, handler: handler)
        }
    }

    private func teardown() {
        connectionID += 1 // invalidates every pending callback from the old sockets
        control?.cancel()
        video?.cancel()
        control = nil
        video = nil
        decoder.reset()
    }

    private func fail(_ message: String) {
        teardown()
        DispatchQueue.main.async { self.status = .failed(message) }
    }

    // MARK: Input (called on the main thread from InputView)

    private func sendControl(_ type: UInt8, _ payload: Data) {
        queue.async { [weak self] in
            guard let c = self?.control else { return }
            c.send(content: frame(type, payload), completion: .contentProcessed { _ in })
        }
    }

    private func move(_ x: Float, _ y: Float) {
        guard remoteControlOn else { return }
        // 60 Hz is plenty for a 30 fps stream and keeps the socket quiet.
        let now = Date()
        if now.timeIntervalSince(lastMoveSent) < 1.0 / 60.0 { return }
        lastMoveSent = now
        var p = Data()
        p.appendBE(x)
        p.appendBE(y)
        sendControl(Msg.mouseMove, p)
    }

    private func button(down: Bool, button: UInt8, x: Float, y: Float, clicks: UInt8) {
        guard remoteControlOn else { return }
        var p = Data()
        p.append(button)
        p.appendBE(x)
        p.appendBE(y)
        p.append(clicks)
        sendControl(down ? Msg.mouseDown : Msg.mouseUp, p)
    }

    private func scroll(_ dx: Float, _ dy: Float) {
        guard remoteControlOn else { return }
        var p = Data()
        p.appendBE(dx)
        p.appendBE(dy)
        sendControl(Msg.scroll, p)
    }

    private func key(down: Bool, code: UInt16, flags: UInt32, text: String) {
        guard remoteControlOn else { return }
        var p = Data()
        p.appendBE(code)
        p.appendBE(flags)
        if down {
            let utf8 = Data(text.utf8)
            p.appendBE(UInt16(clamping: utf8.count))
            p.append(utf8)
            sendControl(Msg.keyDown, p)
        } else {
            sendControl(Msg.keyUp, p)
        }
    }
}
