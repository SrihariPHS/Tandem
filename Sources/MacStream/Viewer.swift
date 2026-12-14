import AppKit
import Network
import AVFoundation
import Combine

@MainActor public final class MacViewer: ObservableObject {
    @Published public private(set) var status = "Disconnected"
    @Published public private(set) var connected = false
    @Published public private(set) var connecting = false
    @Published public var control = false
    public var view: NSView { surface }
    private let surface = VideoView(frame:.zero)
    private var key = Data()
    private var decoder: H264Decoder?
    private var commands: NWConnection?
    private var video: NWConnection?
    private var lastMoveSent = Date.distantPast
    private var id = UUID()
    private var authenticated = false
    private var host = ""
    private var base: UInt16 = 48474

    public init() {
        surface.setup()
        surface.onMouseMove = { [weak self] x,y in self?.move(x,y) }
        surface.onMouseButton = { [weak self] d,b,x,y,n in self?.button(down:d,button:b,x:x,y:y,clicks:n) }
        surface.onScroll = { [weak self] x,y in self?.scroll(x,y) }
        surface.onKey = { [weak self] d,c,f,t in self?.key(down:d,code:c,flags:f,text:t) }
    }
    public func connect(host: String, token: String, basePort: UInt16 = 48474) {
        disconnect()
        guard let token = StreamWire.tokenData(token) else { status = "Enter the host token."; return }
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.host.isEmpty, basePort > 0, basePort < .max else { status = "Enter a host."; return }
        base = basePort
        key = token
        connecting = true
        status = "Connecting to \(host)…"
        let session = id
        let decoder = H264Decoder()
        self.decoder = decoder
        decoder.onFrame = { [weak self] sample in
            DispatchQueue.main.async {
                guard let self, self.id == session else { return }
                if !self.connected {
                    self.connected = true
                    self.connecting = false
                    self.status = "Connected to \(host)"
                    self.key = Data()
                }
                if let dimensions = sample.formatDescription?.dimensions {
                    self.surface.streamW = Int(dimensions.width)
                    self.surface.streamH = Int(dimensions.height)
                }
                self.surface.displayLayer.sampleBufferRenderer.enqueue(sample)
            }
        }
        decoder.onNeedKeyframe = { [weak self] in
            DispatchQueue.main.async { if self?.id == session { self?.sendControl(Msg.keyframeReq,Data()) } }
        }
        open(video: false)
        DispatchQueue.main.asyncAfter(deadline: .now()+12) { [weak self] in
            guard let self, self.id == session, self.connecting else { return }
            self.fail("No video received. Check the host address and screen recording permission.")
        }
    }
    public func disconnect() {
        id = UUID()
        commands?.cancel()
        video?.cancel()
        commands = nil
        video = nil
        decoder?.reset()
        decoder = nil
        surface.displayLayer.flushAndRemoveImage()
        connected = false
        connecting = false
        authenticated = false
        control = false
        key = Data()
        status = "Disconnected"
    }
    private func fail(_ message: String) {
        disconnect()
        status = message
    }
    private func open(video isVideo: Bool) {
        let c = NWConnection(host: NWEndpoint.Host(host),port: NWEndpoint.Port(rawValue: base + (isVideo ? 1 : 0))!,using:minicastTCP())
        if isVideo { video = c } else { commands = c }
        let session = id
        c.stateUpdateHandler = { [weak self,weak c] state in
            MainActor.assumeIsolated {
            guard let self, self.id == session, let c else { return }
            switch state {
            case .ready:
                guard case let .hostPort(remote, _)? = c.currentPath?.remoteEndpoint,
                      StreamWire.allows(remote,loopbackOnly:false) else {
                    self.fail("Choose a private LAN or Tailscale address.")
                    return
                }
                c.send(content:frame(Msg.auth,self.key),completion:.idempotent)
                self.receive(c, session:session, parser:FrameParser(maximumPayload:isVideo ? 16*1024*1024 : 4096))
            case .failed(let e): self.fail(e.localizedDescription)
            default: break
            }
            }
        }
        c.start(queue:.main)
    }
    private func receive(_ c:NWConnection,session:UUID,parser:FrameParser) {
        c.receive(minimumIncompleteLength:1,maximumLength:512*1024) { [weak self] data,_,done,err in
            MainActor.assumeIsolated {
            guard let self, self.id == session else { return }
            guard let data, let frames = try? parser.feed(data) else { self.fail("The host closed the connection."); return }
            for (type, payload) in frames {
                if type == Msg.authFail { self.fail("Token rejected or host busy."); return }
                if type == Msg.authOK {
                    if c === self.commands, self.video == nil { self.open(video:true) }
                    if c === self.video { self.authenticated = true }
                } else if c === self.video, self.authenticated, payload.count > 8,
                          type == Msg.frameKey || type == Msg.frameDelta {
                    var r = Reader(payload)
                    let time = r.i64()
                    self.decoder?.submit(r.bytes(r.remaining),isKey:type == Msg.frameKey,ptsUs:time)
                }
            }
            if done || err != nil { self.fail("Host disconnected.") }
            else { self.receive(c,session:session,parser:parser) }
            }
        }
    }
    private func sendControl(_ type:UInt8,_ payload:Data) {
        guard connected && control || type == Msg.keyframeReq else { return }
        commands?.send(content:frame(type,payload),completion:.idempotent)
    }
    private func move(_ x: Float, _ y: Float) {
        guard control else { return }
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
        guard control else { return }
        var p = Data()
        p.append(button)
        p.appendBE(x)
        p.appendBE(y)
        p.append(clicks)
        sendControl(down ? Msg.mouseDown : Msg.mouseUp, p)
    }

    private func scroll(_ dx: Float, _ dy: Float) {
        guard control else { return }
        var p = Data()
        p.appendBE(dx)
        p.appendBE(dy)
        sendControl(Msg.scroll, p)
    }

    private func key(down: Bool, code: UInt16, flags: UInt32, text: String) {
        guard control else { return }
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
