// Bright blob (PS Move ball) detection on a 4:2:0 bi-planar Y'CbCr image
// (the ARFrame.capturedImage layout: plane 0 = luma, plane 1 = interleaved Cb,Cr).
//
// Plain Swift with no Apple frameworks, so the same file builds in the
// self-test on Linux or macOS.
//
// Method, all on a grid downscaled by `downscale` (point sampled):
//  1. Per sample, HSV value V = max(R,G,B) from Y'CbCr through lookup tables.
//     A sample is "bright" if V >= minVal.
//  2. Connected components (8-connected) of the bright mask, single pass with
//     union-find; per component: pixel count, centroid sums, bounding box.
//  3. Keep components with minArea <= area <= maxArea (full-res pixels),
//     area / bbox area >= minFill and bbox aspect <= maxAspect (rejects
//     lines and strips), largest first.
//  4. Rim pass: the colour of a glowing ball lives at its edge (the core clips
//     to white), so average RGB over the blob's inner edge pixels plus the
//     one-sample ring just outside it, convert the mean to HSV, and drop the
//     blob if that saturation < minSat (white lamps, windows, screens).
//  5. Output full-res centroid, equivalent radius sqrt(area/pi), area, rim HSV.

public struct DetectParams: Equatable {
    /// HSV value threshold for a sample to count as part of a blob, 0-1.
    public var minVal: Double = 0.75
    /// Minimum saturation of the blob's mean rim colour, 0-1.
    public var minSat: Double = 0.35
    /// Minimum blob area in full-resolution pixels.
    public var minArea: Double = 12
    /// Maximum blob area in full-resolution pixels (a ball 15 cm from the lens is about 50000).
    public var maxArea: Double = 60000
    /// Minimum blob area / bounding box area (a disc is 0.785).
    public var minFill: Double = 0.4
    /// Maximum bounding box aspect ratio, long side / short side (rejects strips).
    public var maxAspect: Double = 4.0
    /// At most this many blobs are reported, largest first.
    public var maxBlobs: Int = 8
    /// Work on every Nth pixel in x and y (1 = full resolution).
    public var downscale: Int = 2

    public init() {}
}

public struct Blob {
    public var u: Double      // centroid x, full-res pixels
    public var v: Double      // centroid y, full-res pixels
    public var r: Double      // equivalent radius sqrt(area/pi), full-res pixels
    public var hue: Double    // 0-360, mean rim colour
    public var sat: Double    // 0-1
    public var val: Double    // 0-1
    public var area: Int      // full-res pixels

    public init(u: Double, v: Double, r: Double, hue: Double, sat: Double, val: Double, area: Int) {
        self.u = u; self.v = v; self.r = r
        self.hue = hue; self.sat = sat; self.val = val
        self.area = area
    }
}

public final class BlobDetector {
    /// True if the last frame had more components than the label table holds.
    public private(set) var overflowed = false
    /// Components that passed the area and fill tests in the last frame.
    public private(set) var lastCandidates = 0

    private let maxLabels = 1 << 16

    private var labels: UnsafeMutablePointer<Int32>
    private var labelCap: Int

    private let parent: UnsafeMutablePointer<Int32>
    private let cnt: UnsafeMutablePointer<Int32>
    private let sumX: UnsafeMutablePointer<Int64>
    private let sumY: UnsafeMutablePointer<Int64>
    private let bx0: UnsafeMutablePointer<Int32>
    private let bx1: UnsafeMutablePointer<Int32>
    private let by0: UnsafeMutablePointer<Int32>
    private let by1: UnsafeMutablePointer<Int32>

    // Lookup tables (Y'CbCr to RGB, BT.601, the matrix ARKit's own sample code uses).
    private var lutFull: Bool? = nil
    private let yLut: UnsafeMutablePointer<Int16>   // 256: normalised luma
    private let rCr: UnsafeMutablePointer<Int16>    // 256: R offset from Cr
    private let gCb: UnsafeMutablePointer<Int16>    // 256: G offset from Cb
    private let gCr: UnsafeMutablePointer<Int16>    // 256: G offset from Cr
    private let bCb: UnsafeMutablePointer<Int16>    // 256: B offset from Cb
    private let vOff: UnsafeMutablePointer<Int16>   // 65536: max(R,G,B) - Y, index Cb | Cr << 8

    private var cands: [(label: Int32, count: Int32)] = []

