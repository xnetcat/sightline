import AppKit
import SwiftUI
import SightlineKit

/// What the full-screen flow does.
public enum CalibrationMode: Sendable {
    /// Fit a new personal model, then measure its accuracy.
    case full
    /// Show only the validation dots and re-measure the accuracy of the current model (no refit).
    case validationOnly
    /// Opens the refine screen directly: watch the prediction against a dot and add points until it matches.
    case refine
}

/// Drives the flow: owns the stage, the dot choreography and the engine calls.
@MainActor
final class CalibrationSession: ObservableObject {
    enum Stage { case position, dots, fitting, results(CalibrationSummary), failed(String), refine }

    @Published private(set) var stage: Stage = .position {
        didSet { onCursorHidden(isDots) }
    }
    @Published private(set) var readout: PositionReadout
    @Published private(set) var dot: DotStageState
    @Published private(set) var flow: Double = 0
    @Published private(set) var refine: RefineState

    let engine: any GazeEngine
    let screenSize: CGSize
    private(set) var mode: CalibrationMode
    var onCursorHidden: (Bool) -> Void = { _ in }
    var onFinish: (CalibrationSummary?) -> Void = { _ in }

    private var token: ObserverToken?
    private var runTask: Task<Void, Never>?
    private var skipRequested = false
    private var refinementOpen = false
    private var refineTask: Task<Void, Never>?
    private var nextRefineID = 1000
    private var fixedSpots: [CGPoint] = []
    private var spotIndex = 0
    private var gazeSmoothed: CGPoint?
    /// The calibration as it stands: the one we started from, replaced by each refit.
    private var refineSummary: CalibrationSummary?

    var isDots: Bool { if case .dots = stage { return true } else { return false } }

    init(engine: any GazeEngine, screenSize: CGSize, mode: CalibrationMode = .full) {
        self.engine = engine
        self.mode = mode
        self.screenSize = screenSize
        readout = PositionReadout(snapshot: engine.snapshot)
        dot = DotStageState(kind: .fit, point: CGPoint(x: screenSize.width / 2, y: screenSize.height / 2))
        refine = RefineState(dot: CGPoint(x: screenSize.width / 2, y: screenSize.height / 2),
                             mmPerPoint: engine.screen.sizeMM.x / max(engine.screen.sizePoints.x, 1))
        if mode == .refine { stage = .refine }
        token = engine.addObserver { [weak self] snap in
            guard let self else { return }
            switch self.stage {
            case .position: self.readout = PositionReadout(snapshot: snap)
            case .refine: self.updateRefineGaze(snap)
            default: break
            }
        }
    }

    /// Called once the window is wired up.
    func begin() {
        if case .refine = stage { enterRefine(from: engine.snapshot.calibration) }
    }

    func tearDown() {
        runTask?.cancel(); runTask = nil
        refineTask?.cancel(); refineTask = nil
        if refinementOpen { engine.setCalibrationTarget(nil); engine.endRefinement(); refinementOpen = false }
        token?.cancel(); token = nil
        onCursorHidden(false)
    }

    // MARK: user actions

    func start() {
        guard case .position = stage else { return }
        flow = 0
        stage = .dots
        engine.beginCalibration()
        runTask = Task { await self.run() }
    }

    /// Esc. Position check and dots cancel the calibration; results close with the saved result.
    func escape() {
        switch stage {
        case .refine: if refine.phase == .idle { doneRefining() } else { skipRequested = true }
        case .results(let summary): finish(summary)
        case .failed: finish(nil)
        default:
            runTask?.cancel()
            engine.cancelCalibration()
            finish(nil)
        }
    }

    /// Space skips the dot being measured. Returns whether the key was used.
    func skip() -> Bool {
        guard isDots else { return false }
        skipRequested = true
        return true
    }

    /// "Recalibrate" on the results of an accuracy check: run the full flow from the position check.
    func switchToFullCalibration() {
        mode = .full
        backToPositionCheck()
    }

    func backToPositionCheck() {
        runTask?.cancel()
        flow = 0
        stage = .position
    }

    func finish(_ summary: CalibrationSummary?) {
        onFinish(summary)
    }

