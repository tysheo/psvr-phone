// Wire format: hand-written JSON writer for the messages in SPEC.md.
// Plain Swift with no Apple frameworks, so it builds in the self-test too.

public struct JSONOut {
    public var bytes: [UInt8] = []

    public init(capacity: Int = 1400) {
        bytes.reserveCapacity(capacity)
    }

    private static let pow10: [Double] = [1, 10, 100, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9]
    private static let hex: [UInt8] = Array("0123456789abcdef".utf8)

    public mutating func raw(_ s: String) {
        bytes.append(contentsOf: s.utf8)
    }

    public mutating func byte(_ c: UInt8) {
        bytes.append(c)
    }

    public mutating func str(_ s: String) {
        bytes.append(34)
        for c in s.utf8 {
            if c == 34 || c == 92 {
                bytes.append(92)
                bytes.append(c)
            } else if c < 32 {
                raw("\\u00")
                bytes.append(JSONOut.hex[Int(c >> 4)])
                bytes.append(JSONOut.hex[Int(c & 15)])
            } else {
                bytes.append(c)
            }
        }
        bytes.append(34)
    }

    public mutating func int(_ v: Int) {
        if v == 0 {
            bytes.append(48)
            return
        }
        if v < 0 { bytes.append(45) }
        var u = v.magnitude
        let start = bytes.count
        while u > 0 {
            bytes.append(UInt8(48 + u % 10))
            u /= 10
        }
        bytes[start...].reverse()
    }

    /// Fixed-point number with at most `decimals` decimals, trailing zeros trimmed.
    /// Non-finite values are written as 0 so the line always parses.
    public mutating func num(_ v: Double, _ decimals: Int) {
        guard v.isFinite else {
            bytes.append(48)
            return
        }
        let d = max(0, min(9, decimals))
        let scale = JSONOut.pow10[d]
        let scaled = (abs(v) * scale).rounded()
        if scaled >= 9.0e15 {
            raw(String(v))
            return
        }
        let m = UInt64(scaled)
        if m == 0 {
            bytes.append(48)
            return
        }
        if v < 0 { bytes.append(45) }
        let s = UInt64(scale)
        let ip = m / s
        var fp = m % s
        int(Int(ip))
        if d > 0 && fp > 0 {
            var digits = d
            while fp % 10 == 0 {
                fp /= 10
                digits -= 1
            }
            bytes.append(46)
            let start = bytes.count
            var k = 0
            while k < digits {
                bytes.append(UInt8(48 + fp % 10))
                fp /= 10
                k += 1
            }
            bytes[start...].reverse()
        }
    }

    public mutating func key(_ k: String) {
        bytes.append(34)
        bytes.append(contentsOf: k.utf8)
        bytes.append(34)
        bytes.append(58)
    }
}

public struct FrameData {
    public var seq: Int = 0
    public var ts: Double = 0
    public var track: String = "notavail"
    public var why: String? = nil
    public var p: (Double, Double, Double) = (0, 0, 0)
    public var q: (Double, Double, Double, Double) = (0, 0, 0, 1)
    public var K: (Double, Double, Double, Double) = (0, 0, 0, 0)
    public var res: (Int, Int) = (0, 0)
    public var exp: Double? = nil
    public var floor: Double? = nil
    public var world: Int = 1
    public var blobs: [Blob] = []

    public init() {}
}

public enum Wire {
    /// Largest datagram we send (SPEC: under 1200 bytes).
    public static let maxDatagram = 1200

    /// The `f` frame. Blobs are added largest first until the message would
    /// exceed `maxBytes`; the rest are dropped.
    public static func frame(_ f: FrameData, maxBytes: Int = maxDatagram) -> [UInt8] {
        var o = JSONOut()
        o.raw("{\"t\":\"f\",\"seq\":")
        o.int(f.seq)
        o.raw(",\"ts\":")
        o.num(f.ts, 6)
        o.raw(",\"track\":")
        o.str(f.track)
        if let why = f.why {
            o.raw(",\"why\":")
            o.str(why)
        }
        o.raw(",\"p\":[")
        o.num(f.p.0, 5); o.byte(44)
        o.num(f.p.1, 5); o.byte(44)
        o.num(f.p.2, 5)
        o.raw("],\"q\":[")
        o.num(f.q.0, 6); o.byte(44)
        o.num(f.q.1, 6); o.byte(44)
        o.num(f.q.2, 6); o.byte(44)
        o.num(f.q.3, 6)
        o.raw("],\"K\":[")
        o.num(f.K.0, 3); o.byte(44)
        o.num(f.K.1, 3); o.byte(44)
        o.num(f.K.2, 3); o.byte(44)
        o.num(f.K.3, 3)
        o.raw("],\"res\":[")
        o.int(f.res.0); o.byte(44)
        o.int(f.res.1)
        o.byte(93)
        if let e = f.exp {
            o.raw(",\"exp\":")
            o.num(e, 7)
        }
        if let fl = f.floor {
            o.raw(",\"floor\":")
            o.num(fl, 4)
        }
        o.raw(",\"world\":")
        o.int(f.world)
        o.raw(",\"blobs\":[")
        var first = true
        for b in f.blobs {
            let mark = o.bytes.count
            if !first { o.byte(44) }
            o.byte(91)
            o.num(b.u, 2); o.byte(44)
            o.num(b.v, 2); o.byte(44)
            o.num(b.r, 2); o.byte(44)
            o.num(b.hue, 1); o.byte(44)
            o.num(b.sat, 3); o.byte(44)
            o.num(b.val, 3); o.byte(44)
            o.int(b.area)
            o.byte(93)
            if o.bytes.count + 2 > maxBytes {
                o.bytes.removeSubrange(mark...)
                break
            }
            first = false
        }
        o.raw("]}")
        return o.bytes
    }

