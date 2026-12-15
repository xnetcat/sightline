import AppKit
import SwiftUI
import SightlineIntegrations
import SightlineKit
import SightlineTypes
import SightlineUI

// Offscreen rendering of every state with fixed snapshots. No windows, no camera, no hotkeys.

@MainActor
private enum Fixture {
    static func model(_ snap: EngineSnapshot, failure: String? = nil, introDismissed: Bool = true, cameraAllowed: Bool = true) -> AppModel {
        let defaults = UserDefaults(suiteName: "sightline.render")!
        defaults.removePersistentDomain(forName: "sightline.render")
        let prefs = AppPreferences(defaults: defaults)
        prefs.introDismissed = introDismissed
        let m = AppModel(bundle: EngineBundle(engine: MockEngine(), isMock: true, failure: failure, logURL: nil), prefs: prefs, fixture: true)
        m.introDismissed = introDismissed
        m.setFixture(snap)
        m.setCameraAuthorizedForRender(cameraAllowed)
        return m
    }

    static func calibration(degrees: Double = 0.84) -> CalibrationSummary {
        CalibrationSummary(date: Date().addingTimeInterval(-3600 * 3), accuracyDegrees: degrees, accuracyMM: degrees / 57.3 * 560,
                           precisionDegrees: 0.31, fitTargetCount: 13, sampleCount: 312, validation: [], lidAngle: 112, distanceMM: 560)
    }

    static func snapshot(_ status: TrackingStatus, calibrated: Bool = true, warnings: Set<TrackingWarning> = [],
                         gaze: Bool = true, fixating: Bool = false, landmarks: Bool = false) -> EngineSnapshot {
        var s = EngineSnapshot()
        s.status = status
        s.warnings = warnings
        guard status == .tracking || status == .eyesClosed || status == .searching else { s.calibration = calibrated ? calibration() : nil; return s }
        s.fps = 30; s.latencyMs = 24
        s.calibration = calibrated ? calibration() : nil
        s.headphones = .connected(fused: true)
        s.lidAngle = 112
        s.brightness = 0.5
        if status == .searching { s.headphones = .disconnected; return s }
        s.faceBox = CGRect(x: 0.36, y: 0.2, width: 0.28, height: 0.48)
        s.irisCenters = [CGPoint(x: 0.56, y: 0.38), CGPoint(x: 0.44, y: 0.38)]
        s.distanceMM = 574
        s.headYawPitchRoll = SIMD3(4, -3, 1)
        if landmarks {
            for i in 0..<240 {
                let a = Double(i) / 240 * 2 * .pi, r = 0.5 + 0.5 * Double((i * 7) % 5) / 5
                s.landmarks.append(CGPoint(x: 0.5 + 0.12 * r * cos(a), y: 0.44 + 0.21 * r * sin(a)))
            }
        }
        if gaze {
            let size = BuiltInDisplay.geometry.sizePoints
            let p = Vec2(size.x * 0.62, size.y * 0.41)
            s.gaze = GazeSample(timestamp: 0, point: p, rawPoint: p + Vec2(26, -14), pointMM: .zero,
                                confidence: status == .tracking ? 0.9 : 0.2, isFixation: fixating,
                                fixationDuration: fixating ? 0.8 : 0, onScreen: true)
        }
        return s
    }

    static func session() -> RecordedSession {
        let size = BuiltInDisplay.geometry.sizePoints
        var samples: [RecordedSample] = []
        let spots = [(0.25, 0.3), (0.62, 0.4), (0.5, 0.75), (0.8, 0.2)]
        var t = 0.0
        for (n, c) in spots.enumerated() {
            for i in 0..<(60 + n * 25) {
                let x = size.x * c.0 + Double((i * 37) % 41 - 20) * 2.2, y = size.y * c.1 + Double((i * 53) % 37 - 18) * 2.0
                samples.append(RecordedSample(t: t, x: x, y: y, rawX: x, rawY: y, confidence: 0.9, fixation: true))
                t += 1.0 / 30
            }
            t += 0.3
        }
        return RecordedSession(samples: samples, screenWidth: size.x, screenHeight: size.y)
    }
}

