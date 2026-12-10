import Combine
import SwiftUI
import UIKit

@main
struct PSVRPhoneApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var ip = "no Wi-Fi"
    @Published var tracking = "starting"
    @Published var laptop = "none"
    @Published var frames = "-"
    @Published var balls = "-"
    @Published var floor = "not found yet"
    @Published var camera = "-"
    @Published var network = "-"
    @Published var device = "-"
    @Published var problem = ""

    let shared: Shared
    let net: Net
    let tracker: Tracker

    private var isActive = false
    private var savedBrightness: CGFloat? = nil
    private var wakeUntil = 0.0
    private var ticks = 0

    init() {
        let shared = Shared()
        let net = Net(shared: shared)
        let tracker = Tracker(shared: shared, net: net)
        self.shared = shared
        self.net = net
        self.tracker = tracker
        let model = DeviceUtil.modelIdentifier()
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let ios = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        let app = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
        shared.updateInfo { info in
            info.model = model
            info.ios = ios
            info.app = app
        }
    }

    func setPhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            activate()
        case .inactive:
            isActive = false
            restoreBrightness()
        case .background:
            isActive = false
            restoreBrightness()
            tracker.pause()
        @unknown default:
            break
        }
    }

    func activate() {
        isActive = true
        UIApplication.shared.isIdleTimerDisabled = true   // never auto-lock while open
        UIDevice.current.isBatteryMonitoringEnabled = true
        net.start()
        tracker.start()
        refreshIP()
    }

    /// Tap anywhere: full brightness for 15 s so the screen can be read.
    func wake() {
        wakeUntil = uptime() + 15
        restoreBrightness()
    }

    func tick() {
        ticks += 1
        if ticks % 8 == 1 {
            refreshIP()
        }
        let s = shared.ui
        tracking = s.tracking
        laptop = s.client
        frames = String(format: "%.0f fps, %.0f ms old, sent %.0f/s", s.fps, s.lagMs, s.sentPerSec)
            + (s.dropped > 0 ? ", \(s.dropped) dropped" : "")
        balls = "\(s.blobs) seen, \(String(format: "%.1f", s.detectMs)) ms, \(s.candidates) bright"
            + (s.overflow ? ", too many specks" : "")
        if let y = s.floorY {
            floor = String(format: "%.2f m below start", -y)
        } else {
            floor = "not found yet"
        }
        camera = s.format + (s.evBias.map { String(format: ", EV %+.1f", $0) } ?? "")
        network = "UDP \(s.udp), Bonjour \(s.bonjour), TCP \(s.tcp)"
        device = DeviceUtil.batteryText() + ", " + DeviceUtil.thermalText()
        problem = s.arError

        let dim = isActive && s.streaming && uptime() > wakeUntil
        setDim(dim)
    }

    private func refreshIP() {
        ip = DeviceUtil.wifiAddress() ?? "no Wi-Fi"
    }

    private func currentScreen() -> UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        return scene?.screen
    }

    /// Minimum brightness while the laptop is streaming (the screen faces the
    /// visor); the old brightness comes back when streaming stops or the app
    /// leaves the foreground.
    private func setDim(_ dim: Bool) {
        guard let screen = currentScreen() else { return }
        if dim {
            if savedBrightness == nil {
                savedBrightness = screen.brightness
            }
            if screen.brightness > 0 {
                screen.brightness = 0
            }
        } else if let b = savedBrightness {
            screen.brightness = b
            savedBrightness = nil
        }
    }

    func restoreBrightness() {
        setDim(false)
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    private let timer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 3) {
                Text("\(model.ip)   port 7650")
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                // ViewBuilder takes at most 10 children, so the rows sit in a Group.
                Group {
                    InfoRow(label: "Tracking", value: model.tracking)
                    InfoRow(label: "Laptop", value: model.laptop)
                    InfoRow(label: "Frames", value: model.frames)
                    InfoRow(label: "Balls", value: model.balls)
                    InfoRow(label: "Floor", value: model.floor)
                    InfoRow(label: "Camera", value: model.camera)
                    InfoRow(label: "Network", value: model.network)
                    InfoRow(label: "Phone", value: model.device)
                }
                if !model.problem.isEmpty {
                    Text(model.problem)
                        .font(.system(size: 20, weight: .semibold, design: .monospaced))
                        .foregroundColor(.red)
                        .lineLimit(2)
                        .minimumScaleFactor(0.5)
                }
                Text("Tap to light the screen for 15 s. It dims while the laptop is connected.")
                    .font(.system(size: 15))
                    .foregroundColor(.gray)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            model.wake()
        }
        .onReceive(timer) { _ in
            model.tick()
        }
        .onChange(of: scenePhase) { phase in
            model.setPhase(phase)
        }
        .onAppear {
            model.activate()
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }
}

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .foregroundColor(.gray)
                .frame(width: 130, alignment: .leading)
            Text(value)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
        }
        .font(.system(size: 24, weight: .semibold, design: .monospaced))
    }
}

enum DeviceUtil {
    /// Hardware id such as "iPhone14,8" (iPhone 14 Plus).
    static func modelIdentifier() -> String {
        var sys = utsname()
        uname(&sys)
        var s = ""
        for child in Mirror(reflecting: sys.machine).children {
            if let c = child.value as? Int8, c != 0 {
                s.append(Character(Unicode.Scalar(UInt8(bitPattern: c))))
            }
        }
        return s.isEmpty ? "iPhone" : s
    }

    /// IPv4 address of the Wi-Fi interface (en0), or another en* interface.
    static func wifiAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String? = nil
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cursor {
            cursor = p.pointee.ifa_next
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(p.pointee.ifa_flags)
            if (flags & IFF_UP) == 0 || (flags & IFF_LOOPBACK) != 0 { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            if rc != 0 { continue }
            let addr = String(cString: host)
            let name = String(cString: p.pointee.ifa_name)
            if name == "en0" { return addr }
            if fallback == nil && name.hasPrefix("en") { fallback = addr }
        }
        return fallback
    }

    static func batteryText() -> String {
        let level = UIDevice.current.batteryLevel
        if level < 0 { return "battery ?" }
        return "battery \(Int((level * 100).rounded()))%"
    }

    static func thermalText() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "cool"
        case .fair: return "warm"
        case .serious: return "hot"
        case .critical: return "too hot"
        @unknown default: return "?"
        }
    }
}
