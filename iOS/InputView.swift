import AVFoundation
import UIKit

/// Shows the remote screen and turns touches into MiniCast input.
///   one finger      moves the pointer
///   tap             click (two quick taps = double click)
///   press and hold  press, then drag, then release
///   two-finger tap  right click
///   two-finger drag scroll
/// The keyboard types into the Mac.
final class InputView: UIView, UIKeyInput {
    var onMove: ((Float, Float) -> Void)?
    var onButton: ((Bool, UInt8, Float, Float, UInt8) -> Void)?
    var onScroll: ((Float, Float) -> Void)?
    var onKey: ((Bool, UInt16, UInt32, String) -> Void)?

    private var streamSize = CGSize(width: 16, height: 9)
    private var lastTapTime = Date.distantPast
    private var lastTapPoint = CGPoint.zero

    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        isMultipleTouchEnabled = true

        let tap = UITapGestureRecognizer(target: self, action: #selector(oneFingerTap(_:)))
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressAndDrag(_:)))
        press.minimumPressDuration = 0.3
        let pointer = UIPanGestureRecognizer(target: self, action: #selector(oneFingerPan(_:)))
        pointer.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(twoFingerPan(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2

        // A quick tap must not wait on a press; a press that ends early turns into a tap.
        tap.require(toFail: press)
        for g in [tap, twoFingerTap, press, pointer, scroll] {
            g.delegate = self
            addGestureRecognizer(g)
        }
    }

    // MARK: Geometry

    /// Where the picture sits inside the view (aspect fit, like the display layer).
    func videoRect() -> CGRect {
        let b = bounds
        guard streamSize.width > 0, streamSize.height > 0, b.width > 0, b.height > 0 else { return b }
        let s = min(b.width / streamSize.width, b.height / streamSize.height)
        let w = streamSize.width * s
        let h = streamSize.height * s
        return CGRect(x: b.midX - w / 2, y: b.midY - h / 2, width: w, height: h)
    }

    func setStreamSize(_ size: CGSize) {
        streamSize = size
    }

    private func normalized(_ p: CGPoint) -> (x: Float, y: Float) {
        let r = videoRect()
        guard r.width > 0, r.height > 0 else { return (0.5, 0.5) }
        let x = min(max((p.x - r.minX) / r.width, 0), 1)
        let y = min(max((p.y - r.minY) / r.height, 0), 1)
        return (Float(x), Float(y))
    }

    // MARK: Frames

    func show(_ sample: CMSampleBuffer) {
        let layer = displayLayer
        if layer.status == .failed { layer.flush() }
        if layer.isReadyForMoreMediaData { layer.enqueue(sample) }
    }

    func flush() {
        displayLayer.flush()
    }

    // MARK: Gestures

    @objc private func oneFingerTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        let now = Date()
        let isDouble = now.timeIntervalSince(lastTapTime) < 0.35
            && hypot(p.x - lastTapPoint.x, p.y - lastTapPoint.y) < 30
        // A third quick tap starts a new click instead of a triple click.
        lastTapTime = isDouble ? .distantPast : now
        lastTapPoint = p
        let n = normalized(p)
        onMove?(n.x, n.y)
        let clicks: UInt8 = isDouble ? 2 : 1
        onButton?(true, 0, n.x, n.y, clicks)
        onButton?(false, 0, n.x, n.y, clicks)
    }

    @objc private func twoFingerTap(_ g: UITapGestureRecognizer) {
        let n = normalized(g.location(in: self))
        onMove?(n.x, n.y)
        onButton?(true, 1, n.x, n.y, 1)
        onButton?(false, 1, n.x, n.y, 1)
    }

    @objc private func pressAndDrag(_ g: UILongPressGestureRecognizer) {
        let n = normalized(g.location(in: self))
        switch g.state {
        case .began:
            onMove?(n.x, n.y)
            onButton?(true, 0, n.x, n.y, 1)
        case .changed:
            onMove?(n.x, n.y)
        case .ended, .cancelled, .failed:
            onButton?(false, 0, n.x, n.y, 1)
        default:
            break
        }
    }

    @objc private func oneFingerPan(_ g: UIPanGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        let n = normalized(g.location(in: self))
        onMove?(n.x, n.y)
    }

    @objc private func twoFingerPan(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        // Content follows the fingers.
        onScroll?(Float(t.x), Float(t.y))
    }

    // MARK: Keyboard (UIKeyInput)

    override var canBecomeFirstResponder: Bool { true }

    func toggleKeyboard() {
        if isFirstResponder { resignFirstResponder() } else { becomeFirstResponder() }
    }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        for ch in text {
            if ch == "\n" {
                onKey?(true, 36, 0, "")   // Return
                onKey?(false, 36, 0, "")
            } else {
                onKey?(true, 0, 0, String(ch))
                onKey?(false, 0, 0, "")
            }
        }
    }

    func deleteBackward() {
        onKey?(true, 51, 0, "")           // Delete
        onKey?(false, 51, 0, "")
    }
}

extension InputView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}
