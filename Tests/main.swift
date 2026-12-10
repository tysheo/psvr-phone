// Self-test for Detector.swift and Wire.swift, built with swiftc outside Xcode:
//   swiftc -O PSVRPhone/Detector.swift PSVRPhone/Wire.swift Tests/main.swift -o selftest
// Draws a synthetic 1920x1440 NV12 frame with glowing balls, a white lamp,
// light strips and noise, then checks what the detector reports.

import Foundation

var failures = 0
func check(_ ok: Bool, _ msg: String) {
    if ok {
        print("ok    \(msg)")
    } else {
        print("FAIL  \(msg)")
        failures += 1
    }
}

struct Ball {
    var cx: Double, cy: Double
    var core: Double          // radius of the white clipped core
    var radius: Double        // outer radius of the bright coloured rim
    var glow: Double          // radius of the dim glow beyond the rim
    var rim: (Double, Double, Double)
    var coreColor: (Double, Double, Double)
}

let W = 1920, H = 1440
let lumaStride = W + 64
let chromaStride = W + 32

let balls: [Ball] = [
    // Clipped magenta ball: white core, magenta rim, dim glow.
    Ball(cx: 500.3, cy: 400.7, core: 15, radius: 22, glow: 26,
         rim: (230, 40, 230), coreColor: (255, 255, 255)),
    // Unclipped cyan ball.
    Ball(cx: 1400.6, cy: 900.2, core: 0, radius: 10, glow: 13,
         rim: (40, 230, 230), coreColor: (40, 230, 230)),
    // Small pure-blue ball (low luma, high V).
    Ball(cx: 1000.0, cy: 1200.0, core: 0, radius: 6, glow: 8,
         rim: (20, 20, 255), coreColor: (20, 20, 255)),
    // Orange ball touching the left image edge.
    Ball(cx: 6.0, cy: 700.0, core: 6, radius: 12, glow: 14,
         rim: (250, 140, 20), coreColor: (255, 255, 240)),
]
// White lamp: bright, no colour, must be rejected by minSat.
let lamp = Ball(cx: 300, cy: 1100, core: 30, radius: 40, glow: 46,
                rim: (235, 235, 235), coreColor: (255, 255, 255))

var seed: UInt64 = 12345
func noise() -> Double {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return Double((seed >> 33) % 21) - 10.0
}

func color(_ x: Double, _ y: Double) -> (Double, Double, Double) {
    // Red horizontal light strip 300x4 and a bright green diagonal line.
    if y >= 200 && y < 204 && x >= 1200 && x < 1500 { return (255, 60, 40) }
    if abs((x - 1600) - (y - 300)) < 2.0 && x >= 1600 && x < 1800 { return (60, 255, 60) }
    // Single bright speck (below minArea).
    if Int(x) == 900 && Int(y) == 100 { return (255, 0, 0) }
    for b in balls + [lamp] {
        let d = ((x - b.cx) * (x - b.cx) + (y - b.cy) * (y - b.cy)).squareRoot()
        if d < b.core { return b.coreColor }
        if d < b.radius { return b.rim }
        if d < b.glow { return (b.rim.0 * 0.55, b.rim.1 * 0.55, b.rim.2 * 0.55) }
    }
    return (70, 72, 68)
}

