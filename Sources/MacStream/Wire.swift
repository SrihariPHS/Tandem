import Foundation
import CoreMedia
import Network

// MiniCast wire protocol. Both connections are TCP to the host (tailnet IP).
// Frame format on each connection: [type: UInt8][length: UInt32 BE][payload]
//
// Control connection (host port 47474):
//   0x10 Auth        C->H  payload = token (utf8)
//   0x11 AuthOK      H->C  payload = width:u16be height:u16be fps:u8
//   0x12 AuthFail    H->C  payload = reason (utf8), host then closes
//   0x20 MouseMove   C->H  payload = nx:f32be ny:f32be   (normalized 0...1)
//   0x21 MouseDown   C->H  payload = button:u8 nx:f32be ny:f32be clicks:u8
//   0x22 MouseUp     C->H  payload = button:u8 nx:f32be ny:f32be clicks:u8
//   0x23 Scroll      C->H  payload = dx:f32be dy:f32be   (points)
//   0x24 KeyDown     C->H  payload = keyCode:u16be flags:u32be unicodeLen:u16be utf8
//   0x25 KeyUp       C->H  payload = keyCode:u16be flags:u32be
//   0x28 KeyframeReq C->H  payload = empty
//
// Video connection (host port 47475):
//   0x10 Auth        C->H  payload = token (utf8)
//   0x11 AuthOK      H->C  payload = empty
//   0x01 Keyframe    H->C  payload = captureUs:i64be annexB (starts with SPS/PPS)
//   0x02 Delta       H->C  payload = captureUs:i64be annexB

enum Msg {
    static let auth: UInt8 = 0x10
    static let authOK: UInt8 = 0x11
    static let authFail: UInt8 = 0x12
    static let frameKey: UInt8 = 0x01
    static let frameDelta: UInt8 = 0x02
    static let mouseMove: UInt8 = 0x20
    static let mouseDown: UInt8 = 0x21
    static let mouseUp: UInt8 = 0x22
    static let scroll: UInt8 = 0x23
    static let keyDown: UInt8 = 0x24
    static let keyUp: UInt8 = 0x25
    static let keyframeReq: UInt8 = 0x28

    static let controlPort = 47474
    static let videoPort = 47475
}

func frame(_ type: UInt8, _ payload: Data) -> Data {
    var d = Data()
    d.append(type)
    var len = UInt32(payload.count).bigEndian
    d.append(Data(bytes: &len, count: 4))
    d.append(payload)
    return d
}

/// Incremental parser for length-prefixed frames on a TCP stream.
final class FrameParser {
    private var buffer = Data()
    let maximumPayload: Int
    init(maximumPayload: Int = 16*1024*1024) { self.maximumPayload = maximumPayload }
    enum ParseError: Error { case oversized }

    func feed(_ data: Data) throws -> [(type: UInt8, payload: Data)] {
        buffer.append(data)
        var out: [(UInt8, Data)] = []
        while buffer.count >= 5 {
            let len = buffer.withUnsafeBytes { raw -> UInt32 in
                var v: UInt32 = 0
                memcpy(&v, raw.baseAddress!.advanced(by: 1), 4)
                return UInt32(bigEndian: v)
            }
            guard len <= maximumPayload else { buffer.removeAll(); throw ParseError.oversized } // corrupt stream guard
            guard buffer.count >= 5 + Int(len) else { break }
            let type = buffer[0]
            let payload = buffer.subdata(in: 5..<(5 + Int(len)))
            buffer.removeSubrange(0..<(5 + Int(len)))
            out.append((type, payload))
        }
        return out
    }

    func reset() { buffer.removeAll() }
}

extension Data {
    mutating func appendBE(_ v: UInt16) { var x = v.bigEndian; append(Data(bytes: &x, count: 2)) }
    mutating func appendBE(_ v: UInt32) { var x = v.bigEndian; append(Data(bytes: &x, count: 4)) }
    mutating func appendBE(_ v: UInt64) { var x = v.bigEndian; append(Data(bytes: &x, count: 8)) }
    mutating func appendBE(_ v: Int64) { var x = v.bigEndian; append(Data(bytes: &x, count: 8)) }
    mutating func appendBE(_ v: Float) { var x = v.bitPattern.bigEndian; append(Data(bytes: &x, count: 4)) }
}