@MainActor
private func write<V: View>(_ dir: String, _ name: String, _ view: V, width: CGFloat) {
    let content = view.frame(width: width).fixedSize(horizontal: false, vertical: true)
    let r = ImageRenderer(content: content)
    r.scale = 2
    guard let cg = r.cgImage else { print("failed: \(name)"); return }
    try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    print("wrote \(dir)/\(name).png (\(cg.width)x\(cg.height))")
}

/// The window content without the scroll view, so the whole page is visible in one image.
private struct WindowPage: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            HeaderBar(model: model, live: model.live)
            Group {
                if model.showIntro { IntroView(model: model, live: model.live) } else { DashboardView(model: model, live: model.live) }
            }
            .padding(SLSpace.lg)
        }
        .background(SLColor.ink)
        .preferredColorScheme(.dark)
    }
}

@MainActor
func renderAll(to dir: String) {
    _ = NSApplication.shared
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    func page(_ name: String, _ m: AppModel) { write(dir, name, WindowPage(model: m), width: 960) }

    // First run
    page("01-intro-first-run", Fixture.model(Fixture.snapshot(.stopped, calibrated: false), introDismissed: false, cameraAllowed: false))
    page("02-intro-camera-allowed", Fixture.model(Fixture.snapshot(.tracking, calibrated: false), introDismissed: false))

    // Dashboard states
    page("10-stopped", Fixture.model(Fixture.snapshot(.stopped)))
    page("11-needs-camera-permission", Fixture.model(Fixture.snapshot(.needsCameraPermission, calibrated: false), cameraAllowed: false))
    page("12-camera-unavailable", Fixture.model(Fixture.snapshot(.cameraUnavailable)))
    page("13-engine-failed", Fixture.model(Fixture.snapshot(.stopped, calibrated: false),
                                           failure: "Face models not found. Expected face_landmarks.onnx in the Models folder next to the app."))
    page("14-searching", Fixture.model(Fixture.snapshot(.searching)))
    page("15-tracking-uncalibrated", Fixture.model(Fixture.snapshot(.tracking, calibrated: false, warnings: [.lowLight, .tooClose], landmarks: true)))
    let calibrated = Fixture.model(Fixture.snapshot(.tracking, fixating: true, landmarks: true))
    calibrated.overlayStyle = .ring
    calibrated.cursorMode = .teleportOnHotkey
    calibrated.streamEnabled = false
    calibrated.setHotKeyRegisteredForRender(true)
    page("16-tracking-calibrated", calibrated)
    page("17-eyes-closed", Fixture.model(Fixture.snapshot(.eyesClosed)))
    page("18-lid-moved-warnings", Fixture.model(Fixture.snapshot(.tracking, warnings: [.lidMoved, .offCenter, .headTurned])))

    // Features switched on
    let busy = Fixture.model(Fixture.snapshot(.tracking, fixating: true))
    busy.overlayStyle = .spotlight
    busy.cursorMode = .assistOnMouseMove
    busy.setStreamStateForRender(clients: 2, origin: .any)
    busy.setRecordingStateForRender()
    busy.confirmingReset = true
    page("19-features-on", busy)

    // The port is taken: the switch stays on, the message says what to do.
    let portTaken = Fixture.model(Fixture.snapshot(.tracking))
    portTaken.setStreamFailedForRender(port: 7878)
    page("21-stream-port-taken", portTaken)

    // Window-sized view (what a 960 x 680 window shows before scrolling)
    let m = Fixture.model(Fixture.snapshot(.tracking, fixating: true))
    write(dir, "20-window-960x680", WindowPage(model: m).frame(height: 680, alignment: .top).clipped(), width: 960)

    // Sheets
    let engine = MockEngine()
    func geometry(_ name: String, _ configure: (GeometryModel) -> Void) {
        let g = GeometryModel(engine: engine, trackingOn: true)
        configure(g)
        write(dir, name, CameraGeometrySheet(model: g, onClose: {}), width: 540)
    }
    geometry("30-geometry-idle") { _ in }
    geometry("31-geometry-measuring") { $0.phase = .measuring(LidSweepStatus(lidAngle: 113.4, angleSpan: 9.2, requiredSpan: 10, sampleCount: 140, faceVisible: true, headSteady: true, isSufficient: false, issue: .needsMorePasses, passCount: 1, rejectedCount: 12, estimateDegrees: 73.4, estimateUncertaintyDegrees: 6.2)) }
    geometry("32-geometry-ready") { $0.phase = .measuring(LidSweepStatus(lidAngle: 105.0, angleSpan: 19.6, requiredSpan: 10, sampleCount: 560, faceVisible: true, headSteady: true, isSufficient: true, passCount: 4, rejectedCount: 31, estimateDegrees: 71.3, estimateUncertaintyDegrees: 0.8)) }
    geometry("33-geometry-done") { $0.fov = CameraFOV(horizontalDegrees: 71.3, source: .measured); $0.phase = .done($0.fov) }
    geometry("34-geometry-failed") { $0.phase = .failed }

    // AirPods panel in the Settings card
    func airPods(_ name: String, headphones: HeadphoneState, diag: HeadphoneDiagnostics?, enabled: Bool = true) {
        var snap = Fixture.snapshot(.tracking)
        snap.headphones = headphones
        snap.headphoneDiagnostics = diag
        let m = Fixture.model(snap)
        m.useAirPods = enabled
        if diag != nil {
            // Two head turns in the last six seconds; the camera follows a little later and noisier.
            m.live.airPodsTrace = (0..<60).map { i in
                let t = Double(i) / 10
                let g = 3 + 46 * pow(max(0, sin(t * 1.15 + 0.3)), 2)
                let c = 3 + 40 * pow(max(0, sin(t * 1.15 + 0.18)), 2) + Double((i * 37) % 7) - 3
                return AirPodsTracePoint(time: t, gyro: g, camera: max(0, c))
            }
        }
        write(dir, name, SettingsCard(model: m, live: m.live), width: 508)
    }
    airPods("50-airpods-in-use", headphones: .connected(fused: true),
            diag: HeadphoneDiagnostics(sampleRateHz: 50, secondsSinceLastSample: 0.01, gyroSpeedDegPerSec: 38, cameraSpeedDegPerSec: 34, aligned: true, lagMs: 120))
    airPods("51-airpods-lining-up", headphones: .connected(fused: false),
            diag: HeadphoneDiagnostics(sampleRateHz: 50, secondsSinceLastSample: 0.01, gyroSpeedDegPerSec: 12, cameraSpeedDegPerSec: 3, aligned: false, lagMs: nil))
    airPods("52-airpods-waiting", headphones: .disconnected, diag: nil)
    airPods("53-airpods-no-access", headphones: .permissionDenied, diag: nil)
    airPods("54-airpods-off", headphones: .disconnected, diag: nil, enabled: false)

    // Refine screen
    let screen = BuiltInDisplay.geometry
    let size = CGSize(width: screen.sizePoints.x, height: screen.sizePoints.y)
    let mmPerPoint = screen.sizeMM.x / screen.sizePoints.x
    func refine(_ name: String, dot: CGPoint, configure: (inout RefineState) -> Void) {
        var st = RefineState(dot: dot, mmPerPoint: mmPerPoint)
        st.accuracyDegrees = 1.42
        st.gaze = CGPoint(x: dot.x + 96, y: dot.y - 58)
        st.message = "Look at the dot. If the ring is not on it, fix this spot. Click anywhere to try another place."
        configure(&st)
        write(dir, name, RefineStageView(state: st, screenSize: size), width: size.width)
    }
    refine("60-refine-idle", dot: CGPoint(x: size.width * 0.3, y: size.height * 0.4)) { _ in }
    refine("69-refine-after-fit-leadin", dot: CGPoint(x: size.width * 0.5, y: size.height * 0.5)) {
        $0.showLeadIn = true
    }
    refine("70-refine-after-fit-leadin-dot-low", dot: CGPoint(x: size.width * 0.5, y: size.height - 80)) {
        $0.showLeadIn = true
    }
    let refinedSummary = CalibrationSummary(
        date: Date(), accuracyDegrees: 1.18, accuracyMM: 9.4, precisionDegrees: 0.31, fitTargetCount: 13, sampleCount: 4200,
        validation: [(0.15, 0.40, 14.0, -9.0), (0.85, 0.60, -12.0, 11.0), (0.40, 0.15, 8.0, 15.0), (0.60, 0.85, -9.0, -12.0),
                     (0.38, 0.62, 5.0, -4.0), (0.62, 0.38, -6.0, 7.0)].map {
            CalibrationTargetResult(target: CGPoint(x: size.width * $0.0, y: size.height * $0.1),
                                    prediction: CGPoint(x: size.width * $0.0 + $0.2, y: size.height * $0.1 + $0.3),
                                    errorDegrees: 1.1, errorMM: 9)
        }, lidAngle: 108, distanceMM: 560)
    write(dir, "71-results-after-refine",
          ResultsView(summary: refinedSummary, screenSize: size, onDone: {}, refinedAlready: true, onRefine: {}, onRecalibrate: {})
              .frame(width: size.width, height: size.height).background(SLColor.ink),
          width: size.width)
    refine("61-refine-collecting", dot: CGPoint(x: size.width * 0.3, y: size.height * 0.4)) {
        $0.phase = .collecting; $0.progress = 0.58; $0.message = "Keep looking at the dot. Space finishes early."
    }
    refine("62-refine-head-sweep", dot: CGPoint(x: size.width * 0.7, y: size.height * 0.5)) {
        $0.phase = .collecting; $0.kind = .headSweep; $0.progress = 0.35
        $0.message = DotStageView.headSweepText + " Space finishes early."
        $0.sweep = HeadSweepGuidance(done: [.left], current: .up, holding: true, holdFraction: 0.45)
    }
    refine("63-refine-after-fix", dot: CGPoint(x: size.width * 0.3, y: size.height * 0.4)) {
        $0.gaze = CGPoint(x: size.width * 0.3 + 14, y: size.height * 0.4 - 9)
        $0.addedCount = 2; $0.accuracyDegrees = 1.18; $0.lastBefore = 3.1; $0.lastAfter = 0.9
        $0.message = "Look at the dot again. If the ring is still off, fix this spot again or click somewhere else."
    }
    refine("64-refine-dot-near-bottom", dot: CGPoint(x: size.width * 0.5, y: size.height - 80)) {
        $0.gaze = CGPoint(x: size.width * 0.5 + 60, y: size.height - 110); $0.addedCount = 1
    }
    refine("65-refine-error", dot: CGPoint(x: size.width * 0.8, y: size.height * 0.2)) {
        $0.gaze = nil
        $0.message = "Sightline could not see your eyes at this spot. Keep your face in view and try again."
        $0.messageIsError = true
    }

    // Head-sweep dot (turn and hold): no direction held yet, two held while a third fills, all four held.
    func sweepDot(_ name: String, point: CGPoint, progress: Double, _ guidance: HeadSweepGuidance) {
        let st = DotStageState(kind: .headSweep, point: point, progress: progress, sweep: guidance)
        write(dir, name, DotStageView(state: st, screenSize: size, headTime: 0.9), width: size.width)
    }
    sweepDot("66-sweep-dot-none", point: CGPoint(x: size.width * 0.5, y: size.height * 0.5), progress: 0.04, HeadSweepGuidance())
    sweepDot("67-sweep-dot-two", point: CGPoint(x: size.width * 0.15, y: size.height * 0.15), progress: 0.62,
             HeadSweepGuidance(done: [.left, .up], current: .right, holding: true, holdFraction: 0.55))
    sweepDot("68-sweep-dot-all", point: CGPoint(x: size.width * 0.85, y: size.height * 0.85), progress: 1,
             HeadSweepGuidance(done: Set(HeadTurnDirection.allCases)))

    let session = Fixture.session()
    let result = RecordingResult(session: session, heatmap: session.heatmapImage(size: CGSize(width: 960, height: 960 * session.screenHeight / session.screenWidth)))
    write(dir, "40-recording-sheet", RecordingSheet(result: result, onExport: { _ in }, onDone: {}), width: 640)
}
