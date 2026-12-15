import Foundation
import CoreMotion
import simd
import SightlineTypes

public enum HeadphoneMotionState: Sendable, Equatable {
    case unsupported, notDetermined, denied, disconnected, streaming
}

public struct HeadphoneMotionSample: Sendable {
    /// systemUptime when the callback fired.
    public var arrivalTime: TimeInterval
    /// CMDeviceMotion.timestamp (seconds since boot, sensor clock).
    public var sensorTime: TimeInterval
    /// rad/s, sensor frame.
    public var rotationRate: Vec3
    public var attitude: simd_quatd
    public var gravity: Vec3
    public var userAcceleration: Vec3
}

/// AirPods head tracking via CMHeadphoneMotionManager.
/// Thread safety: methods callable from any thread; callbacks (`onSample`, `onStateChange`, `onEvent`) are invoked on
/// the internal serial OperationQueue "sightline.headphonemotion" (never the main queue).
/// NOTE: start() on first use triggers the Motion & Fitness permission prompt.
///
/// Watchdog: after a Bluetooth blip CoreMotion can report the AirPods as connected again without ever delivering
/// samples. While started, if no sample has arrived for `restartAfterSilence` seconds the manager is torn down and a
/// fresh one started, retried every `retryInterval` seconds until samples flow. No retries while motion is
/// unsupported or authorization is denied/restricted/not yet decided.
public final class HeadphoneMotion: NSObject, CMHeadphoneMotionManagerDelegate, @unchecked Sendable {
    public static let restartAfterSilence: TimeInterval = 3
    public static let retryInterval: TimeInterval = 5
    public static let slowRetryInterval: TimeInterval = 30

    private var manager = CMHeadphoneMotionManager()
    /// Serial queue behind `queue`; the watchdog timer runs on it too, so it is serialised with the motion callbacks.
    private let dispatchQueue: DispatchQueue
    private let queue: OperationQueue
    private let lock = NSLock()
    private var _state: HeadphoneMotionState = .notDetermined
    private var arrivals: [TimeInterval] = []
    private var running = false
    /// Incremented on every (re)start; callbacks from an older manager are ignored.
    private var generation = 0
    private var lastSampleTime = -Double.infinity
    private var lastStartTime = -Double.infinity
    private var restartAttempts = 0
    private var watchdog: DispatchSourceTimer?
    private var _onSample: ((HeadphoneMotionSample) -> Void)?
    private var _onStateChange: ((HeadphoneMotionState) -> Void)?
    private var _onEvent: ((String) -> Void)?