struct Reader {
    let data: Data
    var pos = 0
    init(_ d: Data) { data = d }
    var remaining: Int { data.count - pos }
    mutating func u8() -> UInt8 { defer { pos += 1 }; return data[pos] }
    mutating func u16() -> UInt16 {
        var v: UInt16 = 0
        _ = data.withUnsafeBytes { memcpy(&v, $0.baseAddress!.advanced(by: pos), 2) }
        pos += 2
        return UInt16(bigEndian: v)
    }
    mutating func u32() -> UInt32 {
        var v: UInt32 = 0
        _ = data.withUnsafeBytes { memcpy(&v, $0.baseAddress!.advanced(by: pos), 4) }
        pos += 4
        return UInt32(bigEndian: v)
    }
    mutating func i64() -> Int64 {
        var v: UInt64 = 0
        _ = data.withUnsafeBytes { memcpy(&v, $0.baseAddress!.advanced(by: pos), 8) }
        pos += 8
        return Int64(bitPattern: UInt64(bigEndian: v))
    }
    mutating func f32() -> Float {
        let bits = u32()
        return Float(bitPattern: bits)
    }
    mutating func bytes(_ n: Int) -> Data {
        defer { pos += n }
        return data.subdata(in: pos..<(pos + n))
    }
    mutating func utf8(_ n: Int) -> String { String(data: bytes(n), encoding: .utf8) ?? "" }
}

// MARK: - Sockets

/// TCP parameters for every MiniCast socket. Nagle is off: small input messages and
/// the last segment of each frame go out at once, not after an ACK (Nagle plus
/// delayed ACK adds up to ~40 ms per stall).
func minicastTCP() -> NWParameters {
    let params = NWParameters.tcp
    (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
    return params
}

// MARK: - Timing and latency

/// Unix time in microseconds. Both Macs use NTP, so differences between them
/// are good to ~10 ms, which is enough to compare builds.
func wallMicros() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000_000) }

/// Unix microseconds at which a frame with this host-clock presentation
/// timestamp was captured (ScreenCaptureKit stamps frames on the host clock).
func captureWallMicros(_ pts: CMTime) -> Int64 {
    let age = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) - CMTimeGetSeconds(pts)
    return wallMicros() - Int64(age * 1_000_000)
}

enum StreamWire {
    static func allows(_ host: NWEndpoint.Host, loopbackOnly: Bool) -> Bool {
        switch host {
        case .ipv4(let address):
            let b = address.rawValue
            return b[0] == 127 || (!loopbackOnly && (b[0] == 10 ||
                (b[0] == 172 && (16...31).contains(b[1])) ||
                (b[0] == 192 && b[1] == 168) ||
                (b[0] == 100 && (64...127).contains(b[1]))))
        case .ipv6(let address):
            let b = address.rawValue
            if b.prefix(12) == Data(repeating: 0, count: 10) + Data([255,255]),
               let v4 = IPv4Address(Data(b.suffix(4))) {
                return allows(.ipv4(v4), loopbackOnly: loopbackOnly)
            }
            return address == .loopback || (!loopbackOnly && b[0] & 0xfe == 0xfc)
        default: return false
        }
    }
    static func tokenData(_ raw: String) -> Data? {
        let bytes = Data(raw.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        return (1...1024).contains(bytes.count) ? bytes : nil
    }
    static func tokenMatches(_ bytes: Data, token: Data) -> Bool {
        guard !token.isEmpty, bytes.count == token.count else { return false }
        return zip(bytes, token).reduce(UInt8.zero) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

enum RemoteInput {
    case move(Float,Float), button(Bool, UInt8, Float, Float, UInt8), scroll(Float, Float)
    case key(Bool, UInt16, UInt32, String)
    init?(type: UInt8, payload: Data) {
        var r = Reader(payload)
        switch type {
        case Msg.mouseMove, Msg.mouseUp, Msg.mouseDown:
            let move = type == Msg.mouseMove
            guard payload.count == (move ? 8 : 10) else { return nil }
            let b: UInt8 = move ? 0 : r.u8()
            let x = r.f32(), y = r.f32()
            guard b <= 2, (0...1).contains(x), (0...1).contains(y) else { return nil }
            self = move ? .move(x,y) : .button(type == Msg.mouseDown,b,x,y,min(3,r.u8()))
        case Msg.scroll:
            guard payload.count == 8 else { return nil }
            let x = r.f32(), y = r.f32()
            guard abs(x) <= 10000, abs(y) <= 10000 else { return nil }
            self = .scroll(x,y)
        case Msg.keyDown, Msg.keyUp:
            let down = type == Msg.keyDown
            guard down ? payload.count >= 8 : payload.count == 6 else { return nil }
            let code = r.u16(), flags = r.u32(), n = down ? Int(r.u16()) : 0
            guard code < 256, n == r.remaining, n <= 1024 else { return nil }
            self = .key(down,code,flags,r.utf8(n))
        default: return nil
        }
    }
}
