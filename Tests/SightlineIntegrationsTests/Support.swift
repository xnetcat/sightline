import AVFoundation
import CoreGraphics
import SightlineKit
import SightlineTypes
@testable import SightlineIntegrations

/// Engine with no timers: tests push snapshots by hand.
@MainActor
final class FakeEngine: GazeEngine {
    var snapshot = EngineSnapshot()
    var settings = EngineSettings()
    var screen = ScreenGeometry.macBookPro14
    var captureSession: AVCaptureSession? { nil }
    var refinements: [CGPoint] = []
    private var observers: [UUID: @MainActor (EngineSnapshot) -> Void] = [:]

    func addObserver(_ handler: @escaping @MainActor (EngineSnapshot) -> Void) -> ObserverToken {
        let id = UUID()
        observers[id] = handler
        return ObserverToken { }
    }
    func push(_ s: EngineSnapshot) { snapshot = s; for h in observers.values { h(s) } }
    func start() {}; func stop() {}
    func beginCalibration() {}; func setCalibrationTarget(_ target: CalibrationTarget?) {}
    func calibrationProgress(for id: Int) -> Double { 0 }
    func finishCalibration() async throws -> CalibrationSummary { throw CalibrationError.notEnoughData }
    func cancelCalibration() {}; func resetCalibration() {}
    func addRefinementPoint(_ point: CGPoint) { refinements.append(point) }
}

func gaze(at p: CGPoint, t: TimeInterval, confidence: Double = 0.9, fixation: Bool = true, onScreen: Bool = true) -> GazeSample {
    GazeSample(timestamp: t, point: Vec2(Double(p.x), Double(p.y)), rawPoint: Vec2(Double(p.x) + 3, Double(p.y) - 2),
               pointMM: Vec2(0, 0), confidence: confidence, isFixation: fixation, fixationDuration: fixation ? 0.4 : 0, onScreen: onScreen)
}

func snapshot(_ g: GazeSample?, status: TrackingStatus = .tracking) -> EngineSnapshot {
    var s = EngineSnapshot()
    s.status = status
    s.gaze = g
    s.headYawPitchRoll = SIMD3(1, 2, 3)
    s.distanceMM = 550
    s.lidAngle = 110
    return s
}

@MainActor
final class FakePointer: PointerControlling {
    var position = CGPoint(x: 100, y: 100)
    var warps: [CGPoint] = []
    func warp(to p: CGPoint) { warps.append(p); position = p }
}

@MainActor
final class FakeMouse: MouseEventSource {
    var handler: (@MainActor (MouseEvent) -> Void)?
    var running: Bool { handler != nil }
    func start(_ handler: @escaping @MainActor (MouseEvent) -> Void) { self.handler = handler }
    func stop() { handler = nil }
    func send(_ e: MouseEvent) { handler?(e) }
}

@MainActor
final class FakeHotKeys: HotKeyRegistering {
    var registered: [HotKey] = []
    var fire: (@MainActor () -> Void)?
    var fail = false
    func register(_ hotKey: HotKey, handler: @escaping @MainActor () -> Void) -> ObserverToken? {
        if fail { return nil }
        registered.append(hotKey); fire = handler
        return ObserverToken { }
    }
}
