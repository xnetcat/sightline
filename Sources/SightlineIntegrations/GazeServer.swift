import AppKit
import Foundation
import Network
import SightlineKit
import SightlineTypes

public enum GazeServerError: Error, LocalizedError {
    case invalidPort
    case failedToListen(String)
    public var errorDescription: String? {
        switch self {
        case .invalidPort: return "Invalid port."
        case .failedToListen(let why): return "The gaze server could not start: \(why)"
        }
    }
}

/// Thread-safe set of connected WebSocket clients (touched from the network queue and the main actor).
final class ConnectionHub: @unchecked Sendable {
    private final class Client { let conn: NWConnection; var inflight = 0; init(_ c: NWConnection) { conn = c } }
    private let lock = NSLock()
    private var clients: [ObjectIdentifier: Client] = [:]
    /// Connections accepted but not yet through the WebSocket handshake.
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    /// The hello message for new clients, describing the display as it is now.
    private var hello = Data()
    let maxClients: Int
    init(maxClients: Int) { self.maxClients = maxClients }

    var count: Int { lock.lock(); defer { lock.unlock() }; return clients.count }
    /// True when no further client can be admitted (checked again in `add`, so a race only ends in a close frame).
    var isFull: Bool { lock.lock(); defer { lock.unlock() }; return clients.count >= maxClients }

    /// Replaces the hello message; when `announce`, sends it to every connected client too.
    func setHello(_ data: Data, announce: Bool) {
        lock.lock()
        hello = data
        let targets = announce ? clients.values.map(\.conn) : []
        lock.unlock()
        for conn in targets { Self.sendText(data, on: conn) }
    }
    var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return pending.count }

    /// Admits a new connection to the handshake stage; false when `maxClients` handshakes are already pending.
    func addPending(_ c: NWConnection) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending.count < maxClients else { return false }
        pending[ObjectIdentifier(c)] = c
        return true
    }

    func isPending(_ c: NWConnection) -> Bool { lock.lock(); defer { lock.unlock() }; return pending[ObjectIdentifier(c)] != nil }

    /// Admits a connection that finished the handshake and sends it the current hello, before any broadcast can reach
    /// it. False when `maxClients` are connected.
    func add(_ c: NWConnection) -> Bool {
        lock.lock(); defer { lock.unlock() }
        pending[ObjectIdentifier(c)] = nil
        guard clients.count < maxClients else { return false }
        clients[ObjectIdentifier(c)] = Client(c)
        Self.sendText(hello, on: c)
        return true
    }

    /// WebSocket close code 1013, "try again later": the server is at its client limit.
    static let tryAgainLaterCloseCode: UInt16 = 1013

    /// Sends a close frame with `code`, then closes the connection.
    static func close(_ conn: NWConnection, code: UInt16) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = (try? NWProtocolWebSocket.CloseCode(rawValue: code)) ?? .protocolCode(.goingAway)
        let ctx = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        conn.send(content: nil, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }

    func remove(_ c: NWConnection) {
        lock.lock()
        clients[ObjectIdentifier(c)] = nil
        pending[ObjectIdentifier(c)] = nil
        lock.unlock()
    }

    func removeAll() -> [NWConnection] {
        lock.lock(); defer { lock.unlock() }
        let all = clients.values.map(\.conn) + pending.values
        clients = [:]
        pending = [:]
        return all
    }

    static func sendText(_ data: Data, on conn: NWConnection, completion: @escaping @Sendable () -> Void = {}) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in completion() })
    }

    /// Sends to every client; a client that is more than a few messages behind is skipped (slow consumer).
    func broadcast(_ data: Data) {
        lock.lock()
        let targets = clients.values.filter { $0.inflight < 8 }
        for t in targets { t.inflight += 1 }
        lock.unlock()
        for t in targets {
            Self.sendText(data, on: t.conn) { [weak self, weak t] in
                guard let self, let t else { return }
                self.lock.lock(); t.inflight -= 1; self.lock.unlock()
            }
        }
    }
}

/// Streams gaze to other apps over a WebSocket bound to the loopback interface only.
/// Protocol: see examples/README.md.
@MainActor
public final class GazeServer {
    public nonisolated static let defaultPort: UInt16 = 7878
    /// Largest message a client may send. Clients have nothing to send but pings and close frames, so anything larger
    /// is refused and the connection closed (otherwise one local process could make the app buffer gigabytes).
    public nonisolated static let maxInboundMessageBytes = 16 * 1024
    /// A connection that has not completed the WebSocket handshake by then is closed.
    public nonisolated static let defaultHandshakeTimeout: TimeInterval = 5

