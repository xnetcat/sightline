import Foundation
import simd

// MARK: - One Euro filter (Casiez et al. 2012)

@inline(__always) func smoothingAlpha(cutoff: Double, dt: Double) -> Double {
    let tau = 1 / (2 * .pi * max(cutoff, 1e-6))
    return 1 / (1 + tau / dt)
}

public struct OneEuroFilter: Codable, Sendable, Equatable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double
    private var value: Double?
    private var derivative = 0.0
    private var lastTime: Double?

    public init(minCutoff: Double = 1, beta: Double = 0.01, derivativeCutoff: Double = 1) {
        self.minCutoff = minCutoff; self.beta = beta; self.derivativeCutoff = derivativeCutoff
    }

    public mutating func filter(_ x: Double, timestamp: TimeInterval) -> Double {
        guard let prev = value, let t0 = lastTime, timestamp > t0 else {
            if value == nil { value = x }
            lastTime = timestamp
            return value!
        }
        let dt = timestamp - t0
        let dx = (x - prev) / dt
        derivative += smoothingAlpha(cutoff: derivativeCutoff, dt: dt) * (dx - derivative)
        let a = smoothingAlpha(cutoff: minCutoff + beta * abs(derivative), dt: dt)
        let y = prev + a * (x - prev)
        value = y; lastTime = timestamp
        return y
    }

    public mutating func reset() { value = nil; derivative = 0; lastTime = nil }
}

public struct OneEuroFilter2D: Codable, Sendable, Equatable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double
    private var value: Vec2?
    private var derivative = Vec2.zero
    private var lastTime: Double?

    public init(minCutoff: Double = 1, beta: Double = 0.01, derivativeCutoff: Double = 1) {
        self.minCutoff = minCutoff; self.beta = beta; self.derivativeCutoff = derivativeCutoff
    }

    public mutating func filter(_ x: Vec2, timestamp: TimeInterval) -> Vec2 {
        guard let prev = value, let t0 = lastTime, timestamp > t0 else {
            if value == nil { value = x }
            lastTime = timestamp
            return value!
        }
        let dt = timestamp - t0
        let dx = (x - prev) / dt
        derivative += smoothingAlpha(cutoff: derivativeCutoff, dt: dt) * (dx - derivative)
        let a = smoothingAlpha(cutoff: minCutoff + beta * simd_length(derivative), dt: dt)
        let y = prev + a * (x - prev)
        value = y; lastTime = timestamp
        return y
    }

    public mutating func reset() { value = nil; derivative = .zero; lastTime = nil }
}

// MARK: - Saccade-aware gaze filter

/// Smooths the on-screen gaze point for a 30 Hz, ~1° RMS tracker.
///
/// * Fixation: adaptive low-pass (One-Euro style, speed measured in °/s) whose gain never drops below
///   1/(frames since the fixation started), i.e. a running mean right after a saccade, a strong low-pass later.
/// * Saccade: a frame whose angular velocity relative to the current fixation exceeds the threshold is held as a
///   candidate (the output does not move). If the next frame agrees with it the filter jumps there (one frame of
///   latency); if the next frame is back at the fixation it was a single-frame outlier and is discarded.
///   Steady-state frames are never delayed.
/// * Blinks: the output is held while the eyes are closed and for `reopenHoldFrames` frames after.
public struct GazeFilter: Sendable {
    public struct Configuration: Codable, Sendable, Equatable {
        /// 0 = responsive (min cutoff 2.5 Hz) … 1 = very smooth (0.1 Hz).
        public var smoothing = 0.6
        /// Saccade threshold, degrees of visual angle per second.
        public var saccadeVelocityDegPerSec = 100.0
        /// The threshold is raised to this many times the measured fixation noise (per axis) so noisy users do
        /// not trigger false saccades.
        public var noiseMultiplier = 3.5
        public var reopenHoldFrames = 2
        /// Frames (incl. the first) before a new fixation is reported as one.
        public var minFixationFrames = 3
        public init() {}
    }

    public var configuration: Configuration
    public let screen: ScreenGeometry

    private var center: Vec2?            // mm
    private var centerVelocity = Vec2.zero // mm/s
    private var framesInFixation = 0
    private var fixationStart = 0.0
    private var lastTime: Double?
    private var pending: [Vec2] = []
    private var pendingStart = 0.0
    private var noiseVar = 1.0           // per-axis deg², fixation noise estimate
    private var holdFrames = 0
    private var lastRaw: Vec2?

