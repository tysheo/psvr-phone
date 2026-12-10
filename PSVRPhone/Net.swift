import Foundation
import Network

/// UDP 7650 (main link) plus an optional TCP 7650 debug stream.
///
/// UDP: the laptop sends hello / ping / cfg datagrams to the phone. Every reply
/// and every frame goes back on the NWConnection that the UDP listener handed
/// out for that laptop address, so it leaves FROM local port 7650 TO the
/// laptop's source address and port (a firewall on the laptop sees replies,
/// not new connections). Frames go to whoever sent the latest datagram and
/// stop after 3 s of silence.
///
/// TCP: one client at a time, newline-delimited JSON, same messages. For
/// debugging with `nc <phone-ip> 7650`.
final class Net {
    static let port: UInt16 = 7650
    static let silenceTimeout = 3.0
    static let bonjourType = "_psvrphone._udp"

    private let queue = DispatchQueue(label: "psvrphone.net", qos: .userInteractive)
    private let shared: Shared

    private final class Peer {
        let conn: NWConnection
        var lastHeard: Double
        var inflight = 0

        init(_ conn: NWConnection, _ t: Double) {
            self.conn = conn
            self.lastHeard = t
        }
    }

    // Everything below is only touched on `queue`.
    private var udpListener: NWListener?
    private var tcpListener: NWListener?
    private var udpPeers: [ObjectIdentifier: Peer] = [:]
    private var active: Peer?
    private var tcpPeer: Peer?
    private var tcpBuf: [UInt8] = []
    private var timer: DispatchSourceTimer?
    private var restartPending = false
    private var sentCount = 0
    private var dropCount = 0
    private var rateT0 = 0.0

    // Read from the AR queue.
    private let lock = NSLock()
    private var _streaming = false

    init(shared: Shared) {
        self.shared = shared
    }

