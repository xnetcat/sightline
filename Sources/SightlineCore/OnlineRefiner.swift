import Foundation
import simd

/// Slow drift correction in angle space from implicit evidence ("the user is looking at P now", e.g. a click).
///
/// Correction = global bias + a smooth spatial term (3×3 Gaussian nodes over the screen). The global bias is a
/// running mean whose effective memory is the (decaying) evidence count, so it converges quickly at first and
/// then becomes stable. Spatial nodes only contribute once several clicks support them, so one odd click cannot
/// bend the map. Evidence far from the current estimate is rejected (the user was probably not looking there).
public struct OnlineRefiner: Codable, Sendable, Equatable {
    public struct Configuration: Codable, Sendable, Equatable {
        /// Clicks whose residual exceeds this (degrees) are ignored.
        public var gateDegrees = 5.0
        /// Gate used shortly after `contextChanged()` or before any evidence.
        public var widenedGateDegrees = 9.0
        /// Smallest update rate of the global bias (≈ 1 / memory in clicks).
        public var minRate = 0.08
        /// Evidence counts decay with this time constant, seconds (the bias becomes adaptable again).
        public var evidenceTimeConstant = 600.0
        /// The correction itself relaxes toward zero with this time constant, seconds.
        public var correctionTimeConstant = 3600.0
        /// After `contextChanged()`, evidence is multiplied by this and the gate is widened for `contextDuration` s.
        public var contextEvidenceFactor = 0.03
        public var contextDuration = 120.0
        /// Spatial term: node update rate, evidence needed for half strength, magnitude limit (degrees).
        public var spatialEnabled = true
        public var spatialRate = 0.3
        public var spatialHalfEvidence = 4.0
        public var spatialLimitDegrees = 3.0
        public init() {}
    }

    public var configuration: Configuration
    public var screenSizeMM: Vec2
    /// Global correction (pitch, yaw), radians.
    public private(set) var bias = Vec2.zero
    public private(set) var evidence = 0.0
    public private(set) var acceptedCount = 0
    public private(set) var rejectedCount = 0
    private var nodeCorrection: [Vec2] = Array(repeating: .zero, count: 9)
    private var nodeEvidence: [Double] = Array(repeating: 0, count: 9)
    private var lastTime: Double?
    private var contextUntil = -1e12 // finite so the state stays JSON-encodable

    public init(screenSizeMM: Vec2 = ScreenGeometry.macBookPro14.sizeMM, configuration: Configuration = .init()) {
        self.screenSizeMM = screenSizeMM
        self.configuration = configuration
    }

    /// Current correction for a gaze estimate near screen point `at` (mm, nil = global only).
    public func correction(at: Vec2?) -> GazeAngles {
        var c = bias
        if configuration.spatialEnabled, let p = at { c += spatial(at: p) }
        return GazeAngles(pitch: c.x, yaw: c.y)
    }

    public func apply(_ angles: GazeAngles, at: Vec2?) -> GazeAngles {
        let c = correction(at: at)
        return GazeAngles(pitch: angles.pitch + c.pitch, yaw: angles.yaw + c.yaw)
    }

    /// Feed one piece of evidence. `predicted` is the model output *before* this refiner, `actual` the angles from
    /// the head position to the point the user is assumed to look at (`at`, screen mm). Returns true if accepted.
    @discardableResult
    public mutating func addEvidence(predicted: GazeAngles, actual: GazeAngles, at point: Vec2, timestamp: TimeInterval) -> Bool {
        advance(to: timestamp)
        let needed = Vec2(actual.pitch - predicted.pitch, actual.yaw - predicted.yaw)
        let current = bias + (configuration.spatialEnabled ? spatial(at: point) : .zero)
        let residual = needed - current
        let wide = timestamp < contextUntil || evidence < 1
        let gate = radians(wide ? configuration.widenedGateDegrees : configuration.gateDegrees)
        guard simd_length(residual) <= gate else { rejectedCount += 1; return false }

        let rate = max(configuration.minRate, 1 / (1 + evidence))
        bias += rate * (needed - bias)
        evidence += 1
        acceptedCount += 1

        if configuration.spatialEnabled {
            let local = needed - bias - spatial(at: point)
            let w = nodeWeights(point)
            let limit = radians(configuration.spatialLimitDegrees)
            for j in 0..<9 {
                nodeCorrection[j] += configuration.spatialRate * w[j] * local
                let len = simd_length(nodeCorrection[j])
                if len > limit { nodeCorrection[j] *= limit / len }
                nodeEvidence[j] += w[j]
            }
        }
        return true
    }

    /// The camera moved relative to the user (lid angle changed): adapt quickly for a while.
    public mutating func contextChanged(at timestamp: TimeInterval) {
        advance(to: timestamp)
        evidence *= configuration.contextEvidenceFactor
        for j in 0..<9 { nodeEvidence[j] *= configuration.contextEvidenceFactor }
        contextUntil = timestamp + configuration.contextDuration
    }

    /// Time decay. Called by `addEvidence`/`contextChanged`; call it occasionally (e.g. once a second) as well.
    public mutating func advance(to timestamp: TimeInterval) {
        defer { lastTime = timestamp }
        guard let last = lastTime, timestamp > last else { return }
        let dt = timestamp - last
        let ke = exp(-dt / configuration.evidenceTimeConstant)
        let kc = exp(-dt / configuration.correctionTimeConstant)
        evidence *= ke
        bias *= kc
        for j in 0..<9 { nodeEvidence[j] *= ke; nodeCorrection[j] *= kc }
    }

    public mutating func reset() {
        let cfg = configuration, size = screenSizeMM
        self = OnlineRefiner(screenSizeMM: size, configuration: cfg)
    }

    // MARK: Spatial term

    private func nodePosition(_ j: Int) -> Vec2 {
        Vec2((Double(j % 3) + 0.5) / 3 * screenSizeMM.x, (Double(j / 3) + 0.5) / 3 * screenSizeMM.y)
    }

    private func nodeWeights(_ p: Vec2) -> [Double] {
        let sigma = screenSizeMM / 3
        return (0..<9).map { j in
            let d = (p - nodePosition(j)) / sigma
            return exp(-0.5 * simd_length_squared(d))
        }
    }

    private func spatial(at p: Vec2) -> Vec2 {
        let w = nodeWeights(p)
        let wsum = w.reduce(0, +)
        guard wsum > 1e-9 else { return .zero }
        var c = Vec2.zero
        for j in 0..<9 {
            let strength = nodeEvidence[j] / (nodeEvidence[j] + configuration.spatialHalfEvidence)
            c += w[j] * strength * nodeCorrection[j]
        }
        return c / wsum
    }
}
