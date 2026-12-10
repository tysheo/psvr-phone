import ARKit
import AVFoundation
import CoreVideo
import Foundation

/// Runs ARKit world tracking, spots the Move balls in each camera frame and
/// hands an `f` message per frame to Net.
final class Tracker: NSObject, ARSessionDelegate {
    private let session = ARSession()
    private let queue = DispatchQueue(label: "psvrphone.ar", qos: .userInteractive)
    private let shared: Shared
    private let net: Net
    private let detector = BlobDetector()

    // Main thread only.
    private var running = false
    private var exposureBias: Float? = nil

    // AR queue only.
    private var seq = 0
    private var frameIndex = 0
    private var planes: [UUID: (y: Double, isFloor: Bool)] = [:]
    private var floorY: Double? = nil
    private var lastQ: (Double, Double, Double, Double) = (0, 0, 0, 1)
    private var fpsCount = 0
    private var fpsT0 = 0.0
    private var fps = 0.0
    private var lastBlobCount = 0
    private var lastDetectMs = 0.0

    init(shared: Shared, net: Net) {
        self.shared = shared
        self.net = net
        super.init()
        session.delegate = self
        session.delegateQueue = queue
        // cfg "evBias" arrives on the network queue; the capture device is set on main.
        shared.onExposureBias = { [weak self] bias in
            DispatchQueue.main.async {
                self?.setExposureBias(bias)
            }
        }
    }

    // MARK: - Session control (main thread)

    func start() {
        guard !running else { return }
        running = true
        runSession(reset: false)
    }

    func pause() {
        guard running else { return }
        running = false
        session.pause()
    }

