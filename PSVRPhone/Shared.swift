import Foundation

/// Phone uptime clock in seconds. ARFrame.timestamp, ProcessInfo.systemUptime and
/// CACurrentMediaTime() all count host time (mach_absolute_time) since boot,
/// paused while the phone sleeps, so `ts` in frames and pongs share one clock.
/// The screen shows "ms old" = uptime() - ARFrame.timestamp as a live check:
/// it should read a small positive number (tens of ms).
@inline(__always) func uptime() -> Double {
    return ProcessInfo.processInfo.systemUptime
}

/// What the screen shows. Written from the AR and network queues, read on main.
struct UIStats {
    var tracking = "starting"
    var fps = 0.0
    var lagMs = 0.0
    var blobs = 0
    var detectMs = 0.0
    var candidates = 0
    var overflow = false
    var floorY: Double? = nil
    var streaming = false
    var client = "none"
    var sentPerSec = 0.0
    var dropped = 0
    var udp = "starting"
    var tcp = "starting"
    var bonjour = "not advertised yet"
    var arError = ""
    var format = "-"
    var evBias: Double? = nil
}

/// Sent in the hello message.
struct DeviceInfo {
    var model = "iPhone"
    var ios = "?"
    var app = "0.1.0"
    var fmt = "-"
    var fmts: [String] = []
}

/// State shared between the AR queue, the network queue and the UI, behind one lock.
final class Shared {
    private let lock = NSLock()
    private var _params = DetectParams()
    private var _ui = UIStats()
    private var _info = DeviceInfo()
    private var _world = 1

    /// Set once at start-up, before networking starts. Called on the network queue.
    var onExposureBias: ((Float) -> Void)?

    var params: DetectParams {
        lock.lock()
        defer { lock.unlock() }
        return _params
    }

    func applyConfig(_ o: [String: Any]) {
        lock.lock()
        Wire.applyConfig(o, to: &_params)
        lock.unlock()
        if let b = Wire.number(o["evBias"]) {
            onExposureBias?(Float(b))
        }
    }

    var ui: UIStats {
        lock.lock()
        defer { lock.unlock() }
        return _ui
    }

    func updateUI(_ f: (inout UIStats) -> Void) {
        lock.lock()
        f(&_ui)
        lock.unlock()
    }

    var info: DeviceInfo {
        lock.lock()
        defer { lock.unlock() }
        return _info
    }

    func updateInfo(_ f: (inout DeviceInfo) -> Void) {
        lock.lock()
        f(&_info)
        lock.unlock()
    }

    /// Increments whenever the ARKit world is reset, so the laptop can tell that
    /// positions before and after are not in the same frame.
    var world: Int {
        lock.lock()
        defer { lock.unlock() }
        return _world
    }

    func bumpWorld() {
        lock.lock()
        _world += 1
        lock.unlock()
    }
}