    public init(screen: ScreenGeometry, configuration: Configuration = .init()) {
        self.screen = screen
        self.configuration = configuration
    }

    public var minCutoff: Double { 2.5 * pow(0.04, max(0, min(1, configuration.smoothing))) }
    /// Hz of extra cutoff per °/s of gaze speed.
    public var beta: Double { 0.02 * (1 - max(0, min(1, configuration.smoothing))) + 0.004 }
    /// Current fixation noise estimate, degrees RMS per axis.
    public var noiseDegrees: Double { noiseVar.squareRoot() }

    public mutating func reset() {
        let c = configuration, s = screen
        self = GazeFilter(screen: s, configuration: c)
    }

    /// - Parameters:
    ///   - rawMM: unfiltered estimate in screen mm (nil when there is none, e.g. no face; the output is held).
    ///   - viewingDistanceMM: eye-to-screen distance, converts mm to degrees.
    /// - Returns: nil until the first valid estimate.
    public mutating func update(timestamp: TimeInterval, rawMM: Vec2?, eyesClosed: Bool = false, confidence: Double = 1,
                                viewingDistanceMM: Double = 600) -> GazeSample? {
        let dt = lastTime.map { max(1.0 / 240, min(0.2, timestamp - $0)) } ?? (1.0 / 30)
        lastTime = timestamp
        let degPerMM = 180 / .pi / max(viewingDistanceMM, 100)
        if let r = rawMM { lastRaw = r }

        if eyesClosed {
            holdFrames = configuration.reopenHoldFrames
            pending.removeAll()
            return output(timestamp, confidence)
        }
        guard let x = rawMM else { pending.removeAll(); return output(timestamp, confidence) }
        if holdFrames > 0 {
            holdFrames -= 1
            return output(timestamp, confidence)
        }
        guard let c = center else {
            center = x; framesInFixation = 1; fixationStart = timestamp
            return output(timestamp, confidence)
        }

        let threshold = max(configuration.saccadeVelocityDegPerSec, configuration.noiseMultiplier * noiseDegrees / dt) // °/s
        let velocity = simd_distance(x, c) * degPerMM / dt

        if pending.isEmpty {
            if velocity > threshold {
                pending = [x]; pendingStart = timestamp
            } else {
                track(x, dt: dt, degPerMM: degPerMM)
            }
        } else {
            let candidate = pending.reduce(Vec2.zero, +) / Double(pending.count)
            let fromCandidate = simd_distance(x, candidate) * degPerMM / dt
            if velocity <= threshold {
                // Back at the fixation: the candidate was a single-frame outlier.
                pending.removeAll()
                track(x, dt: dt, degPerMM: degPerMM)
            } else if fromCandidate <= threshold {
                // Two consecutive frames agree on a new location: saccade confirmed, jump.
                pending.append(x)
                center = pending.reduce(Vec2.zero, +) / Double(pending.count)
                centerVelocity = .zero
                framesInFixation = pending.count
                fixationStart = pendingStart
                pending.removeAll()
            } else {
                // Still in flight.
                pending = [x]; pendingStart = timestamp
            }
        }
        return output(timestamp, confidence)
    }

    private mutating func track(_ x: Vec2, dt: Double, degPerMM: Double) {
        guard var c = center else { return }
        if framesInFixation >= 5 {
            let dev = (x - c) * degPerMM
            noiseVar += 0.03 * (simd_length_squared(dev) / 2 - noiseVar)
            noiseVar = max(0.05 * 0.05, min(9, noiseVar))
        }
        let rawVelocity = (x - c) / dt
        centerVelocity += smoothingAlpha(cutoff: 1, dt: dt) * (rawVelocity - centerVelocity)
        let speedDeg = simd_length(centerVelocity) * degPerMM
        let a = max(smoothingAlpha(cutoff: minCutoff + beta * speedDeg, dt: dt), 1 / Double(framesInFixation + 1))
        c += a * (x - c)
        center = c
        framesInFixation += 1
    }

    private func output(_ t: TimeInterval, _ confidence: Double) -> GazeSample? {
        guard let c = center else { return nil }
        let fixating = pending.isEmpty && framesInFixation >= configuration.minFixationFrames
        let raw = lastRaw ?? c
        return GazeSample(timestamp: t, point: screen.points(fromMM: c), rawPoint: screen.points(fromMM: raw), pointMM: c,
                          confidence: confidence, isFixation: fixating,
                          fixationDuration: fixating ? max(0, t - fixationStart) : 0,
                          onScreen: screen.contains(mm: c))
    }
}
