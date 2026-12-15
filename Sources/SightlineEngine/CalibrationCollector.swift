import Foundation
import SightlineCore
import SightlineKit
import SightlineTypes
import simd

/// One accepted frame gathered while the user looked at a calibration dot.
struct CollectedSample {
    var observation: FaceObservation
    /// Dot position at the moment the frame was captured, display points.
    var targetPoint: Vec2
    var targetID: Int
    var kind: CalibrationTarget.Kind
}

extension CalibrationDotKind {
    init(_ kind: CalibrationTarget.Kind) {
        switch kind {
        case .fit: self = .fit
        case .headSweep: self = .headSweep
        case .validation: self = .validation
        }
    }
}

/// Decides which camera frames are good enough to learn from and tracks per-dot progress.
/// Not thread-safe; the engine calls it under its state lock.
struct CalibrationCollector {
    struct Requirements {
        /// Accepted frames needed to complete a fixation or validation dot (20 frames ≈ 0.7 s).
        var fixationFrames = 20
        /// Frames after a dot first appears that are ignored while the eye lands on it.
        var landingTime: TimeInterval = 0.25
        /// A frame counts as steady when recent gaze estimates stay within this many degrees.
        var steadyDegrees = 2.5
        var steadyWindow = 5
        /// A head-sweep dot keeps at most three times this many accepted frames.
        var sweepFrames = 90
        /// Head-sweep progress: turn-and-hold thresholds (see `HeadHoldTracker`).
        var sweepHold = HeadHoldTracker.Config()
        /// Head turning faster than this (deg/s) blurs the eyes; skip those frames.
        var sweepMaxHeadSpeed = 70.0
        /// If a dot has gathered almost nothing after this long, the steadiness checks are too
        /// strict for this user or lighting: accept any eyes-open frame rather than stall.
        var relaxAfter: TimeInterval = 2.5
    }

    private struct TargetState {
        var kind: CalibrationTarget.Kind
        var firstSeen: TimeInterval
        var accepted = 0
        /// Head-sweep dots only: which directions have been turned to and held.
        var holds: HeadHoldTracker?
        var firstAccepted: TimeInterval?
        var lastAccepted: TimeInterval?
    }

    var requirements = Requirements()
    private(set) var samples: [CollectedSample] = []
    /// Every frame offered while a dot was up, kept or not (for the session file).
    private(set) var frames: [CalibrationSession.Frame] = []
    /// Dots in order of appearance (for the session file).
    private(set) var shownTargets: [CalibrationSession.Target] = []
    private var targets: [Int: TargetState] = [:]
    /// Recent dot positions, so a frame captured a few tens of milliseconds ago is paired with
    /// where the dot was at that moment (matters for moving dots).
    private var history: [(time: TimeInterval, target: CalibrationTarget?)] = []
    private var recentAngles: [GazeAngles] = []
    private var lastEyesClosed: TimeInterval = -.infinity

    var isEmpty: Bool { samples.isEmpty }

    mutating func reset() {
        samples = []
        frames = []
        shownTargets = []
        targets = [:]
        history = []
        recentAngles = []
    }

    /// Forgets everything gathered for one dot (refinement undo, or a point whose fit failed), so its id can be
    /// shown again from scratch.
    mutating func removeTarget(_ id: Int) {
        samples.removeAll { $0.targetID == id }
        frames.removeAll { $0.targetID == id }
        shownTargets.removeAll { $0.id == id }
        for i in shownTargets.indices { shownTargets[i].order = i }
        targets[id] = nil
        history = history.map { $0.target?.id == id ? ($0.time, nil) : $0 }
    }

    mutating func setTarget(_ target: CalibrationTarget?, at time: TimeInterval) {
        if let target, targets[target.id] == nil {
            targets[target.id] = TargetState(kind: target.kind, firstSeen: time,
                                             holds: target.kind == .headSweep ? HeadHoldTracker(config: requirements.sweepHold) : nil)
            shownTargets.append(CalibrationSession.Target(id: target.id, point: Vec2(Double(target.point.x), Double(target.point.y)),
                                                          kind: CalibrationDotKind(target.kind), order: shownTargets.count))
            recentAngles = []
        }
        history.append((time, target))
        if history.count > 240 { history.removeFirst(history.count - 240) }
    }

    /// The dot shown at `time`, interpolating the position of a moving dot.
    func target(at time: TimeInterval) -> CalibrationTarget? {
        guard let index = history.lastIndex(where: { $0.time <= time }) else { return nil }
        guard let before = history[index].target else { return nil }
        guard index + 1 < history.count, let after = history[index + 1].target, after.id == before.id else { return before }
        let span = history[index + 1].time - history[index].time
        guard span > 1e-6 else { return before }
        let f = (time - history[index].time) / span
        var t = before
        t.point = CGPoint(x: before.point.x + (after.point.x - before.point.x) * f,
                          y: before.point.y + (after.point.y - before.point.y) * f)
        return t
    }

