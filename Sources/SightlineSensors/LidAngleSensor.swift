import Foundation
import IOKit
import IOKit.hid

public struct LidAngleReading: Sendable {
    /// Hinge angle in degrees (0 closed ... ~180 flat).
    public let angle: Double
    /// Seconds on the systemUptime clock.
    public let timestamp: TimeInterval
    /// True while the angle changed within the last ~0.5 s.
    public let isMoving: Bool
}

/// Reads the MacBook hinge angle through the Apple HID sensor (VID 0x05AC, PID 0x8104, usage page 0x20 / usage 0x8A).
/// Needs no permission. Thread safety: all methods may be called from any thread; state is guarded by a lock.
/// `onChange` fires on `callbackQueue` (default: an internal serial queue) whenever the angle changes
/// or `isMoving` flips from true to false.
public final class LidAngleSensor: @unchecked Sendable {
    private let lock = NSLock()
    private let pollQueue = DispatchQueue(label: "sightline.lidangle.poll", qos: .utility)
    private var device: IOHIDDevice?
    private var manager: IOHIDManager?
    private var timer: DispatchSourceTimer?
    private var _angle: Double?
    private var lastAngle: Double?
    private var lastChangeTime: TimeInterval = -.infinity
    private var wasMoving = false
    private var _onChange: ((LidAngleReading) -> Void)?
    private let callbackQueue: DispatchQueue

    public var onChange: ((LidAngleReading) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onChange }
        set { lock.lock(); _onChange = newValue; lock.unlock() }
    }

    /// Latest valid angle in degrees, nil if never read.
    public var angle: Double? { lock.lock(); defer { lock.unlock() }; return _angle }

    public init(callbackQueue: DispatchQueue? = nil) {
        self.callbackQueue = callbackQueue ?? DispatchQueue(label: "sightline.lidangle.callback")
        openDevice()
    }

    deinit { stop(); closeDevice() }

    /// True when the hinge sensor exists on this Mac.
    public var isAvailable: Bool { lock.lock(); defer { lock.unlock() }; return device != nil }

    private func openDevice() {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [kIOHIDVendorIDKey: 0x05AC, kIOHIDProductIDKey: 0x8104,
                                    kIOHIDPrimaryUsagePageKey: 0x20, kIOHIDPrimaryUsageKey: 0x8A]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        guard IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess,
              let dev = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>)?.first,
              IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            return
        }
        manager = mgr
        device = dev
    }

    private func closeDevice() {
        if let d = device { IOHIDDeviceClose(d, IOOptionBits(kIOHIDOptionsTypeNone)) }
        if let m = manager { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)) }
        device = nil; manager = nil
    }

    /// One synchronous read; returns nil if unavailable or the value is implausible.
    public func readNow() -> Double? {
        lock.lock(); let dev = device; lock.unlock()
        guard let dev else { return nil }
        var buf = [UInt8](repeating: 0, count: 8)
        var len = buf.count
        let r = IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, 1, &buf, &len)
        guard r == kIOReturnSuccess, len >= 3 else { return nil }
        let deg = Double(Int(buf[1]) | (Int(buf[2]) << 8))
        return (0...180).contains(deg) ? deg : nil
    }

    /// Starts polling at `interval` seconds on a background queue. No-op if unavailable or already running.
    public func start(interval: TimeInterval = 0.1) {
        guard isAvailable else { return }
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: pollQueue)
        t.schedule(deadline: .now(), repeating: max(0.01, interval))
        t.setEventHandler { [weak self] in self?.poll() }
        timer = t
        t.resume()
    }

    public func stop() {
        lock.lock(); let t = timer; timer = nil; lock.unlock()
        t?.cancel()
    }

    private func poll() {
        guard let a = readNow() else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let changed = lastAngle.map { abs($0 - a) >= 0.5 } ?? true
        if changed { lastChangeTime = now; lastAngle = a }
        _angle = a
        let moving = (now - lastChangeTime) < 0.5
        let fire = changed || (wasMoving && !moving)
        wasMoving = moving
        let cb = _onChange
        lock.unlock()
        if fire, let cb {
            let reading = LidAngleReading(angle: a, timestamp: now, isMoving: moving)
            callbackQueue.async { cb(reading) }
        }
    }
}
