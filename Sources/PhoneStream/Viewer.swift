import AppKit
import Network
import AVFoundation
import MacStream
import MotoMirrorCore

private final class PhoneSurface: NSView {
    let display = AVSampleBufferDisplayLayer()
    var video = CGSize.zero
    var send: ((Data)->Void)?
    override init(frame: NSRect) {
        super.init(frame:frame)
        wantsLayer = true
        display.videoGravity = .resizeAspect
        layer?.addSublayer(display)
        setAccessibilityLabel("Android screen")
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.frame = bounds
        CATransaction.commit()
    }
    override var acceptsFirstResponder:Bool { true }
    private func position(_ event:NSEvent) -> ScrcpyPosition? {
        guard video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let rect = AVMakeRect(aspectRatio:video, insideRect:bounds)
        let pt = convert(event.locationInWindow,from:nil)
        let x = (pt.x-rect.minX)/rect.width*video.width
        let y = (rect.maxY-pt.y)/rect.height*video.height
        return .init(x:UInt32(max(0,min(x,video.width-1))),y:UInt32(max(0,min(y,video.height-1))),
                     width:UInt16(video.width),height:UInt16(video.height))
    }
    private func touch(_ event:NSEvent,_ action:ScrcpyControl.Action) {
        if let p = position(event) { send?(ScrcpyControl.touch(action,position:p)) }
    }
    override func mouseDown(with event:NSEvent) { window?.makeFirstResponder(self); touch(event,.down) }
    override func mouseDragged(with event:NSEvent) { touch(event,.move) }
    override func mouseUp(with event:NSEvent) { touch(event,.up) }
    override func rightMouseDown(with event:NSEvent) { send?(ScrcpyControl.key(4)) }
    override func scrollWheel(with event:NSEvent) {
        let scale:CGFloat = event.hasPreciseScrollingDeltas ? 0.05 : 1
        if let p = position(event) {
            send?(ScrcpyControl.scroll(p,horizontal:event.scrollingDeltaX*scale,vertical:event.scrollingDeltaY*scale))
        }
    }
    override func keyDown(with event:NSEvent) {
        guard event.modifierFlags.intersection([.command,.control]).isEmpty else { super.keyDown(with:event); return }
        let keys:[UInt16:UInt32] = [36:66,51:67,53:4,48:61,123:21,124:22,125:20,126:19,117:112]
        if let code = keys[event.keyCode] { send?(ScrcpyControl.key(code)) }
        else if let value = event.characters, !value.isEmpty, value.utf8.count <= 300 { send?(ScrcpyControl.text(value)) }
    }
}