    // MARK: choreography

    private func run() async {
        var rng = SystemRandomNumberGenerator()
        let size = screenSize
        let plan: [CalibrationTarget]
        switch mode {
        case .full:
            plan = CalibrationPlan.fitTargets(in: size, using: &rng)
                + CalibrationPlan.validationTargets(in: size)
                + CalibrationPlan.headSweepTargets(in: size)
        case .validationOnly:
            plan = CalibrationPlan.validationTargets(in: size)
        case .refine:
            return
        }
        var previous = plan[0].point
        for (i, target) in plan.enumerated() {
            flow = Double(i) / Double(plan.count + 1)
            guard await runDot(target, from: i == 0 ? target.point : previous) else { return }
            previous = target.point
        }
        flow = Double(plan.count) / Double(plan.count + 1)
        stage = .fitting
        do {
            let summary = try await engine.finishCalibration()
            if Task.isCancelled { return }
            flow = 1
            if mode == .full && engine.canRefineCalibration { enterRefine(from: summary, leadIn: true) }
            else { stage = .results(summary) }
        } catch {
            if Task.isCancelled { return }
            stage = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func frame() async -> Bool {
        try? await Task.sleep(nanoseconds: 16_000_000)
        return !Task.isCancelled
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Glide, settle, measure. Returns false when cancelled.
    private func runDot(_ target: CalibrationTarget, from start: CGPoint) async -> Bool {
        skipRequested = false
        dot = DotStageState(kind: target.kind, point: start, progress: 0, phase: .gliding)

        let glide = 0.45, settle = 0.35
        let t0 = now()
        while true {
            let u = min(1, (now() - t0) / glide)
            let e = u < 0.5 ? 2 * u * u : 1 - pow(-2 * u + 2, 2) / 2   // easeInOutQuad
            dot.point = CGPoint(x: start.x + (target.point.x - start.x) * e, y: start.y + (target.point.y - start.y) * e)
            if u >= 1 { break }
            guard await frame() else { return false }
        }
        dot.phase = .settling
        let t1 = now()
        while now() - t1 < settle { guard await frame() else { return false } }

        dot.phase = .collecting
        engine.setCalibrationTarget(target)
        defer { engine.setCalibrationTarget(nil); dot.showHint = false }
        var best = 0.0
        var lastGain = now()
        while true {
            guard await frame() else { return false }
            if skipRequested { skipRequested = false; return true }
            let p = engine.calibrationProgress(for: target.id)
            dot.progress = p
            if target.kind == .headSweep { dot.sweep = engine.headSweepGuidance(for: target.id) }
            if p > best + 0.001 { best = p; lastGain = now(); dot.showHint = false }
            else if now() - lastGain > 6 { dot.showHint = true }
            // No usable eye data for a long time (face out of view, eyes hidden): move on rather than
            // trap the user on one dot. Too many skipped dots end in a "not enough data" result.
            if now() - lastGain > 15 { return true }
            if p >= 1 { break }
        }
        let hold = now()
        while now() - hold < 0.15 { guard await frame() else { return false } }
        return true
    }
}

// MARK: refine

extension CalibrationSession {
    static let refineInstruction = "Look at the dot. If the ring is not on it, fix this spot. Click anywhere to try another place."
    static let headInstruction = DotStageView.headSweepText + " Space finishes early."

    /// Enters the refine screen from the results (or directly, in `.refine` mode).
    /// `leadIn` shows the short explanation when refining is the step right after the fit.
    func enterRefine(from summary: CalibrationSummary?, leadIn: Bool = false) {
        refineSummary = summary
        fixedSpots = []
        var s = RefineState(dot: refine.dot, mmPerPoint: refine.mmPerPoint)
        s.accuracyDegrees = summary?.accuracyDegrees
        s.distanceMM = summary?.distanceMM ?? 560
        s.message = Self.refineInstruction
        s.showLeadIn = leadIn
        refine = s
        gazeSmoothed = nil
        stage = .refine
        _ = openRefinement()
    }

    private func friendly(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "Something went wrong while updating the calibration. Try again."
    }

    private func refineFailed(_ error: Error) {
        refine.message = friendly(error); refine.messageIsError = true
    }

    private func openRefinement() -> Bool {
        if refinementOpen { return true }
        do { try engine.beginRefinement(); refinementOpen = true; return true }
        catch { refineFailed(error); return false }
    }

    func updateRefineGaze(_ snap: EngineSnapshot) {
        if let d = snap.distanceMM { refine.distanceMM = d }
        guard snap.status == .tracking, let g = snap.gaze, g.confidence > 0.3 else {
            gazeSmoothed = nil; refine.gaze = nil; return
        }
        let p = CGPoint(x: g.point.x, y: g.point.y)
        if let old = gazeSmoothed { gazeSmoothed = CGPoint(x: old.x + (p.x - old.x) * 0.4, y: old.y + (p.y - old.y) * 0.4) }
        else { gazeSmoothed = p }
        refine.gaze = gazeSmoothed
    }

    /// Returns whether the key was used. Only active on the refine screen.
    func handleRefineKey(_ code: UInt16, command: Bool) -> Bool {
        guard case .refine = stage else { return false }
        switch code {
        case 49: if refine.busy { skipRequested = true } else { fixSpot(.fit) }
        case 4 where !command: fixSpot(.headSweep)
        case 124, 48: nextSpot()
        case 6 where command: undoLast()
        case 36, 76: doneRefining()
        case 53: escape()
        default: return false
        }
        return true
    }

    /// Click: the dot moves there.
    func moveDot(to p: CGPoint) {
        guard !refine.busy else { return }
        let m = CalibrationPlan.edgeMargin
        refine.dot = CGPoint(x: min(max(p.x, m), screenSize.width - m),
                             y: min(max(p.y, CalibrationPlan.topKeepOut + m), screenSize.height - m))
        refine.showLeadIn = false
        refine.lastBefore = nil; refine.lastAfter = nil
        refine.message = "Look at the dot. If the ring is not on it, fix this spot."; refine.messageIsError = false
    }

    func nextSpot() {
        guard !refine.busy else { return }
        let spots = CalibrationPlan.refineSpots(in: screenSize)
        func used(_ p: CGPoint) -> Bool {
            (fixedSpots + [refine.dot]).contains { hypot($0.x - p.x, $0.y - p.y) < 90 }
        }
        var chosen: CGPoint?
        for k in 0..<spots.count {
            let p = spots[(spotIndex + k) % spots.count]
            if !used(p) { chosen = p; spotIndex = (spotIndex + k + 1) % spots.count; break }
        }
        if chosen == nil { chosen = spots[spotIndex % spots.count]; spotIndex = (spotIndex + 1) % spots.count }
        if let chosen { moveDot(to: chosen) }
    }

    func fixSpot(_ kind: CalibrationTarget.Kind) {
        guard !refine.busy else { return }
        refineTask = Task { await collectAndFit(kind) }
    }

    func undoLast() {
        guard !refine.busy, refine.addedCount > 0 else { return }
        refineTask = Task {
            refine.phase = .fitting; refine.message = "Removing the last point…"; refine.messageIsError = false
            defer { refine.phase = .idle }
            do {
                let r = try await engine.undoLastRefinementPoint()
                if Task.isCancelled { return }
                if !fixedSpots.isEmpty { fixedSpots.removeLast() }
                apply(r)
                refine.lastBefore = nil; refine.lastAfter = nil
                refine.message = "Removed the last point. The ring shows the model from before it."
            } catch {
                if !Task.isCancelled { refineFailed(error) }
            }
        }
    }

    func doneRefining() {
        guard refine.phase == .idle else { return }
        refineTask?.cancel()
        if refinementOpen { engine.endRefinement(); refinementOpen = false }
        let summary = refineSummary ?? engine.snapshot.calibration
        if mode == .refine { finish(summary) }
        else if let summary { stage = .results(summary) }
        else { finish(nil) }
    }

    private func apply(_ r: RefinementResult) {
        refineSummary = r.summary
        refine.addedCount = r.addedPointCount
        refine.accuracyDegrees = r.summary.accuracyDegrees
        refine.lastBefore = r.lastPointErrorBeforeDegrees
        refine.lastAfter = r.lastPointErrorAfterDegrees
    }

    private func refineFrame() async -> Bool {
        try? await Task.sleep(nanoseconds: 16_000_000)
        return !Task.isCancelled
    }

    /// Hides the ring, measures at the dot, refits, brings the ring back with this spot's before and after.
    private func collectAndFit(_ kind: CalibrationTarget.Kind) async {
        skipRequested = false
        refine.kind = kind; refine.progress = 0; refine.sweep = nil; refine.showLeadIn = false
        refine.lastBefore = nil; refine.lastAfter = nil
        refine.message = nil; refine.messageIsError = false
        refine.phase = .settling
        defer { refine.phase = .idle; refine.progress = 0; refine.sweep = nil }
        guard openRefinement() else { return }

        let t0 = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - t0 < 0.3 { guard await refineFrame() else { return } }

        let target = CalibrationTarget(id: nextRefineID, point: refine.dot, kind: kind)
        nextRefineID += 1
        refine.phase = .collecting
        refine.message = kind == .headSweep ? Self.headInstruction : "Keep looking at the dot. Space finishes early."
        engine.setCalibrationTarget(target)
        var best = 0.0
        var lastGain = ProcessInfo.processInfo.systemUptime
        var stalled = false
        while true {
            guard await refineFrame() else { engine.setCalibrationTarget(nil); return }
            if skipRequested { skipRequested = false; break }
            let p = engine.calibrationProgress(for: target.id)
            refine.progress = p
            if kind == .headSweep { refine.sweep = engine.headSweepGuidance(for: target.id) }
            let now = ProcessInfo.processInfo.systemUptime
            if p > best + 0.001 { best = p; lastGain = now }
            else if now - lastGain > 6 {
                refine.message = kind == .headSweep
                    ? "Turn a little further and pause until each mark fills. Space finishes early."
                    : "Not getting a clear view of your eyes. Keep your face in view and look at the dot."
            }
            if now - lastGain > 15 { stalled = true; break }
            if p >= 1 { break }
        }
        engine.setCalibrationTarget(nil)
        if stalled && best < 0.25 {
            refine.message = "Sightline could not see your eyes at this spot. Keep your face in view and try again."
            refine.messageIsError = true
            return
        }
        refine.progress = best
        refine.phase = .fitting
        refine.message = "Updating the model…"
        do {
            let r = try await engine.refit()
            if Task.isCancelled { return }
            fixedSpots.append(refine.dot)
            apply(r)
            refine.message = "Look at the dot again. If the ring is still off, fix this spot again or click somewhere else."
        } catch {
            if !Task.isCancelled { refineFailed(error) }
        }
    }
}

/// Switches on the session's stage.
struct CalibrationRootView: View {
    @ObservedObject var session: CalibrationSession

    var body: some View {
        CalibrationScreen(flow: session.flow, size: session.screenSize) {
            switch session.stage {
            case .position:
                PositionCheckView(readout: session.readout, session: session.engine.captureSession,
                                  onStart: session.start, onCancel: session.escape)
            case .dots:
                DotStageView(state: session.dot, screenSize: session.screenSize)
            case .fitting:
                FittingView()
            case .results(let summary):
                ResultsView(summary: summary, screenSize: session.screenSize,
                            onDone: { session.finish(summary) },
                            refinedAlready: session.mode == .full,
                            onRefine: session.engine.canRefineCalibration ? { session.enterRefine(from: summary) } : nil,
                            onRecalibrate: session.mode == .validationOnly ? session.switchToFullCalibration : session.backToPositionCheck)
            case .refine:
                RefineStageView(state: session.refine, screenSize: session.screenSize,
                                onMove: session.moveDot(to:), onFix: { session.fixSpot(.fit) }, onHead: { session.fixSpot(.headSweep) },
                                onNext: session.nextSpot, onUndo: session.undoLast, onDone: session.doneRefining)
            case .failed(let message):
                CalibrationErrorView(message: message, onRetry: session.backToPositionCheck, onClose: { session.finish(nil) })
            }
        }
    }
}