    public init() {
        labelCap = 1
        labels = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        parent = UnsafeMutablePointer<Int32>.allocate(capacity: maxLabels)
        cnt = UnsafeMutablePointer<Int32>.allocate(capacity: maxLabels)
        sumX = UnsafeMutablePointer<Int64>.allocate(capacity: maxLabels)
        sumY = UnsafeMutablePointer<Int64>.allocate(capacity: maxLabels)
        bx0 = UnsafeMutablePointer<Int32>.allocate(capacity: maxLabels)
        bx1 = UnsafeMutablePointer<Int32>.allocate(capacity: maxLabels)
        by0 = UnsafeMutablePointer<Int32>.allocate(capacity: maxLabels)
        by1 = UnsafeMutablePointer<Int32>.allocate(capacity: maxLabels)
        yLut = UnsafeMutablePointer<Int16>.allocate(capacity: 256)
        rCr = UnsafeMutablePointer<Int16>.allocate(capacity: 256)
        gCb = UnsafeMutablePointer<Int16>.allocate(capacity: 256)
        gCr = UnsafeMutablePointer<Int16>.allocate(capacity: 256)
        bCb = UnsafeMutablePointer<Int16>.allocate(capacity: 256)
        vOff = UnsafeMutablePointer<Int16>.allocate(capacity: 65536)
        cands.reserveCapacity(64)
    }

    deinit {
        labels.deallocate()
        parent.deallocate()
        cnt.deallocate()
        sumX.deallocate()
        sumY.deallocate()
        bx0.deallocate()
        bx1.deallocate()
        by0.deallocate()
        by1.deallocate()
        yLut.deallocate()
        rCr.deallocate()
        gCb.deallocate()
        gCr.deallocate()
        bCb.deallocate()
        vOff.deallocate()
    }

    private func ensureLabels(_ n: Int) {
        if n > labelCap {
            labels.deallocate()
            labels = UnsafeMutablePointer<Int32>.allocate(capacity: n)
            labelCap = n
        }
    }

    private func buildLUT(full: Bool) {
        for i in 0..<256 {
            let yN: Double = full ? Double(i) : (Double(i) - 16.0) * 255.0 / 219.0
            yLut[i] = Int16(clamping: Int(yN.rounded()))
            let c: Double = full ? Double(i) - 128.0 : (Double(i) - 128.0) * 255.0 / 224.0
            rCr[i] = Int16(clamping: Int((1.402 * c).rounded()))
            gCb[i] = Int16(clamping: Int((-0.344136 * c).rounded()))
            gCr[i] = Int16(clamping: Int((-0.714136 * c).rounded()))
            bCb[i] = Int16(clamping: Int((1.772 * c).rounded()))
        }
        for cr in 0..<256 {
            for cb in 0..<256 {
                let r = Int(rCr[cr])
                let g = Int(gCb[cb]) + Int(gCr[cr])
                let b = Int(bCb[cb])
                vOff[cb | (cr << 8)] = Int16(clamping: max(r, max(g, b)))
            }
        }
        lutFull = full
    }

    @inline(__always)
    private func find(_ a: Int32) -> Int32 {
        var a = a
        while parent[Int(a)] != a {
            let g = parent[Int(parent[Int(a)])]
            parent[Int(a)] = g
            a = g
        }
        return a
    }

    @inline(__always)
    private func unite(_ a: Int32, _ b: Int32) -> Int32 {
        let ra = find(a)
        let rb = find(b)
        if ra == rb { return ra }
        if ra < rb {
            parent[Int(rb)] = ra
            return ra
        }
        parent[Int(ra)] = rb
        return rb
    }

    @inline(__always)
    private static func clamp255(_ v: Int) -> Int {
        return v < 0 ? 0 : (v > 255 ? 255 : v)
    }

    /// HSV from RGB in 0-1. Hue 0-360.
    public static func hsv(_ r: Double, _ g: Double, _ b: Double) -> (h: Double, s: Double, v: Double) {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let d = mx - mn
        var h = 0.0
        if d > 1e-9 {
            if mx == r {
                h = 60.0 * ((g - b) / d)
            } else if mx == g {
                h = 60.0 * ((b - r) / d + 2.0)
            } else {
                h = 60.0 * ((r - g) / d + 4.0)
            }
            if h < 0 { h += 360.0 }
        }
        let s = mx > 1e-9 ? d / mx : 0.0
        return (h, s, mx)
    }