@MainActor public final class PhoneViewer: ObservableObject {
    @Published public private(set) var status = "Ready to mirror"
    @Published public private(set) var connected = false
    @Published public private(set) var connecting = false
    @Published public private(set) var size = CGSize.zero
    @Published public var control = true
    @Published public private(set) var recording = false
    @Published public private(set) var saving = false
    @Published public private(set) var movieStatus = ""
    private var recorder: Recording?
    private var lastFrame: CVPixelBuffer?
    private var saveTask: Task<Void,Never>?
    private var cleanupTask: Task<Void,Never>?
    public func record(to url: URL) {
        guard connected, !saving, !recording, let lastFrame else { return }
        do {
            recorder = try Recording(size: size, destination: url)
            recorder?.append(lastFrame)
            recording = true
            movieStatus = ""
        } catch { movieStatus = error.localizedDescription }
    }
    public func stopRecording() {
        guard let recorder else { return }
        self.recorder = nil
        recording = false
        saving = true
        saveTask = Task {
            defer { saving = false }
            do {
                try await recorder.finish()
                movieStatus = "Saved \(recorder.destination.lastPathComponent)"
            } catch { movieStatus = "Recording failed. \(error.localizedDescription)" }
        }
    }
    public func finishPendingWork() async {
        await cleanupTask?.value
        await saveTask?.value
    }
    private let surface = PhoneSurface(frame:.zero)
    public var view:NSView { surface }
    private var session:PhoneSession?
    private var worker:Task<Void,Never>?
    public init() {
        surface.send = { [weak self] in self?.send($0) }
    }
    public func connect(serial:String, adb:URL, scrcpy:URL, maxSize:Int) {
        disconnect()
        let stream = PhoneSession(serial:serial,adb:adb,scrcpy:scrcpy)
        session = stream
        connecting = true
        status = "Starting mirror…"
        stream.decoder.onFrame = { [weak self, weak stream] sample in
            DispatchQueue.main.async {
                guard let self, let stream, self.session === stream else { return }
                if !self.connected {
                    self.connected = true
                    self.connecting = false
                    self.status = "Live"
                }
                if let d = sample.formatDescription?.dimensions {
                    let value = CGSize(width:Int(d.width),height:Int(d.height))
                    if self.size != value { self.size = value; self.surface.video = value }
                }
                if let recorder = self.recorder, recorder.size != self.size { self.stopRecording() }
                self.lastFrame = sample.imageBuffer
                if let frame = self.lastFrame { self.recorder?.append(frame) }
                self.surface.display.sampleBufferRenderer.enqueue(sample)
            }
        }
        stream.decoder.onNeedKeyframe = { [weak stream] in
            DispatchQueue.main.async { stream?.send(Data([17])) }
        }
        worker = Task {
            do { try await stream.run(maxSize:maxSize) }
            catch {
                guard self.session === stream else { return }
                self.disconnect()
                self.status = error.localizedDescription
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+15) { [weak self, weak stream] in
            guard let self, let stream, self.session === stream, self.connecting else { return }
            self.disconnect()
            self.status = "No frames received. Check USB authorisation and try again."
        }
    }
    public func key(_ value:UInt32) { send(ScrcpyControl.key(value)) }
    public func rotate() { send(Data([11])) }
    private func send(_ data:Data) {
        guard connected,control else { return }
        session?.send(data)
    }
    public func disconnect() {
        stopRecording()
        lastFrame = nil
        if let session {
            let old = worker
            old?.cancel()
            session.close()
            let prior = cleanupTask
            cleanupTask = Task {
                await prior?.value
                await old?.value
                await session.cleanup()
            }
        }
        worker = nil
        session = nil
        surface.display.flushAndRemoveImage()
        size = .zero
        connected = false
        connecting = false
        status = "Ready to mirror"
    }
}

@MainActor private final class PhoneSession {
    let decoder = H264Decoder()
    private let serial:String, adb:URL, server:URL, executable:URL
    private let scid = String(format:"%08x",Int.random(in:1...0x7fffffff))
    private let process = Process()
    private var video:NWConnection?, input:NWConnection?
    private var port:UInt16?
    private var closed = false
    private var remote:String { "/data/local/tmp/tandem-\(scid).jar" }
    init(serial:String,adb:URL,scrcpy:URL) {
        self.serial = serial
        self.adb = adb
        executable = scrcpy
        let dir = scrcpy.resolvingSymlinksInPath().deletingLastPathComponent()
        let adjacent = dir.appendingPathComponent("scrcpy-server")
        server = FileManager.default.fileExists(atPath:adjacent.path) ? adjacent :
            dir.deletingLastPathComponent().appendingPathComponent("share/scrcpy/scrcpy-server")
    }
    private func command(_ args:[String]) async throws -> String {
        try await ProcessRunner().run(adb,arguments:["-s",serial]+args,timeout:10)
            .requireSuccess("adb").stdout.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    func run(maxSize:Int) async throws {
        guard FileManager.default.isReadableFile(atPath:server.path) else {
            throw MotoMirrorError.invalidInput("Install scrcpy 5.0.1 with its matching server.")
        }
        let version = try await ProcessRunner().run(executable,arguments:["--version"],timeout:4)
        guard version.stdout.contains("scrcpy 5.0.1 ") else { throw MotoMirrorError.invalidInput("Tandem needs scrcpy 5.0.1.") }
        try Task.checkCancellation()
        _ = try await command(["push",server.path,remote])
        if closed { return }
        let value = try await command(["forward","tcp:0","localabstract:scrcpy_"+scid])
        guard let port = UInt16(value), port > 0 else { throw MotoMirrorError.invalidInput("Unable to reserve a USB connection.") }
        self.port = port
        if closed { return }
        process.executableURL = adb
        process.arguments = ["-s",serial,"shell","CLASSPATH="+remote,"app_process","/","com.genymobile.scrcpy.Server","5.0.1",
                             "scid="+scid,"tunnel_forward=true","audio=false","power_on=false","clipboard_autosync=false",
                             "max_size=\(maxSize)","max_fps=60","send_device_meta=false","video_codec=h264"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<75 {
            try await Task.sleep(nanoseconds:80_000_000)
            let c = socket(port)
            video = c
            if let first = try? await read(c,1), first == Data([0]) { break }
            c.cancel()
            video = nil
            if !process.isRunning { break }
        }
        try Task.checkCancellation()
        guard let video else { throw MotoMirrorError.invalidInput("Android could not start its video stream. Try a smaller size.") }
        input = socket(port)
        guard try await read(video,4) == Data("h264".utf8) else { throw CocoaError(.fileReadCorruptFile) }
        var config = Data()
        while !closed {
            let header = try ScrcpyVideoHeader(await read(video,12))
            switch header {
            case .session: config = Data()
            case let .packet(n,pts,isConfig,key):
                let payload = try await read(video,n)
                if isConfig { config = payload }
                else { decoder.submit(key ? config + payload : payload,isKey:key,ptsUs:pts) }
            }
        }
    }
    private func socket(_ port:UInt16) -> NWConnection {
        let connection = NWConnection(host:.ipv4(.loopback),port:NWEndpoint.Port(rawValue:port)!,using:.tcp)
        connection.start(queue:.main)
        return connection
    }
    private func read(_ c:NWConnection,_ n:Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            c.receive(minimumIncompleteLength:n,maximumLength:n) { data,_,_,_ in
                if let data, data.count == n { continuation.resume(returning:data) }
                else { continuation.resume(throwing:MotoMirrorError.invalidInput("Phone stream ended. Check the connection.")) }
            }
        }
    }
    func send(_ data:Data) { input?.send(content:data,completion:.idempotent) }
    func close() {
        closed = true
        video?.cancel()
        input?.cancel()
        decoder.reset()
        if process.isRunning { process.terminate() }
    }
    func cleanup() async {
        let reserved = port
        port = nil
        if let reserved { _ = try? await command(["forward","--remove","tcp:\(reserved)"]) }
        _ = try? await command(["shell","rm","-f",remote])
    }
}