    /// The port requested at init, or the actual port once started (differs when 0 was requested).
    public private(set) var port: UInt16
    public private(set) var isRunning = false
    public var clientCount: Int { hub.count }
    /// Connections still in the WebSocket handshake.
    var pendingHandshakeCount: Int { hub.pendingCount }

    /// Which web pages may read the stream. Native clients (no Origin header) are always allowed.
    public enum OriginPolicy: String, Codable, Sendable {
        /// Only pages served from this Mac (http://localhost, http://127.0.0.1). The default: gaze is
        /// personal data, and without this check any website open in a browser could read it.
        case localOnly
        /// Any page, including files opened from disk and remote sites.
        case any
    }
    /// Takes effect at the next `start()`.
    public var originPolicy: OriginPolicy = .localOnly

    public nonisolated static func isAllowed(origin: String?, policy: OriginPolicy) -> Bool {
        guard let origin, !origin.isEmpty else { return true }
        if policy == .any { return true }
        guard let host = URLComponents(string: origin)?.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "[::1]" || host == "::1"
    }

    private let engine: any GazeEngine
    private let hub: ConnectionHub
    private let queue = DispatchQueue(label: "sightline.gazeserver")
    private var listener: NWListener?
    private var token: ObserverToken?
    private var screenObserver: NSObjectProtocol?
    /// The display geometry the current hello describes.
    private var helloScreen: ScreenGeometry?
    private var lastStatusMessage: TimeInterval = 0
    /// Rate of "no gaze" status messages, Hz.
    private let statusRate = 5.0

    private let handshakeTimeout: TimeInterval

