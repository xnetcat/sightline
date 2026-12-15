import AppKit
import AVFoundation
import SightlineTypes

/// A stand-in engine with no camera: the "gaze" follows the mouse pointer with realistic noise and lag.
/// Used for UI development, screenshots and `Sightline --mock`.
@MainActor
public final class MockEngine: GazeEngine {
    public private(set) var snapshot = EngineSnapshot()
    public var settings = EngineSettings()
    public let screen: ScreenGeometry = BuiltInDisplay.geometry
    public var captureSession: AVCaptureSession? { nil }

    private var observers: [UUID: @MainActor (EngineSnapshot) -> Void] = [:]
    private var timer: Timer?
    private var smoothed = Vec2(600, 400)
    private var fixationStart: TimeInterval?
    private var lastRaw = Vec2(600, 400)
    private var calibrating = false
    private var target: CalibrationTarget?
    private var progress: [Int: Double] = [:]
    private var kinds: [Int: CalibrationTarget.Kind] = [:]
    private var points: [Int: CGPoint] = [:]
    /// When each head-sweep target first appeared; the mock completes its four holds over 4 s from then.
    private var sweepStarts: [Int: TimeInterval] = [:]
    private var calibration: CalibrationSummary?
    private var t0 = ProcessInfo.processInfo.systemUptime
    private var startedAt = ProcessInfo.processInfo.systemUptime

    // Refinement: a simulated prediction offset (points) that shrinks with every point added.
    private var refining = false
    private var refineBias = Vec2(0, 0)
    private var pendingIDs: [Int] = []
    private var refineUndo: [(bias: Vec2, summary: CalibrationSummary?)] = []
    private var refineAdded = 0

    /// An inert engine never starts and never publishes simulated data. The app uses it as a stand-in when the
    /// real engine could not be created, so that no code path can show or stream fake gaze.
    private let inert: Bool
    public init(inert: Bool = false) { self.inert = inert }

    public func addObserver(_ handler: @escaping @MainActor (EngineSnapshot) -> Void) -> ObserverToken {
        let id = UUID()
        observers[id] = handler
        return ObserverToken { [weak self] in
            Task { @MainActor in self?.observers[id] = nil }
        }
    }

    public func start() {
        guard !inert, timer == nil else { return }
        startedAt = ProcessInfo.processInfo.systemUptime
        snapshot.status = .starting
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        snapshot = EngineSnapshot()
        snapshot.calibration = calibration
        publish()
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let t = now - t0
        let mouse = BuiltInDisplay.displayPoint(fromAppKit: NSEvent.mouseLocation)
        let noise = calibration == nil ? 28.0 : 9.0
        let bias = refining ? refineBias : Vec2(0, 0)
        let raw = Vec2(Double(mouse.x) + .random(in: -noise...noise), Double(mouse.y) + .random(in: -noise...noise)) + bias
        let jump = simd_distance(raw, smoothed)
        let alpha = jump > 120 ? 0.9 : (0.55 - 0.45 * settings.smoothing)
        smoothed += (raw - smoothed) * alpha
        if simd_distance(raw, lastRaw) < 60 { fixationStart = fixationStart ?? now } else { fixationStart = nil }
        lastRaw = raw
        let blink = t.truncatingRemainder(dividingBy: 6.5) < 0.12

        var s = EngineSnapshot()
        s.status = blink ? .eyesClosed : .tracking
        s.fps = 30
        s.latencyMs = 24 + .random(in: -2...2)
        let sway = 0.01 * sin(t * 0.7)
        s.faceBox = CGRect(x: 0.36 + sway, y: 0.22, width: 0.28, height: 0.46)
        s.irisCenters = [CGPoint(x: 0.56 + sway, y: 0.40), CGPoint(x: 0.44 + sway, y: 0.40)]
        s.distanceMM = 560 + 15 * sin(t * 0.3)
        s.headYawPitchRoll = SIMD3(4 * sin(t * 0.5), -3 + 2 * sin(t * 0.37), 1.5 * sin(t * 0.21))
        s.lidAngle = 112
        // AirPods: a head turn that comes and goes; the camera follows it a little late and noisier.
        let since = now - startedAt
        let aligned = since > 4
        let turn = pow(max(0, sin(since * 1.1)), 2)
        let gyro = 3 + 48 * turn + .random(in: -1.5...1.5)
        let camera = 3 + 44 * pow(max(0, sin(since * 1.1 - 0.12)), 2) + .random(in: -4...4)
        s.headphones = .connected(fused: aligned)
        s.headphoneDiagnostics = HeadphoneDiagnostics(
            sampleRateHz: 50 + .random(in: -2...2), secondsSinceLastSample: .random(in: 0.005...0.02),
            gyroSpeedDegPerSec: max(0, gyro), cameraSpeedDegPerSec: max(0, camera),
            aligned: aligned, lagMs: aligned ? 120 + .random(in: -6...6) : nil)
        s.brightness = 0.52
        s.gaze = GazeSample(timestamp: now, point: smoothed, rawPoint: raw, pointMM: screen.mm(fromPoints: smoothed),
                            confidence: blink ? 0.2 : 0.92, isFixation: fixationStart != nil,
                            fixationDuration: fixationStart.map { now - $0 } ?? 0,
                            onScreen: smoothed.x >= 0 && smoothed.y >= 0 && smoothed.x <= screen.sizePoints.x && smoothed.y <= screen.sizePoints.y)
        s.calibration = calibration
        snapshot = s
        if calibrating || refining, let target {
            if target.kind == .headSweep, let start = sweepStarts[target.id] {
                progress[target.id] = min(1, (now - start) / Self.sweepDuration)
            } else {
                progress[target.id] = min(1, (progress[target.id] ?? 0) + (refining ? 1.0 / 45 : 1.0 / 24))
            }
        }
        publish()
    }

