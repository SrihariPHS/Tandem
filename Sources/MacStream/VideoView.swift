import Cocoa
import AVFoundation
import VideoToolbox
import CoreMedia
import Network

// MiniCast client — window app for the Air.
// Connects to the MiniCast Host on the Mac mini (tailnet), hardware-decodes
// its H.264 stream (VideoToolbox -> AVSampleBufferDisplayLayer), and sends
// mouse/keyboard input back over a separate control connection.

final class VideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    var streamW = 0
    var streamH = 0
    var onMouseMove: ((Float, Float) -> Void)?
    var onMouseButton: ((Bool, UInt8, Float, Float, UInt8) -> Void)? // down, button, nx, ny, clicks
    var onScroll: ((Float, Float) -> Void)?
    var onKey: ((Bool, UInt16, UInt32, String) -> Void)?
    override init(frame frameRect: NSRect) { super.init(frame: frameRect) }
    required init?(coder: NSCoder) { super.init(coder: coder) }

    override func awakeFromNib() { super.awakeFromNib(); commonInit() }

    func setup() { commonInit() }

    private func commonInit() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.frame = bounds
        layer?.addSublayer(displayLayer)
        let tracking = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(tracking)
    }

    override func layout() {
        super.layout()
        displayLayer.frame = bounds
    }

    override var acceptsFirstResponder: Bool { true }

    /// Rect (in view coords, AppKit y-up) actually occupied by the video after aspect fit.
    func videoRect() -> NSRect {
        guard streamW > 0, streamH > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let viewAspect = bounds.width / bounds.height
        let videoAspect = CGFloat(streamW) / CGFloat(streamH)
        if videoAspect > viewAspect {
            let h = bounds.width / videoAspect
            return NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
        } else {
            let w = bounds.height * videoAspect
            return NSRect(x: (bounds.width - w) / 2, y: 0, width: w, height: bounds.height)
        }
    }

    private func normalized(_ event: NSEvent) -> (Float, Float)? {
        let p = convert(event.locationInWindow, from: nil)
        let r = videoRect()
        guard r.contains(p), r.width > 0, r.height > 0 else { return nil }
        let nx = Float((p.x - r.minX) / r.width)
        let ny = 1 - Float((p.y - r.minY) / r.height) // flip to top-left origin
        return (min(max(nx, 0), 1), min(max(ny, 0), 1))
    }

    override func mouseMoved(with event: NSEvent) {
        if let n = normalized(event) { onMouseMove?(n.0, n.1) }
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let n = normalized(event) { onMouseButton?(true, 0, n.0, n.1, UInt8(clamping: event.clickCount)) }
    }
    override func mouseUp(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let n = normalized(event) { onMouseButton?(false, 0, n.0, n.1, UInt8(clamping: event.clickCount)) }
    }
    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let n = normalized(event) { onMouseButton?(true, 1, n.0, n.1, UInt8(clamping: event.clickCount)) }
    }
    override func rightMouseUp(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let n = normalized(event) { onMouseButton?(false, 1, n.0, n.1, UInt8(clamping: event.clickCount)) }
    }
    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let n = normalized(event) { onMouseButton?(true, 2, n.0, n.1, UInt8(clamping: event.clickCount)) }
    }
    override func otherMouseUp(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let n = normalized(event) { onMouseButton?(false, 2, n.0, n.1, UInt8(clamping: event.clickCount)) }
    }

    override func scrollWheel(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let scale: Float = event.hasPreciseScrollingDeltas ? 1 : 18
        onScroll?(Float(event.scrollingDeltaX) * scale, Float(event.scrollingDeltaY) * scale)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags
        let hasCommandEtc = !mods.intersection([.command, .control, .option]).isEmpty
        let text = hasCommandEtc ? "" : (event.characters ?? "")
        onKey?(true, event.keyCode, UInt32(truncatingIfNeeded: mods.rawValue), text)
    }
    override func keyUp(with event: NSEvent) {
        onKey?(false, event.keyCode, UInt32(truncatingIfNeeded: event.modifierFlags.rawValue), "")
    }

}