func makeFrame(fullRange: Bool) -> ([UInt8], [UInt8]) {
    var luma = [UInt8](repeating: 0, count: lumaStride * H)
    var chroma = [UInt8](repeating: 0, count: chromaStride * (H / 2))
    func clampByte(_ v: Double) -> UInt8 { return UInt8(max(0, min(255, v.rounded()))) }
    func ycc(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = c
        let y = 0.299 * r + 0.587 * g + 0.114 * b
        let cb = -0.168736 * r - 0.331264 * g + 0.5 * b
        let cr = 0.5 * r - 0.418688 * g - 0.081312 * b
        if fullRange { return (y, 128 + cb, 128 + cr) }
        return (16 + y * 219.0 / 255.0, 128 + cb * 224.0 / 255.0, 128 + cr * 224.0 / 255.0)
    }
    for y in 0..<H {
        for x in 0..<W {
            var c = color(Double(x), Double(y))
            let n = noise()
            c = (c.0 + n, c.1 + n, c.2 + n)
            luma[y * lumaStride + x] = clampByte(ycc(c).0)
        }
    }
    for cy in 0..<(H / 2) {
        for cx in 0..<(W / 2) {
            var acc = (0.0, 0.0, 0.0)
            for dy in 0..<2 {
                for dx in 0..<2 {
                    let c = color(Double(cx * 2 + dx), Double(cy * 2 + dy))
                    acc = (acc.0 + c.0 / 4, acc.1 + c.1 / 4, acc.2 + c.2 / 4)
                }
            }
            let v = ycc(acc)
            chroma[cy * chromaStride + cx * 2] = clampByte(v.1)
            chroma[cy * chromaStride + cx * 2 + 1] = clampByte(v.2)
        }
    }
    return (luma, chroma)
}

func hueDist(_ a: Double, _ b: Double) -> Double {
    let d = abs(a - b).truncatingRemainder(dividingBy: 360)
    return min(d, 360 - d)
}

func runDetector(fullRange: Bool, downscale: Int, timed: Bool) {
    let (luma, chroma) = makeFrame(fullRange: fullRange)
    let det = BlobDetector()
    var p = DetectParams()
    p.downscale = downscale
    var blobs: [Blob] = []
    luma.withUnsafeBufferPointer { lb in
        chroma.withUnsafeBufferPointer { cb in
            blobs = det.detect(luma: lb.baseAddress!, lumaStride: lumaStride, width: W, height: H,
                               chroma: cb.baseAddress!, chromaStride: chromaStride,
                               fullRange: fullRange, params: p)
            if timed {
                let n = 200
                let t0 = Date()
                for _ in 0..<n {
                    _ = det.detect(luma: lb.baseAddress!, lumaStride: lumaStride, width: W, height: H,
                                   chroma: cb.baseAddress!, chromaStride: chromaStride,
                                   fullRange: fullRange, params: p)
                }
                let ms = Date().timeIntervalSince(t0) * 1000 / Double(n)
                print(String(format: "time  downscale %ld: %.2f ms per 1920x1440 frame", downscale, ms))
            }
        }
    }
    let tag = "[\(fullRange ? "full" : "video") ds=\(downscale)]"
    for b in blobs {
        print(String(format: "      blob u=%.2f v=%.2f r=%.2f hue=%.1f sat=%.3f val=%.3f area=%ld",
                     b.u, b.v, b.r, b.hue, b.sat, b.val, b.area))
    }
    check(blobs.count == 4, "\(tag) 4 balls found, lamp/strips/speck rejected (got \(blobs.count), candidates \(det.lastCandidates))")
    let expectHue: [Double] = [300, 180, 240, 28]
    let tol = Double(downscale) * 0.75 + 0.4
    for (i, ball) in balls.enumerated() {
        guard let b = blobs.min(by: {
            hypot($0.u - ball.cx, $0.v - ball.cy) < hypot($1.u - ball.cx, $1.v - ball.cy)
        }) else {
            check(false, "\(tag) ball \(i) missing")
            continue
        }
        let err = hypot(b.u - ball.cx, b.v - ball.cy)
        if i == 3 {
            // Cut by the image edge: centroid is biased inwards, only check it was found.
            check(err < 6, "\(tag) edge ball found near (\(ball.cx),\(ball.cy)), err \(String(format: "%.2f", err))")
        } else {
            check(err < tol, "\(tag) ball \(i) centroid error \(String(format: "%.2f", err)) px < \(tol)")
            check(abs(b.r - ball.radius) < Double(downscale) + 0.6,
                  "\(tag) ball \(i) radius \(String(format: "%.2f", b.r)) vs \(ball.radius)")
        }
        check(hueDist(b.hue, expectHue[i]) < 15, "\(tag) ball \(i) hue \(String(format: "%.1f", b.hue)) vs \(expectHue[i])")
        check(b.sat >= 0.35, "\(tag) ball \(i) rim sat \(String(format: "%.3f", b.sat))")
    }
    if blobs.count >= 2 {
        check(blobs[0].area >= blobs[1].area, "\(tag) blobs sorted largest first")
    }
}

