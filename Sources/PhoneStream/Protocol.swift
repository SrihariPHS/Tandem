import Foundation

enum ScrcpyVideoHeader: Equatable {
    case session(width:Int,height:Int)
    case packet(length:Int,pts:Int64,config:Bool,keyframe:Bool)

    init(_ data:Data) throws {
        guard data.count == 12 else { throw CocoaError(.fileReadCorruptFile) }
        let bits = data.prefix(8).reduce(UInt64.zero) { $0 << 8 | UInt64($1) }
        let tail = data.suffix(4).reduce(0) { $0 << 8 | Int($1) }
        if bits >> 63 == 1 {
            let w = Int(bits & 0xffffffff)
            guard (1...8192).contains(w), (1...8192).contains(tail) else { throw CocoaError(.fileReadCorruptFile) }
            self = .session(width:w,height:tail)
        } else {
            guard (1...16*1024*1024).contains(tail) else { throw CocoaError(.fileReadCorruptFile) }
            self = .packet(length:tail,pts:Int64(bits & ((1<<61)-1)),config:bits & (1<<62) != 0,keyframe:bits & (1<<61) != 0)
        }
    }
}

extension FixedWidthInteger {
    var bytes: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
}

struct ScrcpyPosition {
    let x,y: UInt32
    let width,height: UInt16
    var bytes:Data { x.bytes + y.bytes + width.bytes + height.bytes }
}

enum ScrcpyControl {
    enum Action: UInt8 { case down, up, move }
    static func touch(_ action:Action, position:ScrcpyPosition) -> Data {
        var d = Data([2,action.rawValue])
        d += Int64(-2).bytes
        d += position.bytes
        d += (action == .up ? UInt16.zero : UInt16.max).bytes
        d += UInt64.zero.bytes
        return d
    }
    static func scroll(_ position:ScrcpyPosition,horizontal:CGFloat,vertical:CGFloat) -> Data {
        func delta(_ value:CGFloat) -> Data { Int16(clamping:Int(min(16,max(-16,value))*2048)).bytes }
        return Data([3]) + position.bytes + delta(horizontal) + delta(vertical) + UInt32.zero.bytes
    }
    static func key(_ code:UInt32) -> Data {
        let body = code.bytes + UInt64.zero.bytes
        return Data([0,0]) + body + Data([0,1]) + body
    }
    static func text(_ string:String) -> Data {
        let text = Data(string.utf8)
        return Data([1]) + UInt32(text.count).bytes + text
    }
}