    private func publish() {
        for handler in observers.values { handler(snapshot) }
    }

    public func beginCalibration() {
        calibrating = true
        progress = [:]; kinds = [:]; points = [:]; sweepStarts = [:]
        target = nil
    }

    public func setCalibrationTarget(_ target: CalibrationTarget?) {
        self.target = target
        if let target { kinds[target.id] = target.kind; points[target.id] = target.point }
        if let target, target.kind == .headSweep, sweepStarts[target.id] == nil {
            sweepStarts[target.id] = ProcessInfo.processInfo.systemUptime
        }
        if let target, refining, !pendingIDs.contains(target.id) { pendingIDs.append(target.id) }
    }

    public func calibrationProgress(for id: Int) -> Double { progress[id] ?? 0 }

    private static let sweepDuration = 4.0

    /// Simulated turn and hold: left, right, up, down, one second each (0.3 s turning, 0.7 s holding).
    public func headSweepGuidance(for id: Int) -> HeadSweepGuidance? {
        guard kinds[id] == .headSweep else { return nil }
        guard let start = sweepStarts[id] else { return HeadSweepGuidance() }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let all = HeadTurnDirection.allCases
        let slot = Int(min(max(elapsed, 0), Self.sweepDuration) / (Self.sweepDuration / Double(all.count)))
        let done = Set(all.prefix(slot))
        guard slot < all.count else { return HeadSweepGuidance(done: done) }
        let u = elapsed - Double(slot) * Self.sweepDuration / Double(all.count)
        let holding = u >= 0.3
        return HeadSweepGuidance(done: done, current: u >= 0.2 ? all[slot] : nil, holding: holding,
                                 holdFraction: holding ? min(1, (u - 0.3) / 0.7) : 0)
    }

    public func finishCalibration() async throws -> CalibrationSummary {
        calibrating = false
        try? await Task.sleep(nanoseconds: 600_000_000)
        let fit = kinds.values.filter { $0 != .validation }.count
        guard fit >= 5 || (fit == 0 && kinds.values.contains(.validation)) else { throw CalibrationError.notEnoughData }
        let mmPerPoint = screen.sizeMM.x / screen.sizePoints.x
        let validation: [CalibrationTargetResult] = kinds.filter { $0.value == .validation }.keys.sorted().compactMap { id in
            guard let p = points[id] else { return nil }
            let dx = CGFloat.random(in: -34...34), dy = CGFloat.random(in: -34...34)
            let mm = Double(hypot(dx, dy)) * mmPerPoint
            return CalibrationTargetResult(target: p, prediction: CGPoint(x: p.x + dx, y: p.y + dy),
                                           errorDegrees: atan(mm / 560) * 180 / .pi, errorMM: mm)
        }
        let n = Double(max(validation.count, 1))
        let summary = CalibrationSummary(date: Date(),
                                         accuracyDegrees: validation.map(\.errorDegrees).reduce(0, +) / n,
                                         accuracyMM: validation.map(\.errorMM).reduce(0, +) / n,
                                         precisionDegrees: 0.31, fitTargetCount: fit == 0 ? (calibration?.fitTargetCount ?? 0) : fit, sampleCount: fit * 24,
                                         validation: validation, lidAngle: 112, distanceMM: 560)
        calibration = summary
        return summary
    }

    public func cancelCalibration() { calibrating = false; target = nil }
    public func resetCalibration() { calibration = nil }
    public func addRefinementPoint(_ point: CGPoint) {}

    // MARK: refinement

    public var canRefineCalibration: Bool { calibration != nil }

    public func beginRefinement() throws {
        guard calibration != nil else { throw RefinementError.nothingToRefine }
        guard !refining else { return }
        refining = true
        refineBias = Vec2(46, -28)
        pendingIDs = []; refineUndo = []; refineAdded = 0; sweepStarts = [:]
    }

    private func degrees(_ points: Double) -> Double {
        atan(points * screen.sizeMM.x / screen.sizePoints.x / 560) * 180 / .pi
    }

    public func refit() async throws -> RefinementResult {
        guard refining, var summary = calibration else { throw RefinementError.nothingToRefine }
        try? await Task.sleep(nanoseconds: 400_000_000)
        pendingIDs = pendingIDs.filter { (progress[$0] ?? 0) >= 0.5 }
        guard !pendingIDs.isEmpty else { throw CalibrationError.notEnoughData }
        let id = pendingIDs.removeLast()
        pendingIDs = []
        progress[id] = nil
        refineUndo.append((refineBias, calibration))
        let before = degrees(simd_length(refineBias))
        refineBias *= 0.55
        let after = degrees(simd_length(refineBias))
        refineAdded += 1
        summary.accuracyDegrees = max(0.5, summary.accuracyDegrees * 0.85)
        summary.accuracyMM = summary.accuracyDegrees * .pi / 180 * 560
        summary.fitTargetCount += 1
        calibration = summary
        return RefinementResult(summary: summary, addedPointCount: refineAdded,
                                lastPointErrorBeforeDegrees: before, lastPointErrorAfterDegrees: after)
    }

    public func undoLastRefinementPoint() async throws -> RefinementResult {
        guard refining, let last = refineUndo.popLast(), let restored = last.summary else { throw RefinementError.nothingToRefine }
        refineBias = last.bias
        refineAdded -= 1
        calibration = restored
        return RefinementResult(summary: restored, addedPointCount: refineAdded,
                                lastPointErrorBeforeDegrees: nil, lastPointErrorAfterDegrees: nil)
    }

    public func endRefinement() { refining = false; target = nil }

}