// Detector
runDetector(fullRange: true, downscale: 2, timed: true)
runDetector(fullRange: false, downscale: 2, timed: false)
runDetector(fullRange: true, downscale: 1, timed: true)
runDetector(fullRange: true, downscale: 3, timed: false)

// Saturation filter off: lamp must then be reported too.
do {
    let (luma, chroma) = makeFrame(fullRange: true)
    let det = BlobDetector()
    var p = DetectParams()
    p.minSat = 0
    var n = 0
    luma.withUnsafeBufferPointer { lb in
        chroma.withUnsafeBufferPointer { cb in
            n = det.detect(luma: lb.baseAddress!, lumaStride: lumaStride, width: W, height: H,
                           chroma: cb.baseAddress!, chromaStride: chromaStride,
                           fullRange: true, params: p).count
        }
    }
    check(n == 5, "minSat 0 lets the white lamp through (got \(n))")
}

// Wire: frame
func parse(_ bytes: [UInt8]) -> [String: Any]? {
    return (try? JSONSerialization.jsonObject(with: Data(bytes), options: [])) as? [String: Any]
}

do {
    var f = FrameData()
    f.seq = 1234
    f.ts = 5123.4567891
    f.track = "limited"
    f.why = "excessiveMotion"
    f.p = (0.1, -1.25, 3.000004)
    f.q = (0, 0.7071068, 0, 0.7071068)
    f.K = (1450.123, 1450.5, 959.75, 719.25)
    f.res = (1920, 1440)
    f.exp = 0.0083
    f.floor = -1.21
    f.world = 2
    for i in 0..<40 {
        f.blobs.append(Blob(u: 1919.99, v: 1439.99 - Double(i), r: 123.45, hue: 359.9, sat: 0.999, val: 1, area: 47912))
    }
    let bytes = Wire.frame(f)
    let obj = parse(bytes)
    check(obj != nil, "frame parses as JSON (\(bytes.count) bytes)")
    check(bytes.count <= 1200, "frame with 40 blobs trimmed to <= 1200 bytes (\(bytes.count))")
    if let o = obj {
        check(o["t"] as? String == "f", "frame t")
        check(Wire.number(o["seq"]) == 1234, "frame seq")
        check(abs((Wire.number(o["ts"]) ?? 0) - 5123.456789) < 1e-6, "frame ts")
        check(o["why"] as? String == "excessiveMotion", "frame why")
        let p = o["p"] as? [Any] ?? []
        check(p.count == 3 && abs((Wire.number(p[1]) ?? 0) + 1.25) < 1e-9, "frame p")
        let blobs = o["blobs"] as? [Any] ?? []
        check(blobs.count > 5, "frame keeps \(blobs.count) blobs")
        check(Wire.number(o["floor"]) == -1.21, "frame floor")
        check(Wire.number(o["world"]) == 2, "frame world")
    }
    print("      " + String(decoding: Wire.frame({ var g = f; g.blobs = Array(f.blobs.prefix(2)); return g }()), as: UTF8.self))
    var e = FrameData()
    e.p = (Double.nan, -0.0, 1e20)
    let eb = Wire.frame(e)
    check(parse(eb) != nil, "frame with NaN / -0 / 1e20 still parses: " + String(decoding: eb, as: UTF8.self))
}

// Wire: numbers
do {
    func s(_ v: Double, _ d: Int) -> String {
        var o = JSONOut()
        o.num(v, d)
        return String(decoding: o.bytes, as: UTF8.self)
    }
    check(s(0.5, 3) == "0.5", "num 0.5")
    check(s(-0.0004, 3) == "0", "num tiny negative rounds to 0")
    check(s(-1.2346, 3) == "-1.235", "num -1.2346 -> \(s(-1.2346, 3))")
    check(s(100, 2) == "100", "num 100")
    check(s(0.05, 2) == "0.05", "num 0.05 -> \(s(0.05, 2))")
    check(s(5123.000001, 6) == "5123.000001", "num 5123.000001 -> \(s(5123.000001, 6))")
    var o = JSONOut()
    o.int(-120)
    o.byte(44)
    o.int(9_876_543_210)
    check(String(decoding: o.bytes, as: UTF8.self) == "-120,9876543210", "int formatting")
    var q = JSONOut()
    q.str("a\"b\\c\n")
    check(String(decoding: q.bytes, as: UTF8.self) == "\"a\\\"b\\\\c\\u000a\"", "string escaping")
}