    private func runSession(reset: Bool) {
        guard ARWorldTrackingConfiguration.isSupported else {
            shared.updateUI { $0.arError = "ARKit world tracking is not supported on this device" }
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        config.planeDetection = [.horizontal]
        config.isAutoFocusEnabled = false          // fixed focus keeps the intrinsics stable
        config.isLightEstimationEnabled = false
        config.environmentTexturing = .none
        config.providesAudioData = false
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        if let f = Tracker.pickFormat(formats) {
            config.videoFormat = f
        }
        let chosen = Tracker.describe(config.videoFormat)
        let all = formats.map { Tracker.describe($0) }
        shared.updateInfo { info in
            info.fmt = chosen
            info.fmts = all
        }
        shared.updateUI { s in
            s.format = chosen
            s.arError = ""
        }
        let options: ARSession.RunOptions = reset ? [.resetTracking, .removeExistingAnchors] : []
        session.run(config, options: options)
        if exposureBias != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.applyExposureBias()
            }
        }
    }

    private func restartAfterFailure() {
        guard running else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.planes.removeAll()
            self.floorY = nil
        }
        shared.bumpWorld()
        runSession(reset: true)
    }

    /// 1920x1440 at 60 fps on the wide camera if offered, else the largest 60 fps
    /// 4:3 format, else the largest 60 fps format, else ARKit's default.
    static func pickFormat(_ formats: [ARConfiguration.VideoFormat]) -> ARConfiguration.VideoFormat? {
        let sixty = formats.filter { $0.framesPerSecond == 60 }
        let wide = sixty.filter { $0.captureDeviceType == .builtInWideAngleCamera }
        let pool = wide.isEmpty ? sixty : wide
        if let f = pool.first(where: { Int($0.imageResolution.width) == 1920 && Int($0.imageResolution.height) == 1440 }) {
            return f
        }
        let fourThree = pool.filter { abs($0.imageResolution.width * 3 - $0.imageResolution.height * 4) < 1 }
        if let f = fourThree.max(by: { $0.imageResolution.width < $1.imageResolution.width }) {
            return f
        }
        if let f = pool.max(by: { $0.imageResolution.width < $1.imageResolution.width }) {
            return f
        }
        return formats.first
    }

    static func describe(_ f: ARConfiguration.VideoFormat) -> String {
        let w = Int(f.imageResolution.width)
        let h = Int(f.imageResolution.height)
        let type = f.captureDeviceType
        let cam: String
        if type == .builtInWideAngleCamera {
            cam = "wide"
        } else if type == .builtInUltraWideCamera {
            cam = "ultrawide"
        } else if type == .builtInTelephotoCamera {
            cam = "tele"
        } else {
            cam = type.rawValue
        }
        return "\(w)x\(h)@\(f.framesPerSecond) \(cam)"
    }

    // MARK: - Exposure bias (cfg "evBias", optional)

    func setExposureBias(_ bias: Float) {
        exposureBias = bias
        applyExposureBias()
    }

    private func applyExposureBias() {
        guard let bias = exposureBias else { return }
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else {
            shared.updateUI { $0.arError = "exposure bias not available for this camera format" }
            return
        }
        do {
            try device.lockForConfiguration()
            let b = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, bias))
            device.setExposureTargetBias(b, completionHandler: nil)
            device.unlockForConfiguration()
            shared.updateUI { $0.evBias = Double(b) }
        } catch {
            let text = "exposure bias: \(error.localizedDescription)"
            shared.updateUI { $0.arError = text }
        }
    }

    // MARK: - ARSessionDelegate (AR queue)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        process(frame)
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        notePlanes(anchors)
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        notePlanes(anchors)
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        for a in anchors {
            planes[a.identifier] = nil
        }
        recomputeFloor()
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let text = "AR stopped: \(error.localizedDescription)"
        shared.updateUI { $0.arError = text }
        if let arError = error as? ARError, arError.code == .cameraUnauthorized {
            shared.updateUI { $0.arError = "Camera not allowed: Settings > Privacy > Camera > PSVR Phone" }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.restartAfterFailure()
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        shared.updateUI { $0.arError = "AR interrupted" }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        shared.updateUI { $0.arError = "" }
    }

    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool {
        // Keep the same world origin after an interruption if ARKit can find it again.
        return true
    }

    // MARK: - Frame processing (AR queue)

    private func process(_ frame: ARFrame) {
        let now = uptime()
        frameIndex += 1
        fpsCount += 1
        if fpsT0 == 0 {
            fpsT0 = now
        } else if now - fpsT0 >= 1.0 {
            fps = Double(fpsCount) / (now - fpsT0)
            fpsCount = 0
            fpsT0 = now
        }

        let cam = frame.camera
        let streaming = net.streaming

        // Ball spotting: every frame while streaming, every 10th frame otherwise
        // (keeps the on-screen count alive without spending battery).
        var blobs: [Blob] = []
        if streaming || frameIndex % 10 == 0 {
            let params = shared.params
            let t0 = uptime()
            blobs = detect(frame.capturedImage, params)
            lastDetectMs = (uptime() - t0) * 1000.0
            lastBlobCount = blobs.count
        }

        var track = "notavail"
        var why: String? = nil
        switch cam.trackingState {
        case .normal:
            track = "normal"
        case .notAvailable:
            track = "notavail"
        case .limited(let reason):
            track = "limited"
            switch reason {
            case .initializing:
                why = "initializing"
            case .excessiveMotion:
                why = "excessiveMotion"
            case .insufficientFeatures:
                why = "insufficientFeatures"
            case .relocalizing:
                why = "relocalizing"
            @unknown default:
                why = "unknown"
            }
        @unknown default:
            track = "notavail"
        }

        if streaming {
            // Camera-to-world. Column-major: columns.c[r] = m[r][c].
            let T = cam.transform
            let c0 = T.columns.0
            let c1 = T.columns.1
            let c2 = T.columns.2
            let c3 = T.columns.3
            var q = Wire.quat(Double(c0.x), Double(c1.x), Double(c2.x),
                              Double(c0.y), Double(c1.y), Double(c2.y),
                              Double(c0.z), Double(c1.z), Double(c2.z))
            // Keep the quaternion on the same hemisphere as the last one (no sign flips).
            if q.0 * lastQ.0 + q.1 * lastQ.1 + q.2 * lastQ.2 + q.3 * lastQ.3 < 0 {
                q = (-q.0, -q.1, -q.2, -q.3)
            }
            lastQ = q
            let K = cam.intrinsics
            seq += 1
            var f = FrameData()
            f.seq = seq
            f.ts = frame.timestamp
            f.track = track
            f.why = why
            f.p = (Double(c3.x), Double(c3.y), Double(c3.z))
            f.q = q
            f.K = (Double(K.columns.0.x), Double(K.columns.1.y), Double(K.columns.2.x), Double(K.columns.2.y))
            f.res = (Int(cam.imageResolution.width), Int(cam.imageResolution.height))
            f.exp = cam.exposureDuration
            f.floor = floorY
            f.world = shared.world
            f.blobs = blobs
            net.sendFrame(Wire.frame(f))
        }

        let trackText = why.map { "\(track) (\($0))" } ?? track
        let lag = (now - frame.timestamp) * 1000.0
        let fpsNow = fps
        let blobCount = lastBlobCount
        let detectMs = lastDetectMs
        let floorNow = floorY
        let cands = detector.lastCandidates
        let overflow = detector.overflowed
        shared.updateUI { s in
            s.tracking = trackText
            s.fps = fpsNow
            s.lagMs = lag
            s.blobs = blobCount
            s.detectMs = detectMs
            s.floorY = floorNow
            s.candidates = cands
            s.overflow = overflow
        }
    }

    private func detect(_ pb: CVPixelBuffer, _ params: DetectParams) -> [Blob] {
        let format = CVPixelBufferGetPixelFormatType(pb)
        let fullRange: Bool
        if format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            fullRange = true
        } else if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            fullRange = false
        } else {
            return []
        }
        guard CVPixelBufferGetPlaneCount(pb) >= 2 else { return [] }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return [] }
        let width = CVPixelBufferGetWidthOfPlane(pb, 0)
        let height = CVPixelBufferGetHeightOfPlane(pb, 0)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let luma = UnsafePointer<UInt8>(yBase.assumingMemoryBound(to: UInt8.self))
        let chroma = UnsafePointer<UInt8>(cBase.assumingMemoryBound(to: UInt8.self))
        return detector.detect(luma: luma, lumaStride: lumaStride, width: width, height: height,
                               chroma: chroma, chromaStride: chromaStride,
                               fullRange: fullRange, params: params)
    }

    // MARK: - Floor (AR queue)

    private func notePlanes(_ anchors: [ARAnchor]) {
        var changed = false
        for a in anchors {
            guard let plane = a as? ARPlaneAnchor, plane.alignment == .horizontal else { continue }
            var isFloor = false
            if ARPlaneAnchor.isClassificationSupported {
                if case .floor = plane.classification {
                    isFloor = true
                }
            }
            planes[plane.identifier] = (y: Double(plane.transform.columns.3.y), isFloor: isFloor)
            changed = true
        }
        if changed {
            recomputeFloor()
        }
    }

    /// Lowest plane ARKit classified as floor, else the lowest horizontal plane.
    private func recomputeFloor() {
        var lowest: Double? = nil
        var lowestFloor: Double? = nil
        for (_, p) in planes {
            if lowest == nil || p.y < lowest! {
                lowest = p.y
            }
            if p.isFloor && (lowestFloor == nil || p.y < lowestFloor!) {
                lowestFloor = p.y
            }
        }
        floorY = lowestFloor ?? lowest
    }
}
