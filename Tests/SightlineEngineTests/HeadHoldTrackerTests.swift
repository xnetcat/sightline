import Foundation
import Testing
@testable import SightlineEngine
import SightlineKit

/// Synthetic head-pose sequences at 30 fps for the head-sweep "turn and hold" progress.
@Suite struct HeadHoldTrackerTests {
    struct Frame { var yaw: Double; var pitch: Double; var speed: Double; var time: Double }

    /// Builds frames from a pose function; speed is the finite-difference angular speed, like the engine's.
    static func frames(duration: Double, start: Double = 0, pose: (Double) -> (Double, Double)) -> [Frame] {
        let dt = 1.0 / 30
        var out: [Frame] = []
        var prev = pose(0)
        for i in 0..<Int(duration / dt) {
            let t = Double(i) * dt
            let p = pose(t)
            let speed = i == 0 ? 0 : hypot(p.0 - prev.0, p.1 - prev.1) / dt
            out.append(Frame(yaw: p.0, pitch: p.1, speed: speed, time: start + t))
            prev = p
        }
        return out
    }

    /// Small deterministic jitter, as the camera head-pose estimate has.
    static func jitter(_ t: Double) -> Double { 0.3 * sin(t * 37) + 0.2 * sin(t * 23 + 1) }

    /// Turn to `amplitude` degrees in each of the four directions at a relaxed 20°/s, hold `hold` s, come back.
    static func turnAndHold(amplitude: Double, hold: Double) -> [Frame] {
        let move = amplitude / 20
        let leg = 2 * move + hold
        let order: [(Double, Double)] = [(-1, 0), (1, 0), (0, 1), (0, -1)]   // left, right, up, down
        let lead = 0.5
        return frames(duration: lead + leg * 4 + 0.5) { t in
            let j = jitter(t)
            guard t >= lead else { return (j, j) }
            let k = Int((t - lead) / leg)
            guard k < 4 else { return (j, j) }
            let u = t - lead - Double(k) * leg
            let a = u < move ? amplitude * u / move : (u < move + hold ? amplitude : amplitude * max(0, 1 - (u - move - hold) / move))
            return (order[k].0 * a + j, order[k].1 * a + j)
        }
    }

    static func run(_ frames: [Frame]) -> (HeadHoldTracker, [Double]) {
        var tracker = HeadHoldTracker()
        var progress: [Double] = []
        for f in frames {
            tracker.update(yaw: f.yaw, pitch: f.pitch, speed: f.speed, time: f.time)
            progress.append(tracker.progress)
        }
        return (tracker, progress)
    }

    @Test func fastWideSweepWithoutPausesDoesNotComplete() {
        // Like the recorded session: ±30° yaw then ±25° pitch, one cycle every 2 s (median speed ~60°/s).
        let sweep = Self.frames(duration: 12) { t in
            t < 6 ? (30 * sin(.pi * t) + Self.jitter(t), Self.jitter(t)) : (Self.jitter(t), 25 * sin(.pi * t) + Self.jitter(t))
        }
        let speeds = sweep.map(\.speed).sorted()
        #expect(speeds[speeds.count / 2] > 45)
        let (tracker, progress) = Self.run(sweep)
        #expect(tracker.guidance.done.isEmpty)
        #expect(progress.last! < 0.7)
    }

    @Test func turnAndHoldInFourDirectionsCompletes() {
        let (tracker, progress) = Self.run(Self.turnAndHold(amplitude: 15, hold: 0.7))
        #expect(tracker.guidance.done == Set(HeadTurnDirection.allCases))
        #expect(progress.last == 1)
    }

    @Test func partialProgressIsMonotonicAndStepsWithEachHold() {
        let frames = Self.turnAndHold(amplitude: 15, hold: 0.7)
        var tracker = HeadHoldTracker()
        var last = 0.0
        var doneCounts: [Int: Double] = [:]   // progress when each count of done directions was first reached
        for f in frames {
            tracker.update(yaw: f.yaw, pitch: f.pitch, speed: f.speed, time: f.time)
            let p = tracker.progress
            #expect(p >= last)
            last = p
            let n = tracker.guidance.done.count
            if doneCounts[n] == nil { doneCounts[n] = p }
        }
        // Every direction completes in turn, and progress is below 1 until the last one does.
        #expect(Set(doneCounts.keys) == [0, 1, 2, 3, 4])
        #expect(doneCounts[1]! >= 0.25 && doneCounts[3]! < 1)
        #expect(doneCounts[4] == 1)
    }

    @Test func holdIsReportedWhileItBuilds() {
        // Turn left and stay there: the guidance names the direction and the hold fills before it is done.
        let frames = Self.frames(duration: 2) { t in (t < 0.5 ? 0 : -min(15, (t - 0.5) * 20), 0) }
        var tracker = HeadHoldTracker()
        var sawPartialHold = false
        for f in frames {
            tracker.update(yaw: f.yaw, pitch: f.pitch, speed: f.speed, time: f.time)
            let g = tracker.guidance
            if g.holding, g.current == .left, g.holdFraction > 0.2, g.holdFraction < 1, g.done.isEmpty { sawPartialHold = true }
        }
        #expect(sawPartialHold)
        #expect(tracker.guidance.done == [.left])
    }

    @Test func smallWigglesDoNotCount() {
        // 5° in every direction, held a long time and slowly: not enough turn.
        let (tracker, progress) = Self.run(Self.turnAndHold(amplitude: 5, hold: 2))
        #expect(tracker.guidance.done.isEmpty)
        #expect(tracker.guidance.current == nil)
        #expect(progress.last! < 0.2)
    }

    @Test func offsetsAreRelativeToTheStartPose() {
        // The user starts already turned 12° right and nodding 6° down; holding there is not a turn.
        let frames = Self.frames(duration: 3) { t in (12 + Self.jitter(t), -6 + Self.jitter(t)) }
        let (tracker, _) = Self.run(frames)
        #expect(tracker.guidance.done.isEmpty)
    }
}