// Wire: pong, hello, cfg
do {
    let ping = parse(Array("{\"t\":\"ping\",\"id\":7}".utf8))!
    let pong = parse(Wire.pong(id: ping["id"], ts: 12.5))
    check(Wire.number(pong?["id"]) == 7 && Wire.number(pong?["ts"]) == 12.5, "pong echoes id 7")
    let ping1 = parse(Array("{\"t\":\"ping\",\"id\":1}".utf8))!
    check(Wire.number(parse(Wire.pong(id: ping1["id"], ts: 1))?["id"]) == 1, "pong echoes id 1")
    let pongS = parse(Wire.pong(id: "abc", ts: 1))
    check(pongS?["id"] as? String == "abc", "pong echoes string id")
    let hello = Wire.hello(model: "iPhone14,8", ios: "18.1", app: "0.1.0", fmt: "1920x1440@60w",
                           fmts: ["1920x1440@60w", "1920x1080@60w", "1280x720@60w", "3840x2880@30w"], port: 7650)
    check(parse(hello)?["t"] as? String == "hello", "hello parses: " + String(decoding: hello, as: UTF8.self))
    var p = DetectParams()
    let cfg = parse(Array("{\"t\":\"cfg\",\"minVal\":0.8,\"minSat\":0,\"minArea\":20,\"maxBlobs\":4,\"downscale\":1,\"minFill\":1}".utf8))!
    Wire.applyConfig(cfg, to: &p)
    check(p.minVal == 0.8 && p.minSat == 0 && p.minArea == 20 && p.maxBlobs == 4 && p.downscale == 1 && p.minFill == 1,
          "cfg applied (0 and 1 values included): \(p)")
    var p2 = DetectParams()
    Wire.applyConfig(parse(Array("{\"t\":\"cfg\",\"downscale\":99,\"maxBlobs\":-3}".utf8))!, to: &p2)
    check(p2.downscale == 8 && p2.maxBlobs == 0, "cfg values clamped")
}

// Wire: quaternion
do {
    // 90 degrees about +Y: x' = z, z' = -x. Matrix rows: [0 0 1; 0 1 0; -1 0 0].
    let q = Wire.quat(0, 0, 1, 0, 1, 0, -1, 0, 0)
    let h = 0.5.squareRoot()
    check(abs(q.1 - h) < 1e-9 && abs(q.3 - h) < 1e-9 && abs(q.0) < 1e-9 && abs(q.2) < 1e-9,
          "quat 90 deg about Y = (0, 0.7071, 0, 0.7071): \(q)")
    // 180 degrees about X: rows [1 0 0; 0 -1 0; 0 0 -1].
    let r = Wire.quat(1, 0, 0, 0, -1, 0, 0, 0, -1)
    check(abs(abs(r.0) - 1) < 1e-9, "quat 180 deg about X: \(r)")
    // Arbitrary rotation round trip: build R from a quaternion, convert back.
    let (x, y, z, w) = (0.1825742, 0.3651484, 0.5477226, 0.7302967)
    let m00 = 1 - 2 * (y * y + z * z), m01 = 2 * (x * y - z * w), m02 = 2 * (x * z + y * w)
    let m10 = 2 * (x * y + z * w), m11 = 1 - 2 * (x * x + z * z), m12 = 2 * (y * z - x * w)
    let m20 = 2 * (x * z - y * w), m21 = 2 * (y * z + x * w), m22 = 1 - 2 * (x * x + y * y)
    let t = Wire.quat(m00, m01, m02, m10, m11, m12, m20, m21, m22)
    let dot = abs(t.0 * x + t.1 * y + t.2 * z + t.3 * w)
    check(abs(dot - 1) < 1e-6, "quat round trip: \(t)")
}

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