    public static func hello(model: String, ios: String, app: String, fmt: String, fmts: [String], port: Int) -> [UInt8] {
        var o = JSONOut()
        o.raw("{\"t\":\"hello\",\"v\":1,\"model\":")
        o.str(model)
        o.raw(",\"ios\":")
        o.str(ios)
        o.raw(",\"app\":")
        o.str(app)
        o.raw(",\"port\":")
        o.int(port)
        o.raw(",\"fmt\":")
        o.str(fmt)
        o.raw(",\"fmts\":[")
        var first = true
        for f in fmts {
            if o.bytes.count + f.utf8.count + 8 > 1000 { break }
            if !first { o.byte(44) }
            o.str(f)
            first = false
        }
        o.raw("]}")
        return o.bytes
    }

    /// Pong: echoes the ping id (number or string) and the phone uptime clock.
    public static func pong(id: Any?, ts: Double) -> [UInt8] {
        var o = JSONOut(capacity: 64)
        o.raw("{\"t\":\"pong\",\"id\":")
        if let s = id as? String {
            o.str(s)
        } else if let d = number(id) {
            if d == d.rounded() && abs(d) < 1e15 {
                o.int(Int(d))
            } else {
                o.num(d, 6)
            }
        } else {
            o.int(0)
        }
        o.raw(",\"ts\":")
        o.num(ts, 6)
        o.byte(125)
        return o.bytes
    }

    /// A JSON number from JSONSerialization output, or nil.
    public static func number(_ a: Any?) -> Double? {
        // No Bool test here: on Apple platforms a JSON 0 or 1 arrives as an
        // NSNumber that also casts to Bool, and it must still count as a number.
        guard let a = a else { return nil }
        if let d = a as? Double { return d }
        if let i = a as? Int { return Double(i) }
        if let f = a as? Float { return Double(f) }
        return nil
    }

    /// Apply a `cfg` message to detection parameters. Unknown keys are ignored.
    public static func applyConfig(_ o: [String: Any], to p: inout DetectParams) {
        if let v = number(o["minVal"]) { p.minVal = min(1.0, max(0.01, v)) }
        if let v = number(o["minSat"]) { p.minSat = min(1.0, max(0.0, v)) }
        if let v = number(o["minArea"]) { p.minArea = max(0.0, v) }
        if let v = number(o["maxArea"]) { p.maxArea = max(1.0, v) }
        if let v = number(o["minFill"]) { p.minFill = min(1.0, max(0.0, v)) }
        if let v = number(o["maxAspect"]) { p.maxAspect = max(1.0, v) }
        if let v = number(o["maxBlobs"]) { p.maxBlobs = Int(min(32.0, max(0.0, v.rounded()))) }
        if let v = number(o["downscale"]) { p.downscale = Int(min(8.0, max(1.0, v.rounded()))) }
    }

    /// Unit quaternion (x, y, z, w) from a rotation matrix given row by row (m[r][c]).
    public static func quat(_ m00: Double, _ m01: Double, _ m02: Double,
                            _ m10: Double, _ m11: Double, _ m12: Double,
                            _ m20: Double, _ m21: Double, _ m22: Double) -> (Double, Double, Double, Double) {
        var x, y, z, w: Double
        let tr = m00 + m11 + m22
        if tr > 0 {
            let s = (tr + 1.0).squareRoot() * 2.0
            w = 0.25 * s
            x = (m21 - m12) / s
            y = (m02 - m20) / s
            z = (m10 - m01) / s
        } else if m00 > m11 && m00 > m22 {
            let s = (1.0 + m00 - m11 - m22).squareRoot() * 2.0
            w = (m21 - m12) / s
            x = 0.25 * s
            y = (m01 + m10) / s
            z = (m02 + m20) / s
        } else if m11 > m22 {
            let s = (1.0 + m11 - m00 - m22).squareRoot() * 2.0
            w = (m02 - m20) / s
            x = (m01 + m10) / s
            y = 0.25 * s
            z = (m12 + m21) / s
        } else {
            let s = (1.0 + m22 - m00 - m11).squareRoot() * 2.0
            w = (m10 - m01) / s
            x = (m02 + m20) / s
            y = (m12 + m21) / s
            z = 0.25 * s
        }
        let n = (x * x + y * y + z * z + w * w).squareRoot()
        if n > 1e-12 {
            x /= n; y /= n; z /= n; w /= n
        }
        return (x, y, z, w)
    }
}
