import Foundation
import SightlineKit

/// Progress of one head-sweep dot as "turn and hold": the user keeps looking at the dot and turns the head to
/// each side and up and down, pausing briefly each way. A direction counts once the head has stayed far enough
/// from the pose it had when the dot appeared, and slow enough, for `holdTime`.
///
/// Why: a fast, wide sweep gives the personal model almost no frames with the head held still at a different
/// angle (see tools/notes/head-motion-ledger.md), and slow frames are far cleaner than fast ones.
/// Pure logic, fed one frame at a time; not thread-safe.
struct HeadHoldTracker {
    struct Config {
        /// Head turn needed, degrees from the start pose. The user is asked for about 15°.
        var yawThreshold = 10.0
        /// Nodding while keeping the eyes on a dot is less comfortable than turning, and looking up from a
        /// lowered head soon brings the eyelid over the iris, so pitch asks a little less.
        var pitchThreshold = 8.0
        /// Once holding, the hold survives the offset sagging this much below the threshold (pose jitter).
        var hysteresis = 2.0
        /// Head speed (deg/s) under which the head counts as held.
        var maxHoldSpeed = 25.0
        /// How long a hold must last, seconds.
        var holdTime = 0.5
        /// A hold survives non-qualifying frames for this long (one noisy speed or pose estimate).
        var gapTolerance = 0.15
        /// Offsets below this give no progress at all, so jitter and small wiggles do not look like reaching.
        var reachFloor = 3.0
        /// Frames averaged for the start pose.
        var startFrames = 5
    }

    private struct DirectionState {
        var maxReach = 0.0
        var bestHold = 0.0
        var holdStart: TimeInterval?
        var lastQualifying: TimeInterval?
        var done = false
    }

    var config = Config()
    private var startSamples: [(yaw: Double, pitch: Double)] = []
    private var start: (yaw: Double, pitch: Double)?
    private var directions: [HeadTurnDirection: DirectionState] = [:]
    private(set) var guidance = HeadSweepGuidance()

    init(config: Config = Config()) { self.config = config }

    private func threshold(_ d: HeadTurnDirection) -> Double {
        d == .left || d == .right ? config.yawThreshold : config.pitchThreshold
    }

    /// One frame. `yaw`/`pitch` in degrees (yaw + = turned to the user's right, pitch + = chin up, as
    /// `FaceObservation.headYawPitchRoll`), `speed` the head's angular speed in deg/s, `time` in seconds.
    mutating func update(yaw: Double, pitch: Double, speed: Double, time: TimeInterval) {
        guard let start else {
            startSamples.append((yaw, pitch))
            if startSamples.count >= config.startFrames {
                let n = Double(startSamples.count)
                self.start = (startSamples.map(\.yaw).reduce(0, +) / n, startSamples.map(\.pitch).reduce(0, +) / n)
            }
            return
        }
        let dYaw = yaw - start.yaw, dPitch = pitch - start.pitch
        var current: (direction: HeadTurnDirection, ratio: Double)?
        var holding: (direction: HeadTurnDirection, fraction: Double)?
        for d in HeadTurnDirection.allCases {
            let offset: Double
            switch d {
            case .left: offset = -dYaw
            case .right: offset = dYaw
            case .up: offset = dPitch
            case .down: offset = -dPitch
            }
            var s = directions[d] ?? DirectionState()
            let limit = threshold(d)
            s.maxReach = max(s.maxReach, offset)
            let beyond = offset >= limit - (s.holdStart != nil ? config.hysteresis : 0)
            if beyond, offset / limit > (current?.ratio ?? 0) { current = (d, offset / limit) }
            if beyond && speed < config.maxHoldSpeed {
                let began = s.holdStart ?? time
                s.holdStart = began
                s.lastQualifying = time
                s.bestHold = max(s.bestHold, time - began)
                if s.bestHold >= config.holdTime { s.done = true }
            } else if let last = s.lastQualifying, time - last > config.gapTolerance {
                s.holdStart = nil
                s.lastQualifying = nil
            }
            if let began = s.holdStart, s.lastQualifying == time {
                let fraction = min(1, (time - began) / config.holdTime)
                if fraction >= (holding?.fraction ?? 0) { holding = (d, fraction) }
            }
            directions[d] = s
        }
        let shown = holding?.direction ?? current?.direction
        guidance = HeadSweepGuidance(done: Set(directions.filter(\.value.done).keys), current: shown,
                                     holding: holding != nil, holdFraction: holding?.fraction ?? 0)
    }

    /// 0…1. Each direction is a quarter: up to 35 % of it for reaching the threshold, up to 60 % for the longest
    /// hold so far, all of it once held. Built from running maxima, so it never falls; 1 only when all four are held.
    var progress: Double {
        var total = 0.0
        for d in HeadTurnDirection.allCases {
            guard let s = directions[d] else { continue }
            if s.done { total += 1; continue }
            let limit = threshold(d)
            let reach = min(1, max(0, (s.maxReach - config.reachFloor) / (limit - config.reachFloor)))
            total += 0.35 * reach + 0.6 * min(1, s.bestHold / config.holdTime)
        }
        return total / Double(HeadTurnDirection.allCases.count)
    }
}
