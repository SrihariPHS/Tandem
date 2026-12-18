import Cocoa
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import Network

// Listener, encoder state and capture callbacks are serialized on the main queue.
// VideoToolbox does the actual encoding on its own threads.
public final class MacHost: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    @Published public private(set) var running = false
    @Published public private(set) var starting = false
    @Published public private(set) var status = "Sharing is off"
    private var listeners = [NWListener]()
    private var ready = 0
    private var token = Data()
    private var trusted: [String:Data]?
    private var activeAddress: String?
    public var onViewer: ((String, Bool) -> Void)?
    private func address(_ c: NWConnection) -> String? {
        guard case .hostPort(let host, _) = c.endpoint else { return nil }
        switch host {
        case .ipv4(let ip): return ip.debugDescription
        case .ipv6(let ip):
            let b = ip.rawValue
            if b.prefix(12) == Data(repeating:0,count:10) + Data([255,255]) {
                return IPv4Address(Data(b.suffix(4)))?.debugDescription
            }
            return ip.debugDescription
        default: return nil
        }
    }
    static func accepts(_ payload: Data, from ip: String, trusted: [String:Data]?, session: Data) -> Bool {
        if let trusted {
            guard let expected = trusted[ip] else { return false }
            return StreamWire.tokenMatches(payload, token:expected)
        }
        return StreamWire.tokenMatches(payload, token:session)
    }
    private func viewerLeft() {
        if let activeAddress, trusted != nil { onViewer?(activeAddress,false) }
        activeAddress = nil
    }
    private var loopback = true
    private var allowInput = false
    private var controlConn: NWConnection?
    private var videoConn: NWConnection?
    private var peers: [ObjectIdentifier: NWConnection] = [:]
    private var videoSendBusy = false
    private var heldButton: UInt8?
    private var lastPointNX: Float = 0.5, lastPointNY: Float = 0.5
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var captureW = 0, captureH = 0
    private var lastEncodedBuffer: CVPixelBuffer?
    private var lastSentFrameAt: CFAbsoluteTime = 0
    private var pendingForcedKeyFrame = false
    private var generation = UUID()

    static func listener(port: UInt16, usbOnly: Bool) throws -> NWListener {
        let params = minicastTCP()
        let number = NWEndpoint.Port(rawValue:port)!
        if usbOnly {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: number)
            return try NWListener(using:params)
        }
        return try NWListener(using:params, on:number)
    }

    public func start(token: String, usbOnly: Bool, allowInput: Bool, basePort: UInt16 = 48474, trusted: [String:Data]? = nil) {
        stop()
        let key = StreamWire.tokenData(token) ?? Data()
        guard trusted.map({ !$0.isEmpty && $0.values.allSatisfy { $0.count >= 12 } }) ?? (key.count >= 12) else {
            status = "Use a token of at least 12 characters."
            return
        }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            status = "Allow screen recording in System Settings, then reopen Tandem."
            return
        }
        guard !allowInput || AXIsProcessTrusted() else {
            status = "Allow Accessibility in System Settings to enable control."
            return
        }
        guard basePort > 0, basePort < .max else { status = "Invalid port"; return }
        self.trusted = trusted
        self.token = key
        self.loopback = usbOnly
        self.allowInput = allowInput
        starting = true
        status = "Starting screen sharing…"
        let id = generation
        let bounds = CGDisplayBounds(CGMainDisplayID())
        captureW = Int(bounds.width)
        captureH = Int(bounds.height)
        do {
            for port in [basePort,basePort+1] {
                let listener = try Self.listener(port: port, usbOnly: usbOnly)
                listeners.append(listener)
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self, id == self.generation else { return }
                    switch state {
                    case .ready:
                        self.ready += 1
                        if self.ready == 2 {
                            self.running = true
                            self.starting = false
                            self.status = "Waiting for a viewer"
                        }
                    case .failed(let error):
                        self.stop()
                        self.status = "Port \(port) unavailable. \(error.localizedDescription)"
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] c in
                    guard let self, id == self.generation else { c.cancel(); return }
                    self.accept(c, video: port != basePort)
                }
                listener.start(queue: .main)
            }
        } catch { stop(); status = error.localizedDescription }
    }

    public func stop() {
        viewerLeft()
        trusted = nil
        generation = UUID()
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        ready = 0
        peers.values.forEach { $0.cancel() }
        peers.removeAll()
        releasePointer()
        controlConn = nil
        videoConn = nil
        stopCapture()
        token = Data()
        running = false
        starting = false
        status = "Sharing is off"
    }

    private func accept(_ c: NWConnection, video: Bool) {
        guard peers.count < 8, case .hostPort(let host, _) = c.endpoint,
              StreamWire.allows(host, loopbackOnly: loopback) else { c.cancel(); return }
        peers[ObjectIdentifier(c)] = c
        c.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now()+6) { [weak self, weak c] in
            guard let self, let c, c !== self.controlConn, c !== self.videoConn else { return }
            self.close(c)
        }
        read(c, video: video, parser: FrameParser(maximumPayload: 2048))
    }

    private func close(_ c: NWConnection) {
        peers.removeValue(forKey: ObjectIdentifier(c))
        c.cancel()
        if c === controlConn {
            viewerLeft()
            releasePointer()
            controlConn = nil
            if let videoConn { close(videoConn) }
        }
        if c === videoConn {
            videoConn = nil
            stopCapture()
            status = "Waiting for a viewer"
        }
    }

    private func read(_ c: NWConnection, video: Bool, parser: FrameParser) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data,_,done,error in
            guard let self, self.peers[ObjectIdentifier(c)] != nil else { return }
            guard let data, let messages = try? parser.feed(data) else { self.close(c); return }
            for (type, payload) in messages {
                if c !== self.controlConn && c !== self.videoConn {
                    guard let ip = self.address(c), type == Msg.auth,
                          Self.accepts(payload, from:ip, trusted:self.trusted, session:self.token),
                          !video || self.activeAddress == ip,
                          video ? self.videoConn == nil && self.controlConn != nil : self.controlConn == nil else {
                        c.send(content: frame(Msg.authFail, Data()), completion: .contentProcessed { _ in self.close(c) })
                        return
                    }
                    var reply = Data()
                    if video { self.videoConn = c }
                    else {
                        self.controlConn = c
                        self.activeAddress = ip
                        if self.trusted != nil { self.onViewer?(ip,true) }
                        reply.appendBE(UInt16(clamping: self.captureW))
                        reply.appendBE(UInt16(clamping: self.captureH))
                        reply.append(30)
                    }
                    c.send(content: frame(Msg.authOK, reply), completion: .idempotent)
                    if video { self.startCapture(c) }
                } else if !video {
                    if type == Msg.keyframeReq { self.pendingForcedKeyFrame = true }
                    else if self.allowInput, let event = RemoteInput(type: type, payload: payload) { self.post(event) }
                }
            }
            if done || error != nil { self.close(c) }
            else { self.read(c, video: video, parser: parser) }
        }
    }

    private func post(_ event: RemoteInput) {
        switch event {
        case let .button(d,b,x,y,n): postMouseButton(down:d,button:b,nx:x,ny:y,clicks:n)
        case let .move(x,y): postMouseMove(nx:x,ny:y)
        case let .key(d,c,f,t): postKey(code:c,flags:f,down:d,text:t)
        case let .scroll(x,y): postScroll(dx:x,dy:y)
        }
    }
    private func releasePointer() {
        if let b = heldButton { postMouseButton(down:false,button:b,nx:lastPointNX,ny:lastPointNY,clicks:1) }
    }

    private func startCapture(_ client: NWConnection) {
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.current
                guard client === videoConn else { return }
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
                    throw CocoaError(.fileReadUnknown)
                }
                captureW = display.width
                captureH = display.height
                let filter = SCContentFilter(display: display, excludingApplications: content.applications.filter {
                    $0.processID == ProcessInfo.processInfo.processIdentifier
                }, exceptingWindows: [])
                let config = SCStreamConfiguration()
                config.width = captureW
                config.height = captureH
                config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                config.queueDepth = 3
                config.showsCursor = true
                config.pixelFormat = kCVPixelFormatType_32BGRA
                let s = SCStream(filter: filter, configuration: config, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
                stream = s
                makeEncoder()
                guard encoder != nil else { throw CocoaError(.featureUnsupported) }
                try await s.startCapture()
                guard client === videoConn else { try? await s.stopCapture(); return }
                status = "Sharing \(captureW) × \(captureH)"
            } catch {
                guard client === videoConn else { return }
                close(client)
                status = "Capture failed. \(error.localizedDescription)"
            }
        }
    }
    private func stopCapture() {
        if let s = stream { Task { try? await s.stopCapture() } }
        stream = nil
        lastEncodedBuffer = nil
        lastSentFrameAt = 0
        pendingForcedKeyFrame = false
        videoSendBusy = false
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
    }
    private func makeEncoder() {
        guard captureW > 0, captureH > 0 else { return }
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(captureW), height: Int32(captureH),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: { refcon, sourceRefcon, status, flags, sampleBuffer in
                guard let refcon, let sampleBuffer else { return }
                let host = Unmanaged<MacHost>.fromOpaque(refcon).takeUnretainedValue()
                DispatchQueue.main.async { host.encoderOutput(status: status, flags: flags, sample: sampleBuffer) }
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            return
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 60 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: 8_000_000 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // No frame delay: each frame leaves as soon as it is encoded.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 30 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        encoder = session
    }

    private func encoderOutput(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer) {
        guard status == noErr, CMSampleBufferDataIsReady(sample) else { return }
        guard let conn = videoConn else { return }
        // Flow control happens at capture (frames dropped while a send is in flight).
        // Keyframe detection is done from the AVCC NAL types inside annexBData
        // (type-5 IDR); the old NotSyncSample attachment lookup always missed
        // here, labelling every frame a keyframe.
        guard let encoded = annexBData(from: sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let ptsUs = captureWallMicros(pts)
        var payload = Data()
        payload.appendBE(ptsUs)
        payload.append(encoded.data)
        let msgType: UInt8 = encoded.isIDR ? Msg.frameKey : Msg.frameDelta
        let data = frame(msgType, payload)
        videoSendBusy = true
        conn.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.videoSendBusy = false
        })
    }

    /// Convert AVCC sample (length-prefixed NALs) to Annex-B.
    /// `isIDR` is true iff the sample contains a type-5 (IDR) NAL unit;
    /// SPS/PPS are prepended only for IDR frames.
    private func annexBData(from sample: CMSampleBuffer) -> (data: Data, isIDR: Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var lengthTotal = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let st = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &lengthTotal, dataPointerOut: &dataPointer)
        guard st == noErr, let ptr = dataPointer else { return nil }
        let raw = UnsafeRawBufferPointer(start: ptr, count: lengthTotal)
        var nalRanges: [(offset: Int, length: Int)] = []
        var isIDR = false
        var parseOffset = 0
        while parseOffset + 4 <= lengthTotal {
            var naluLen: UInt32 = 0
            memcpy(&naluLen, raw.baseAddress!.advanced(by: parseOffset), 4)
            naluLen = UInt32(bigEndian: naluLen)
            parseOffset += 4
            guard naluLen > 0, parseOffset + Int(naluLen) <= lengthTotal else { break }
            var nalHeader: UInt8 = 0
            memcpy(&nalHeader, raw.baseAddress!.advanced(by: parseOffset), 1)
            if nalHeader & 0x1F == 5 { isIDR = true }
            nalRanges.append((offset: parseOffset, length: Int(naluLen)))
            parseOffset += Int(naluLen)
        }
        guard !nalRanges.isEmpty else { return nil }
        var out = Data()
        if isIDR {
            if let fmt = CMSampleBufferGetFormatDescription(sample) {
                var spsLen = 0, ppsLen = 0
                var psCount = 0
                var hdrLen: Int32 = 0
                var spsPtr: UnsafePointer<UInt8>?
                var ppsPtr: UnsafePointer<UInt8>?
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsLen, parameterSetCountOut: &psCount, nalUnitHeaderLengthOut: &hdrLen) == noErr, let spsPtr {
                    out.append(contentsOf: [0, 0, 0, 1])
                    out.append(Data(bytes: spsPtr, count: spsLen))
                }
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsLen, parameterSetCountOut: &psCount, nalUnitHeaderLengthOut: &hdrLen) == noErr, let ppsPtr {
                    out.append(contentsOf: [0, 0, 0, 1])
                    out.append(Data(bytes: ppsPtr, count: ppsLen))
                }
            }
        }
        for nal in nalRanges {
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(Data(bytes: raw.baseAddress!.advanced(by: nal.offset), count: nal.length))
        }
        return out.isEmpty ? nil : (data: out, isIDR: isIDR)
    }

    // SCStreamOutput
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferDataIsReady(sampleBuffer), stream === self.stream, let enc = encoder else { return }
        // Flow control at capture: skip while the previous send is still in flight.
        if videoSendBusy { return }
        let now = CFAbsoluteTimeGetCurrent()
        // ScreenCaptureKit marks a frame .idle when nothing on screen changed. Idle frames cost
        // no encode. A forced keyframe or the 2 s heartbeat re-encodes the last frame instead.
        let changed = frameStatus(sampleBuffer).map { $0 == .complete } ?? true
        let imageBuffer: CVPixelBuffer
        if changed {
            guard let fresh = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            imageBuffer = fresh
        } else {
            guard pendingForcedKeyFrame || now - lastSentFrameAt >= 2.0,
                  let last = lastEncodedBuffer else { return }
            imageBuffer = last
        }

        var frameProperties: CFDictionary?
        if pendingForcedKeyFrame {
            let props = NSMutableDictionary()
            props.setObject(NSNumber(value: true), forKey: kVTEncodeFrameOptionKey_ForceKeyFrame as NSString)
            frameProperties = props as CFDictionary
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let status = VTCompressionSessionEncodeFrame(enc, imageBuffer: imageBuffer, presentationTimeStamp: pts, duration: CMTime.invalid, frameProperties: frameProperties, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status == noErr {
            lastEncodedBuffer = imageBuffer
            lastSentFrameAt = now
            pendingForcedKeyFrame = false
        }
    }

    /// ScreenCaptureKit's per-frame status (.complete = content changed); nil when absent.
    private func frameStatus(_ sample: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[SCStreamFrameInfo.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: raw)
    }


    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            guard stream === self.stream, let client = self.videoConn else { return }
            self.close(client)
            self.status = error.localizedDescription
        }
    }
    private func point(nx: Float, ny: Float) -> CGPoint {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let cx = min(max(CGFloat(nx), 0), 1)
        let cy = min(max(CGFloat(ny), 0), 1)
        let x = bounds.origin.x + cx * bounds.width
        let y = bounds.origin.y + cy * bounds.height
        return CGPoint(x: x, y: y)
    }

    /// Protocol button index (0 left, 1 right, 2 middle/other) -> the matching
    /// CGEvent types. Using leftMouseDown for a right click is what made the
    /// old right-click a no-op: macOS keys menus off the event type, not the
    /// button field alone.
    private func mouseTypes(_ b: UInt8) -> (button: CGMouseButton, down: CGEventType, up: CGEventType, drag: CGEventType) {
        switch b {
        case 1: return (.right, .rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case 2: return (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged)
        default: return (.left, .leftMouseDown, .leftMouseUp, .leftMouseDragged)
        }
    }

    /// Pointer move. While a button is held this must be a *dragged* event,
    /// otherwise drag-select, window drags and drag-and-drop never happen.
    private func postMouseMove(nx: Float, ny: Float) {
        lastPointNX = nx; lastPointNY = ny
        let p = point(nx: nx, ny: ny)
        let type: CGEventType
        let button: CGMouseButton
        if let held = heldButton {
            let m = mouseTypes(held)
            type = m.drag; button = m.button
        } else {
            type = .mouseMoved; button = .left
        }
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) {
            ev.post(tap: .cghidEventTap)
        }
    }

    /// Button down/up with the click count, so double/triple clicks select words/lines.
    private func postMouseButton(down: Bool, button: UInt8, nx: Float, ny: Float, clicks: UInt8) {
        lastPointNX = nx; lastPointNY = ny
        let m = mouseTypes(button)
        heldButton = down ? button : nil
        let p = point(nx: nx, ny: ny)
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: down ? m.down : m.up, mouseCursorPosition: p, mouseButton: m.button) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, Int(clicks))))
        ev.post(tap: .cghidEventTap)
    }

    private func postScroll(dx: Float, dy: Float) {
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postKey(code: UInt16, flags rawFlags: UInt32, down: Bool, text: String) {
        // Client sends NSEvent.ModifierFlags raw; map the common bits to CGEventFlags.
        var f = CGEventFlags([])
        if rawFlags & (1 << 17) != 0 { f.insert(.maskShift) }
        if rawFlags & (1 << 18) != 0 { f.insert(.maskControl) }
        if rawFlags & (1 << 19) != 0 { f.insert(.maskAlternate) }
        if rawFlags & (1 << 20) != 0 { f.insert(.maskCommand) }
        if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) {
            ev.flags = f
            if down && !text.isEmpty {
                var uni = Array(text.utf16)
                ev.keyboardSetUnicodeString(stringLength: uni.count, unicodeString: &uni)
            }
            ev.post(tap: .cghidEventTap)
        }
    }

}