    /// - Parameters:
    ///   - maxClients: connected clients at most, and separately at most this many connections still in the handshake.
    ///   - handshakeTimeout: seconds a new connection has to complete the WebSocket handshake.
    public init(engine: any GazeEngine, port: UInt16 = GazeServer.defaultPort, maxClients: Int = 32,
                handshakeTimeout: TimeInterval = GazeServer.defaultHandshakeTimeout) {
        self.engine = engine
        self.port = port
        self.handshakeTimeout = handshakeTimeout
        self.hub = ConnectionHub(maxClients: maxClients)
        token = engine.addObserver { [weak self] snap in self?.handle(snap) }
        // The engine updates its geometry from the same notification; look after it has.
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshHello() } }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    /// Keeps the hello in step with the engine's display geometry. When it changed, connected clients get the new
    /// hello (see examples/README.md); clients connecting later get it first.
    func refreshHello() {
        let screen = engine.screen
        guard screen != helloScreen else { return }
        let announce = helloScreen != nil && isRunning
        helloScreen = screen
        hub.setHello(Self.helloMessage(screen: screen), announce: announce)
    }

    public func start() throws {
        guard !isRunning else { return }
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = Self.maxInboundMessageBytes
        let policy = originPolicy
        let hub = self.hub
        ws.setClientRequestHandler(queue) { _, headers in
            let origin = headers.first { $0.name.caseInsensitiveCompare("Origin") == .orderedSame }?.value
            // At the client limit the upgrade is refused outright (no "101 Switching Protocols" followed by silence).
            let accept = Self.isAllowed(origin: origin, policy: policy) && !hub.isFull
            return NWProtocolWebSocket.Response(status: accept ? .accept : .reject, subprotocol: nil)
        }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let nwPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: port)
        guard let nwPort else { throw GazeServerError.invalidPort }
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener: NWListener
        do { listener = try NWListener(using: params) } catch { throw GazeServerError.failedToListen(error.localizedDescription) }

        helloScreen = nil
        refreshHello()
        let queue = self.queue
        let timeout = handshakeTimeout
        listener.newConnectionHandler = { conn in
            Self.accept(conn, hub: hub, queue: queue, handshakeTimeout: timeout)
        }

        let ready = DispatchSemaphore(value: 0)
        let box = ResultBox()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: box.set(nil); ready.signal()
            case .failed(let e): box.set(e.localizedDescription); ready.signal()
            case .cancelled: box.set("cancelled"); ready.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + 3) == .timedOut { listener.cancel(); throw GazeServerError.failedToListen("timed out") }
        if let why = box.value { listener.cancel(); throw GazeServerError.failedToListen(why) }
        listener.stateUpdateHandler = nil
        if let p = listener.port?.rawValue { port = p }
        self.listener = listener
        isRunning = true
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        for c in hub.removeAll() { c.cancel() }
    }

    // MARK: Connections (network queue)

    private nonisolated static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback
        default: return false
        }
    }

    private nonisolated static func accept(_ conn: NWConnection, hub: ConnectionHub, queue: DispatchQueue,
                                           handshakeTimeout: TimeInterval) {
        guard isLoopback(conn.endpoint), hub.addPending(conn) else { conn.cancel(); return }
        // Raw TCP connections that never finish the handshake would otherwise stay open for good.
        queue.asyncAfter(deadline: .now() + handshakeTimeout) { [weak conn] in
            guard let conn, hub.isPending(conn) else { return }
            hub.remove(conn)
            conn.cancel()
        }
        conn.stateUpdateHandler = { [weak conn] state in
            guard let conn else { return }
            switch state {
            case .ready:
                // Lost the race for the last place after the upgrade: say why before closing.
                guard hub.add(conn) else { ConnectionHub.close(conn, code: ConnectionHub.tryAgainLaterCloseCode); return }
                receiveLoop(conn, hub: hub)
            case .failed, .cancelled:
                hub.remove(conn)
            default: break
            }
        }
        conn.start(queue: queue)
    }

    /// Incoming messages are ignored, but reading is what surfaces close frames and errors.
    private nonisolated static func receiveLoop(_ conn: NWConnection, hub: ConnectionHub) {
        conn.receiveMessage { _, _, _, error in
            if error != nil { hub.remove(conn); conn.cancel(); return }
            receiveLoop(conn, hub: hub)
        }
    }

    // MARK: Messages

    private func handle(_ snap: EngineSnapshot) {
        guard isRunning else { return }
        refreshHello()
        guard hub.count > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if snap.status == .tracking, snap.gaze != nil {
            if let data = Self.gazeMessage(snap, screen: engine.screen, now: now) { hub.broadcast(data) }
        } else if now - lastStatusMessage >= 1.0 / statusRate {
            lastStatusMessage = now
            if let data = Self.gazeMessage(snap, screen: engine.screen, now: now) { hub.broadcast(data) }
        }
    }

    static func helloMessage(screen: ScreenGeometry) -> Data {
        let obj: [String: Any] = ["type": "hello", "version": 1,
                                  "screen": ["widthPoints": screen.sizePoints.x, "heightPoints": screen.sizePoints.y,
                                             "widthMM": screen.sizeMM.x, "heightMM": screen.sizeMM.y]]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    static func gazeMessage(_ snap: EngineSnapshot, screen: ScreenGeometry, now: TimeInterval) -> Data? {
        func f(_ v: Double) -> Double { v.isFinite ? v : 0 }
        var obj: [String: Any] = ["type": "gaze", "status": snap.status.rawValue]
        if snap.status == .tracking, let g = snap.gaze {
            let w = max(screen.sizePoints.x, 1), h = max(screen.sizePoints.y, 1)
            obj["t"] = f(g.timestamp)
            obj["x"] = f(g.point.x); obj["y"] = f(g.point.y)
            obj["xNorm"] = min(max(f(g.point.x / w), 0), 1); obj["yNorm"] = min(max(f(g.point.y / h), 0), 1)
            obj["rawX"] = f(g.rawPoint.x); obj["rawY"] = f(g.rawPoint.y)
            obj["confidence"] = f(g.confidence)
            obj["fixation"] = g.isFixation
            obj["fixationDuration"] = f(g.fixationDuration)
            obj["onScreen"] = g.onScreen
            if let r = snap.headYawPitchRoll {
                obj["head"] = ["yaw": f(r.x), "pitch": f(r.y), "roll": f(r.z), "distanceMM": f(snap.distanceMM ?? 0)]
            }
            if let lid = snap.lidAngle { obj["lidAngle"] = f(lid) }
        } else {
            obj["t"] = f(now)
        }
        return try? JSONSerialization.data(withJSONObject: obj)
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: String?
    private var done = false
    func set(_ e: String?) { lock.lock(); if !done { error = e; done = true }; lock.unlock() }
    var value: String? { lock.lock(); defer { lock.unlock() }; return error }
}