    /// Offers a tracked frame. `angles` is the current (pre-calibration) gaze estimate, used only
    /// to judge steadiness; `headSpeed` is the head's angular speed in degrees per second.
    /// `visionRotation` is the camera-only head rotation when `observation` carries a fused one (recorded only).
    /// `lidAngle` and `patch` (gaze patch file name and normalising rotation) are recorded only.
    /// Returns true when the frame was recorded in `frames`.
    @discardableResult
    mutating func offer(_ observation: FaceObservation, visionRotation: simd_quatd? = nil, angles: GazeAngles,
                        headSpeed: Double, headStill: Bool, lidAngle: Double? = nil,
                        patch: (file: String, normalization: [Double])? = nil) -> Bool {
        let time = observation.timestamp
        if observation.eyesClosed { lastEyesClosed = time }
        guard let target = target(at: time), var state = targets[target.id] else {
            recentAngles = []
            return false
        }
        recentAngles.append(angles)
        if recentAngles.count > requirements.steadyWindow { recentAngles.removeFirst() }
        // Head holds are judged on every frame shown for the dot (head pose is valid through blinks), from the
        // camera-only rotation relative to the pose at the dot's start. This does not decide which frames are kept.
        if state.holds != nil {
            var head = observation
            head.headRotation = visionRotation ?? observation.headRotation
            let ypr = head.headYawPitchRoll * (180 / .pi)
            state.holds?.update(yaw: ypr.x, pitch: ypr.y, speed: headSpeed, time: time)
            targets[target.id] = state
        }

        func record(_ dropReason: String?) -> Bool {
            frames.append(CalibrationSession.Frame(targetID: target.id, targetPoint: Vec2(Double(target.point.x), Double(target.point.y)),
                                                   observation: observation, visionHeadRotation: visionRotation ?? observation.headRotation,
                                                   rawAngles: angles, headSpeed: headSpeed, headStill: headStill,
                                                   kept: dropReason == nil, dropReason: dropReason, lidAngle: lidAngle,
                                                   patchFile: patch?.file, gazeNormalization: patch?.normalization))
            return true
        }

        // Eyelids distort the iris shape for a few frames around a blink.
        guard !observation.eyesClosed else { return record("eyesClosed") }
        guard time - lastEyesClosed > 0.15 else { return record("blink") }
        guard time - state.firstSeen >= requirements.landingTime else { return record("landing") }

        switch target.kind {
        case .fit, .validation:
            guard state.accepted < requirements.fixationFrames * 2 else { return record("targetFull") }
            let stalled = time - state.firstSeen > requirements.relaxAfter && state.accepted < requirements.fixationFrames / 2
            guard stalled || (headStill && isSteady) else { return record(headStill ? "gazeUnsteady" : "headMoving") }
        case .headSweep:
            guard headSpeed < requirements.sweepMaxHeadSpeed else { return record("headTooFast") }
            // Four turn-and-hold directions take 10–20 s; the cap must outlast them, or the later holds
            // (usually up and down, which matter most) would be thrown away.
            guard state.accepted < requirements.sweepFrames * 7 else { return record("targetFull") }
        }
        state.accepted += 1
        state.firstAccepted = state.firstAccepted ?? time
        state.lastAccepted = time
        targets[target.id] = state
        samples.append(CollectedSample(observation: observation, targetPoint: Vec2(Double(target.point.x), Double(target.point.y)),
                                       targetID: target.id, kind: target.kind))
        return record(nil)
    }

    /// The eye is resting on one spot: every recent estimate lies close to their median.
    private var isSteady: Bool {
        guard recentAngles.count >= min(3, requirements.steadyWindow) else { return false }
        let pitches = recentAngles.map(\.pitch).sorted(), yaws = recentAngles.map(\.yaw).sorted()
        let median = GazeAngles(pitch: pitches[pitches.count / 2], yaw: yaws[yaws.count / 2])
        let limit = requirements.steadyDegrees * .pi / 180
        return recentAngles.allSatisfy { $0.angle(to: median) < limit }
    }

    func progress(for id: Int) -> Double {
        guard let state = targets[id] else { return 0 }
        switch state.kind {
        case .fit, .validation:
            return min(1, Double(state.accepted) / Double(requirements.fixationFrames))
        case .headSweep:
            // "Holds achieved": rises as each direction is reached and then held, 1 once all four are held.
            return state.holds?.progress ?? 0
        }
    }

    /// Turn-and-hold state of a head-sweep dot; nil for other dots or unknown ids.
    func headSweepGuidance(for id: Int) -> HeadSweepGuidance? {
        targets[id]?.holds?.guidance
    }

    /// Ids of targets of the given kinds that gathered at least `minimum` frames.
    func completedTargets(kinds: Set<CalibrationTarget.Kind>, minimum: Int) -> [Int] {
        targets.filter { kinds.contains($0.value.kind) && $0.value.accepted >= minimum }.map(\.key).sorted()
    }
}