    public var onSample: ((HeadphoneMotionSample) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onSample }
        set { lock.lock(); _onSample = newValue; lock.unlock() }
    }
    public var onStateChange: ((HeadphoneMotionState) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onStateChange }
        set { lock.lock(); _onStateChange = newValue; lock.unlock() }
    }
    /// Human-readable diagnostics: connect/disconnect events, errors and watchdog restarts.
    /// Called when macOS reports the AirPods as connected or gone. "Connected" does not mean motion is
    /// arriving: AirPods that switched to another device (an iPhone) stay connected here but send nothing.
    public var onConnectionChange: ((Bool) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onConnectionChange }
        set { lock.lock(); _onConnectionChange = newValue; lock.unlock() }
    }
    private var _onConnectionChange: ((Bool) -> Void)?
    private var _deviceConnected = false
    public var isDeviceConnected: Bool { lock.lock(); defer { lock.unlock() }; return _deviceConnected }
    private func setDeviceConnected(_ value: Bool) {
        lock.lock()
        let changed = _deviceConnected != value
        _deviceConnected = value
        let cb = _onConnectionChange
        lock.unlock()
        if changed { cb?(value) }
    }

    public var onEvent: ((String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onEvent }
        set { lock.lock(); _onEvent = newValue; lock.unlock() }
    }
    public var state: HeadphoneMotionState { lock.lock(); defer { lock.unlock() }; return _state }
    /// Measured samples/s over the last second (0 when samples have stopped).
    public var sampleRate: Double {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); defer { lock.unlock() }
        return Double(arrivals.filter { now - $0 <= 1.0 }.count)
    }

    public override init() {
        let q = OperationQueue()
        q.name = "sightline.headphonemotion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        let dq = DispatchQueue(label: "sightline.headphonemotion", qos: .userInteractive)
        q.underlyingQueue = dq
        dispatchQueue = dq
        queue = q
        super.init()
        manager.delegate = self
        _state = Self.idleState(of: manager)
    }

    /// Non-prompting availability/authorization query.
    public static var authorizationStatus: CMAuthorizationStatus { CMHeadphoneMotionManager.authorizationStatus() }

    private static func idleState(of manager: CMHeadphoneMotionManager) -> HeadphoneMotionState {
        if !manager.isDeviceMotionAvailable { return .unsupported }
        switch CMHeadphoneMotionManager.authorizationStatus() {
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        default: return manager.isDeviceMotionActive ? .streaming : .disconnected
        }
    }

    private func currentManager() -> CMHeadphoneMotionManager { lock.lock(); defer { lock.unlock() }; return manager }

    private func setState(_ s: HeadphoneMotionState) {
        lock.lock()
        let changed = _state != s
        _state = s
        let cb = _onStateChange
        lock.unlock()
        if changed { cb?(s) }
    }

    private func emit(_ message: String) {
        lock.lock(); let cb = _onEvent; lock.unlock()
        cb?(message)
    }

    /// Begins updates (may prompt for permission). Streaming state is set on the first sample / connect event.
    public func start() {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        restartAttempts = 0
        lastSampleTime = -.infinity
        let m = manager
        lock.unlock()
        guard m.isDeviceMotionAvailable else { setState(.unsupported); return }
        startUpdates(on: m)
        let idle = Self.idleState(of: m)
        setState(idle == .notDetermined ? .disconnected : idle)

        let timer = DispatchSource.makeTimerSource(queue: dispatchQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.checkWatchdog() }
        lock.lock()
        if running, watchdog == nil {
            watchdog = timer; lock.unlock(); timer.resume()
        } else {
            lock.unlock(); timer.resume(); timer.cancel() // a never-resumed source must not be released
        }
    }

    private func startUpdates(on m: CMHeadphoneMotionManager) {
        lock.lock()
        generation += 1
        let gen = generation
        lastStartTime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        m.startDeviceMotionUpdates(to: queue) { [weak self] motion, error in
            guard let self else { return }
            self.lock.lock()
            let current = self.running && self.generation == gen
            self.lock.unlock()
            guard current else { return }
            if let error {
                let ns = error as NSError
                self.emit("headphone motion error: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
                if ns.domain == CMErrorDomain, ns.code == Int(CMErrorMotionActivityNotAuthorized.rawValue) {
                    self.setState(.denied)
                } else {
                    self.setState(Self.idleState(of: m) == .denied ? .denied : .disconnected)
                }
                return
            }
            guard let motion else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let q = motion.attitude.quaternion
            let sample = HeadphoneMotionSample(
                arrivalTime: now, sensorTime: motion.timestamp,
                rotationRate: Vec3(motion.rotationRate.x, motion.rotationRate.y, motion.rotationRate.z),
                attitude: simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w),
                gravity: Vec3(motion.gravity.x, motion.gravity.y, motion.gravity.z),
                userAcceleration: Vec3(motion.userAcceleration.x, motion.userAcceleration.y, motion.userAcceleration.z))
            self.lock.lock()
            self.arrivals.append(now)
            if let first = self.arrivals.first, now - first > 1.0 { self.arrivals.removeAll { now - $0 > 1.0 } }
            let recovered = self.restartAttempts > 0
            self.restartAttempts = 0
            self.lastSampleTime = now
            let cb = self._onSample
            self.lock.unlock()
            if recovered { self.emit("headphone motion: samples flowing again") }
            self.setState(.streaming)
            cb?(sample)
        }
    }

    /// Runs on `dispatchQueue` once a second while started.
    private func checkWatchdog() {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard running else { lock.unlock(); return }
        let old = manager
        let silence = now - max(lastSampleTime, lastStartTime)
        let sinceStart = now - lastStartTime
        let neverSampled = lastSampleTime < lastStartTime
        let attemptsSoFar = restartAttempts
        lock.unlock()

        let idle = Self.idleState(of: old)
        switch idle {
        case .unsupported, .denied:
            setState(idle)
            return
        case .notDetermined:
            return // permission prompt pending: do not stack restarts on it
        default: break
        }
        // Restarting cannot bring back AirPods that another device has taken over, so back off after a few tries.
        let retry = attemptsSoFar < 4 ? Self.retryInterval : Self.slowRetryInterval
        guard silence > Self.restartAfterSilence, !neverSampled || sinceStart >= retry else { return }

        // Tear down and start a fresh manager.
        old.delegate = nil
        old.stopDeviceMotionUpdates()
        let fresh = CMHeadphoneMotionManager()
        fresh.delegate = self
        lock.lock()
        guard running else { lock.unlock(); return }
        manager = fresh
        restartAttempts += 1
        let attempt = restartAttempts
        arrivals.removeAll()
        let lastSample = lastSampleTime
        lock.unlock()
        let ago = lastSample.isFinite ? String(format: "last sample %.1f s ago", now - lastSample) : "no sample yet"
        // Log the first few attempts, then once a minute, so missing AirPods do not flood the log.
        if attempt <= 3 || attempt % 10 == 0 { emit("headphone motion watchdog: restarting updates (attempt \(attempt), \(ago))") }
        setState(.disconnected)
        startUpdates(on: fresh)
    }

    public func stop() {
        lock.lock()
        running = false
        generation += 1
        arrivals.removeAll()
        let timer = watchdog
        watchdog = nil
        let m = manager
        lock.unlock()
        timer?.cancel()
        m.stopDeviceMotionUpdates()
        setState(Self.idleState(of: m))
    }

    // MARK: CMHeadphoneMotionManagerDelegate
    public func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        guard manager === currentManager() else { return }
        // Streaming is only declared by an actual sample: AirPods owned by another device report as
        // connected here and stay silent.
        let wasConnected = isDeviceConnected
        setDeviceConnected(true)
        if !wasConnected { emit("headphone motion: device connected") }
    }
    public func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        guard manager === currentManager() else { return }
        lock.lock(); arrivals.removeAll(); lock.unlock()
        emit("headphone motion: device disconnected")
        setDeviceConnected(false)
        setState(.disconnected)
    }
}