    /// True while a laptop is listening (UDP heard within 3 s, or a TCP client).
    var streaming: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _streaming
    }

    /// Idempotent: starts whatever is not running.
    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    /// Called from the AR queue. Never blocks: hops to the network queue and
    /// drops the frame there if the connection is backed up.
    func sendFrame(_ bytes: [UInt8]) {
        queue.async { [weak self] in
            self?.frameOnQueue(bytes)
        }
    }

    // MARK: - Listeners

    private func startOnQueue() {
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.25, repeating: 0.25)
            t.setEventHandler { [weak self] in
                self?.tick()
            }
            t.resume()
            timer = t
            rateT0 = uptime()
        }
        if udpListener == nil { startUDP() }
        if tcpListener == nil { startTCP() }
    }

    private func scheduleRestart() {
        if restartPending { return }
        restartPending = true
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            self.restartPending = false
            self.startOnQueue()
        }
    }

    private func startUDP() {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.serviceClass = .interactiveVoice
        guard let port = NWEndpoint.Port(rawValue: Net.port) else { return }
        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: port)
        } catch {
            let text = "UDP listen error: \(error)"
            shared.updateUI { $0.udp = text }
            scheduleRestart()
            return
        }
        listener.service = NWListener.Service(name: "PSVR Phone", type: Net.bonjourType, domain: nil, txtRecord: nil)
        listener.serviceRegistrationUpdateHandler = { [weak self] change in
            guard let self = self else { return }
            switch change {
            case .add(let endpoint):
                let text = "advertised as \(endpoint)"
                self.shared.updateUI { $0.bonjour = text }
            case .remove:
                self.shared.updateUI { $0.bonjour = "advert removed" }
            @unknown default:
                break
            }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self = self, let listener = listener else { return }
            self.listenerChanged(listener, isUDP: true, state: state)
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptUDP(conn)
        }
        udpListener = listener
        listener.start(queue: queue)
    }

    private func startTCP() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
        }
        guard let port = NWEndpoint.Port(rawValue: Net.port) else { return }
        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: port)
        } catch {
            let text = "TCP listen error: \(error)"
            shared.updateUI { $0.tcp = text }
            scheduleRestart()
            return
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self = self, let listener = listener else { return }
            self.listenerChanged(listener, isUDP: false, state: state)
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptTCP(conn)
        }
        tcpListener = listener
        listener.start(queue: queue)
    }

    private func listenerChanged(_ listener: NWListener, isUDP: Bool, state: NWListener.State) {
        let text: String
        switch state {
        case .setup:
            text = "setting up"
        case .waiting(let error):
            text = "waiting: \(error) (check Settings > Privacy > Local Network)"
        case .ready:
            text = "listening on \(Net.port)"
        case .failed(let error):
            text = "failed: \(error), retrying"
            listener.cancel()
            if isUDP {
                if udpListener === listener { udpListener = nil }
            } else {
                if tcpListener === listener { tcpListener = nil }
            }
            scheduleRestart()
        case .cancelled:
            return
        @unknown default:
            text = "unknown state"
        }
        shared.updateUI { s in
            if isUDP {
                s.udp = text
            } else {
                s.tcp = text
            }
        }
    }

    // MARK: - UDP

    private func acceptUDP(_ conn: NWConnection) {
        let peer = Peer(conn, uptime())
        udpPeers[ObjectIdentifier(conn)] = peer
        conn.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self = self, let peer = peer else { return }
            switch state {
            case .failed, .cancelled:
                self.removeUDP(peer)
            default:
                break
            }
        }
        conn.start(queue: queue)
        receiveUDP(peer)
    }

    private func removeUDP(_ peer: Peer) {
        peer.conn.cancel()
        udpPeers[ObjectIdentifier(peer.conn)] = nil
        if active === peer {
            active = nil
        }
        updateStreaming()
    }

    private func receiveUDP(_ peer: Peer) {
        peer.conn.receiveMessage { [weak self, weak peer] data, _, _, error in
            guard let self = self, let peer = peer else { return }
            let t = uptime()
            if let data = data, !data.isEmpty {
                self.gotDatagram([UInt8](data), from: peer, at: t)
            }
            if error == nil {
                self.receiveUDP(peer)
            }
        }
    }

    private func gotDatagram(_ bytes: [UInt8], from peer: Peer, at t: Double) {
        peer.lastHeard = t
        var helloSent = false
        if active !== peer {
            active = peer
            peer.inflight = 0
            _ = send(helloBytes(), to: peer, isFrame: false)
            helloSent = true
        }
        updateStreaming()
        handleMessage(bytes, at: t, helloSent: helloSent) { reply in
            _ = self.send(reply, to: peer, isFrame: false)
        }
    }

    // MARK: - TCP (debug)

    private func acceptTCP(_ conn: NWConnection) {
        if let old = tcpPeer {
            old.conn.cancel()
        }
        let peer = Peer(conn, uptime())
        tcpPeer = peer
        tcpBuf.removeAll()
        conn.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self = self, let peer = peer else { return }
            switch state {
            case .ready:
                var line = self.helloBytes()
                line.append(10)
                _ = self.send(line, to: peer, isFrame: false)
            case .failed, .cancelled:
                peer.conn.cancel()
                if self.tcpPeer === peer {
                    self.tcpPeer = nil
                    self.updateStreaming()
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
        receiveTCP(peer)
        updateStreaming()
    }

    private func receiveTCP(_ peer: Peer) {
        peer.conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak peer] data, _, isComplete, error in
            guard let self = self, let peer = peer else { return }
            let t = uptime()
            if let data = data, !data.isEmpty, self.tcpPeer === peer {
                peer.lastHeard = t
                self.tcpBuf.append(contentsOf: data)
                while let nl = self.tcpBuf.firstIndex(of: 10) {
                    let line = Array(self.tcpBuf[0..<nl])
                    self.tcpBuf.removeSubrange(0...nl)
                    if !line.isEmpty {
                        self.handleMessage(line, at: t, helloSent: false) { reply in
                            var out = reply
                            out.append(10)
                            _ = self.send(out, to: peer, isFrame: false)
                        }
                    }
                }
                if self.tcpBuf.count > 65536 {
                    self.tcpBuf.removeAll()
                }
            }
            if isComplete || error != nil {
                peer.conn.cancel()
                return
            }
            self.receiveTCP(peer)
        }
    }

    // MARK: - Messages

    private func helloBytes() -> [UInt8] {
        let i = shared.info
        return Wire.hello(model: i.model, ios: i.ios, app: i.app, fmt: i.fmt, fmts: i.fmts, port: Int(Net.port))
    }

    private func handleMessage(_ bytes: [UInt8], at t: Double, helloSent: Bool, reply: ([UInt8]) -> Void) {
        guard let any = try? JSONSerialization.jsonObject(with: Data(bytes), options: []),
              let obj = any as? [String: Any],
              let type = obj["t"] as? String else { return }
        switch type {
        case "ping":
            reply(Wire.pong(id: obj["id"], ts: t))
        case "hello":
            if !helloSent {
                reply(helloBytes())
            }
        case "cfg":
            shared.applyConfig(obj)
        default:
            break
        }
    }

    /// Returns false if a frame was dropped because the connection is backed up.
    private func send(_ bytes: [UInt8], to peer: Peer, isFrame: Bool) -> Bool {
        if isFrame && peer.inflight >= 3 {
            dropCount += 1
            return false
        }
        peer.inflight += 1
        peer.conn.send(content: Data(bytes), completion: .contentProcessed { [weak peer] _ in
            if let p = peer {
                p.inflight = max(0, p.inflight - 1)
            }
        })
        return true
    }

    private func frameOnQueue(_ bytes: [UInt8]) {
        let t = uptime()
        var sent = false
        if let a = active, t - a.lastHeard < Net.silenceTimeout {
            if send(bytes, to: a, isFrame: true) { sent = true }
        }
        if let p = tcpPeer {
            var line = bytes
            line.append(10)
            if send(line, to: p, isFrame: true) { sent = true }
        }
        if sent {
            sentCount += 1
        }
    }

    // MARK: - Housekeeping

    private func updateStreaming() {
        let t = uptime()
        var s = false
        if let a = active, t - a.lastHeard < Net.silenceTimeout { s = true }
        if tcpPeer != nil { s = true }
        lock.lock()
        _streaming = s
        lock.unlock()
    }

    private func tick() {
        let t = uptime()
        // Forget laptops that went quiet (old source ports after a restart, etc).
        for (id, p) in udpPeers where p !== active && t - p.lastHeard > 10 {
            p.conn.cancel()
            udpPeers[id] = nil
        }
        if let a = active, t - a.lastHeard > 120 {
            a.conn.cancel()
            udpPeers[ObjectIdentifier(a.conn)] = nil
            active = nil
        }
        updateStreaming()

        var rate: Double? = nil
        if t - rateT0 >= 1.0 {
            rate = Double(sentCount) / (t - rateT0)
            sentCount = 0
            rateT0 = t
        }
        var client = "none"
        if let a = active {
            let age = t - a.lastHeard
            if age < Net.silenceTimeout {
                client = "UDP \(a.conn.endpoint)"
            } else {
                client = "UDP \(a.conn.endpoint), silent \(Int(age)) s"
            }
        }
        if let p = tcpPeer {
            client = (client == "none" ? "" : client + ", ") + "TCP \(p.conn.endpoint)"
        }
        let streaming = self.streaming
        let drops = dropCount
        shared.updateUI { s in
            s.client = client
            s.streaming = streaming
            s.dropped = drops
            if let r = rate {
                s.sentPerSec = r
            }
        }
    }
}