    /// Detect blobs. `width`/`height` are the luma plane size; the chroma plane
    /// is (width+1)/2 x (height+1)/2 samples of interleaved Cb,Cr bytes.
    public func detect(luma: UnsafePointer<UInt8>, lumaStride: Int,
                       width: Int, height: Int,
                       chroma: UnsafePointer<UInt8>, chromaStride: Int,
                       fullRange: Bool, params: DetectParams) -> [Blob] {
        overflowed = false
        lastCandidates = 0
        let ds = max(1, min(8, params.downscale))
        let off = ds / 2
        let w2 = width / ds
        let h2 = height / ds
        if w2 < 3 || h2 < 3 || params.maxBlobs <= 0 { return [] }
        if lutFull != fullRange { buildLUT(full: fullRange) }
        ensureLabels(w2 * h2)

        let vHi = max(1, min(255, Int((params.minVal * 255.0).rounded(.up))))
        let labels = self.labels
        let parent = self.parent
        let cnt = self.cnt
        let sumX = self.sumX
        let sumY = self.sumY
        let bx0 = self.bx0
        let bx1 = self.bx1
        let by0 = self.by0
        let by1 = self.by1
        let yLut = self.yLut
        let vOff = self.vOff
        let maxLabels = self.maxLabels

        // Pass 1: threshold + provisional labels + per-label stats.
        var n = 1
        var y = 0
        while y < h2 {
            let syy = y &* ds &+ off
            let lrow = luma + syy &* lumaStride
            let crow = chroma + (syy >> 1) &* chromaStride
            let rowBase = y &* w2
            var left: Int32 = 0
            var x = 0
            while x < w2 {
                let sxx = x &* ds &+ off
                let ci = (sxx >> 1) << 1
                let c16 = Int(crow[ci]) | (Int(crow[ci &+ 1]) << 8)
                let v = Int(yLut[Int(lrow[sxx])]) &+ Int(vOff[c16])
                let i = rowBase &+ x
                if v < vHi {
                    labels[i] = 0
                    left = 0
                    x &+= 1
                    continue
                }
                var l = left
                if y > 0 {
                    let up = i &- w2
                    let nN = labels[up]
                    if nN != 0 {
                        l = (l == 0 || l == nN) ? nN : unite(l, nN)
                    } else {
                        if x > 0 {
                            let nW = labels[up &- 1]
                            if nW != 0 { l = (l == 0 || l == nW) ? nW : unite(l, nW) }
                        }
                        if x &+ 1 < w2 {
                            let nE = labels[up &+ 1]
                            if nE != 0 { l = (l == 0 || l == nE) ? nE : unite(l, nE) }
                        }
                    }
                }
                if l == 0 {
                    if n >= maxLabels {
                        overflowed = true
                        labels[i] = 0
                        left = 0
                        x &+= 1
                        continue
                    }
                    l = Int32(n)
                    parent[n] = l
                    cnt[n] = 0
                    sumX[n] = 0
                    sumY[n] = 0
                    bx0[n] = Int32(x)
                    bx1[n] = Int32(x)
                    by0[n] = Int32(y)
                    by1[n] = Int32(y)
                    n &+= 1
                }
                labels[i] = l
                left = l
                let li = Int(l)
                cnt[li] &+= 1
                sumX[li] &+= Int64(x)
                sumY[li] &+= Int64(y)
                let xi = Int32(x)
                if xi < bx0[li] { bx0[li] = xi }
                if xi > bx1[li] { bx1[li] = xi }
                if Int32(y) > by1[li] { by1[li] = Int32(y) }
                x &+= 1
            }
            y &+= 1
        }

        // Resolve: parent[k] <= k always holds, so one ascending sweep gives every
        // label its final root and folds its stats into that root.
        var k = 1
        while k < n {
            let p = parent[k]
            if Int(p) != k {
                let r = parent[Int(p)]
                parent[k] = r
                let ri = Int(r)
                cnt[ri] &+= cnt[k]
                sumX[ri] &+= sumX[k]
                sumY[ri] &+= sumY[k]
                if bx0[k] < bx0[ri] { bx0[ri] = bx0[k] }
                if bx1[k] > bx1[ri] { bx1[ri] = bx1[k] }
                if by0[k] < by0[ri] { by0[ri] = by0[k] }
                if by1[k] > by1[ri] { by1[ri] = by1[k] }
            }
            k += 1
        }

        // Candidates: area and fill tests, keep the largest few (sorted, descending).
        let ds2 = ds * ds
        let minC = params.minArea / Double(ds2)
        let maxC = params.maxArea / Double(ds2)
        let keep = min(32, max(params.maxBlobs * 3, params.maxBlobs))
        cands.removeAll(keepingCapacity: true)
        k = 1
        while k < n {
            if Int(parent[k]) == k {
                let c = cnt[k]
                let dc = Double(c)
                let bw = Int(bx1[k] - bx0[k]) + 1
                let bh = Int(by1[k] - by0[k]) + 1
                let aspect = Double(max(bw, bh)) / Double(min(bw, bh))
                if dc >= minC && dc <= maxC && dc >= params.minFill * Double(bw * bh) && aspect <= params.maxAspect {
                    if cands.count < keep || c > cands[cands.count - 1].count {
                        if cands.count >= keep { cands.removeLast() }
                        var j = cands.count
                        cands.append((label: Int32(k), count: c))
                        while j > 0 && cands[j - 1].count < c {
                            cands.swapAt(j - 1, j)
                            j -= 1
                        }
                    }
                }
            }
            k += 1
        }
        lastCandidates = cands.count

        // Rim pass on the candidates.
        var out: [Blob] = []
        out.reserveCapacity(params.maxBlobs)
        let rCr = self.rCr
        let gCb = self.gCb
        let gCr = self.gCr
        let bCb = self.bCb
        for cand in cands {
            if out.count >= params.maxBlobs { break }
            let R = cand.label
            let ri = Int(R)
            let xa = max(0, Int(bx0[ri]) - 1)
            let xb = min(w2 - 1, Int(bx1[ri]) + 1)
            let ya = max(0, Int(by0[ri]) - 1)
            let yb = min(h2 - 1, Int(by1[ri]) + 1)
            var sr = 0
            var sg = 0
            var sb = 0
            var ns = 0
            var yy = ya
            while yy <= yb {
                var xx = xa
                while xx <= xb {
                    let i = yy * w2 + xx
                    let lm = labels[i]
                    let me = lm != 0 && parent[Int(lm)] == R
                    var nIn = 0
                    var nAll = 0
                    if yy > 0 {
                        nAll += 1
                        let l2 = labels[i - w2]
                        if l2 != 0 && parent[Int(l2)] == R { nIn += 1 }
                    }
                    if yy < h2 - 1 {
                        nAll += 1
                        let l2 = labels[i + w2]
                        if l2 != 0 && parent[Int(l2)] == R { nIn += 1 }
                    }
                    if xx > 0 {
                        nAll += 1
                        let l2 = labels[i - 1]
                        if l2 != 0 && parent[Int(l2)] == R { nIn += 1 }
                    }
                    if xx < w2 - 1 {
                        nAll += 1
                        let l2 = labels[i + 1]
                        if l2 != 0 && parent[Int(l2)] == R { nIn += 1 }
                    }
                    // Inner edge: in the blob with a 4-neighbour outside it (or the image edge).
                    // Outer ring: outside the blob with a 4-neighbour inside it.
                    let edge = me ? (nIn < 4 || nAll < 4) : (nIn > 0)
                    if edge {
                        let sxx = xx * ds + off
                        let syy = yy * ds + off
                        let Y = Int(yLut[Int(luma[syy * lumaStride + sxx])])
                        let ci = (syy >> 1) * chromaStride + ((sxx >> 1) << 1)
                        let cb = Int(chroma[ci])
                        let cr = Int(chroma[ci + 1])
                        sr += BlobDetector.clamp255(Y + Int(rCr[cr]))
                        sg += BlobDetector.clamp255(Y + Int(gCb[cb]) + Int(gCr[cr]))
                        sb += BlobDetector.clamp255(Y + Int(bCb[cb]))
                        ns += 1
                    }
                    xx += 1
                }
                yy += 1
            }
            if ns == 0 { continue }
            let inv = 1.0 / (Double(ns) * 255.0)
            let hsv = BlobDetector.hsv(Double(sr) * inv, Double(sg) * inv, Double(sb) * inv)
            if hsv.s < params.minSat { continue }
            let c = Double(cnt[ri])
            let area = Int(cnt[ri]) * ds2
            let u = Double(sumX[ri]) / c * Double(ds) + Double(off)
            let v = Double(sumY[ri]) / c * Double(ds) + Double(off)
            out.append(Blob(u: u, v: v, r: (Double(area) / Double.pi).squareRoot(),
                            hue: hsv.h, sat: hsv.s, val: hsv.v, area: area))
        }
        return out
    }
}
