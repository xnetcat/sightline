import Foundation
import simd

/// What a gaze map starts from before any learned correction.
public enum GazePrior: String, Codable, Sendable {
    /// The appearance network's gaze direction.
    case network
    /// Head rotation composed with an eye-in-head direction derived from the iris offsets.
    case geometric
}

/// Candidate feature sets, in order of increasing capacity within each prior.
/// Every learned map is `prior(obs) + intercept + w · standardised(features(obs))`, separately for pitch and yaw,
/// so zero weights mean "use the prior unchanged".
public enum GazeFeatureSet: String, Codable, Sendable, CaseIterable {
    // Network prior.
    case uncalibrated          // network passthrough
    case bias                  // + constant offset
    case affine                // + linear in network pitch/yaw (gain and cross-talk)
    case iris                  // + mean iris offset
    case headPose              // + head yaw/pitch/roll
    case quadratic             // + network yaw², pitch², pitch·yaw
    /// Network gaze + per-eye iris offsets + head rotation + eyelid openness, fitted with a
    /// population prior on every coefficient (see `GazeCalibrator.personalPrior`). Learned network-prior set until
    /// `.personalCameraRay`; the older sets remain so saved models still decode.
    case personal
    /// `.personal` plus the direction from the eye to the camera (pitch, yaw), whose pitch term has a nonzero population
    /// prior mean: the network reports only ~77 % of the gaze change caused by the eye moving relative to the camera
    /// (sitting lower or further back), so a calibration at one posture drifts at another. The learned set since
    /// real data showed discrete model selection to be too noisy at calibration sizes. See
    /// `CalibrationOptions.cameraRayPriorMean` for the evidence.
    case personalCameraRay
    // Geometric prior (used when the network output is missing).
    case geometricUncalibrated
    case geometricBias
    case geometricIris
    case geometricHeadPose

    public static let networkCandidates: [GazeFeatureSet] = [.uncalibrated, .personalCameraRay]
    public static let geometricCandidates: [GazeFeatureSet] = [.geometricUncalibrated, .geometricBias, .geometricIris, .geometricHeadPose]

    public var prior: GazePrior {
        switch self {
        case .uncalibrated, .bias, .affine, .iris, .headPose, .quadratic, .personal, .personalCameraRay: return .network
        default: return .geometric
        }
    }

    public var hasIntercept: Bool { self != .uncalibrated && self != .geometricUncalibrated }

    public var featureCount: Int { nominalScales.count }

    /// Floor for each feature's standardisation scale, so a feature that barely varies in the calibration
    /// data is not blown up into noise. For `.personal` this is the fixed scale itself: the typical within-person
    /// spread of each feature over a session (MPIIFaceGaze, even-numbered people), the unit of its prior.
    public var nominalScales: [Double] {
        let angle = 0.02, irisUnit = 0.01, quad = 0.0005
        switch self {
        case .uncalibrated, .bias, .geometricUncalibrated, .geometricBias: return []
        case .affine: return [angle, angle]
        case .iris: return [angle, angle, irisUnit, irisUnit]
        case .headPose: return [angle, angle, irisUnit, irisUnit, angle, angle, angle]
        case .quadratic: return [angle, angle, irisUnit, irisUnit, angle, angle, angle, quad, quad, quad]
        case .geometricIris: return [irisUnit, irisUnit]
        case .geometricHeadPose: return [irisUnit, irisUnit, angle, angle, angle]
        case .personal: return [0.1145, 0.1776, 0.0479, 0.0179, 0.0503, 0.0171, 0.0866, 0.0916, 0.0581, 0.0344]
        // The eye-to-camera direction's unit is a round 0.05 rad (MPIIFaceGaze spread per person: 0.04–0.11).
        case .personalCameraRay: return GazeFeatureSet.personal.nominalScales + [0.05, 0.05]
        }
    }

    /// True when `nominalScales` are used as-is rather than as a floor under the session's own spread.
    var usesFixedScales: Bool { self == .personal || self == .personalCameraRay }

    /// Raw (unstandardised) features. `network` must be non-nil for network-prior sets.
    func features(_ obs: FaceObservation, network: GazeAngles?) -> [Double] {
        let iris = (obs.irisLeft + obs.irisRight) / 2
        let head = obs.headYawPitchRoll
        let np = network?.pitch ?? 0, ny = network?.yaw ?? 0
        switch self {
        case .uncalibrated, .bias, .geometricUncalibrated, .geometricBias: return []
        case .affine: return [np, ny]
        case .iris: return [np, ny, iris.x, iris.y]
        case .headPose: return [np, ny, iris.x, iris.y, head.x, head.y, head.z]
        case .quadratic: return [np, ny, iris.x, iris.y, head.x, head.y, head.z, ny * ny, np * np, np * ny]
        case .geometricIris: return [iris.x, iris.y]
        case .geometricHeadPose: return [iris.x, iris.y, head.x, head.y, head.z]
        case .personal:
            // Head position is deliberately absent: it helps little on real data (≈0.1° at 60+ photos) but a live
            // calibration spans a few mm of it, so any learned coefficient extrapolates badly when the user moves.
            return [np, ny, obs.irisLeft.x, obs.irisLeft.y, obs.irisRight.x, obs.irisRight.y, head.x, head.y, head.z,
                    (obs.opennessLeft + obs.opennessRight) / 2]
        case .personalCameraRay:
            // An angle, not a position: what the network gets wrong is the gaze change the eye's move implies.
            let ray = GazeAngles(vector: -obs.headPosition)
            return GazeFeatureSet.personal.features(obs, network: network) + [ray.pitch, ray.yaw]
        }
    }
}

/// Default eye-in-head gains of the geometric prior: radians of eye rotation per unit of iris offset
/// (offset / eye width). An eyeball radius of ~12 mm and eye width of ~30 mm gives ≈ 2.5.
public let defaultIrisGain = Vec2(2.5, 2.5) // (pitch, yaw)

/// The geometric gaze prior: the eye-in-head direction from the iris offsets, rotated by the head pose.
public func geometricGaze(_ obs: FaceObservation, gain: Vec2 = defaultIrisGain) -> GazeAngles {
    let iris = (obs.irisLeft + obs.irisRight) / 2
    // Iris +x is toward the user's left = head +x, so looking toward the user's right (yaw > 0) moves it to -x.
    // Iris +y is down, so looking up (pitch > 0) moves it to -y.
    let inHead = GazeAngles(pitch: -gain.x * iris.y, yaw: -gain.y * iris.x)
    return GazeAngles(vector: obs.headRotation.act(inHead.vector))
}

/// One linear correction on top of a prior.
public struct GazeMap: Codable, Sendable, Equatable {
    public var featureSet: GazeFeatureSet
    public var mean: [Double]
    public var scale: [Double]
    public var weightsPitch: [Double]
    public var weightsYaw: [Double]
    public var interceptPitch: Double
    public var interceptYaw: Double
    public var irisGain: Vec2

    public init(featureSet: GazeFeatureSet, mean: [Double], scale: [Double], weightsPitch: [Double], weightsYaw: [Double],
                interceptPitch: Double, interceptYaw: Double, irisGain: Vec2 = defaultIrisGain) {
        self.featureSet = featureSet; self.mean = mean; self.scale = scale
        self.weightsPitch = weightsPitch; self.weightsYaw = weightsYaw
        self.interceptPitch = interceptPitch; self.interceptYaw = interceptYaw; self.irisGain = irisGain
    }

    /// The prior alone.
    public static func passthrough(_ prior: GazePrior) -> GazeMap {
        GazeMap(featureSet: prior == .network ? .uncalibrated : .geometricUncalibrated, mean: [], scale: [],
                weightsPitch: [], weightsYaw: [], interceptPitch: 0, interceptYaw: 0)
    }

    public func prior(_ obs: FaceObservation) -> GazeAngles? {
        switch featureSet.prior {
        case .network: return obs.networkGaze
        case .geometric: return geometricGaze(obs, gain: irisGain)
        }
    }

    /// Standardised features (nil if the prior is unavailable).
    func standardisedFeatures(_ obs: FaceObservation) -> [Double]? {
        if featureSet.prior == .network && obs.networkGaze == nil { return nil }
        let f = featureSet.features(obs, network: obs.networkGaze)
        return (0..<f.count).map { (f[$0] - mean[$0]) / scale[$0] }
    }

    /// Nil when the map needs the network output and the observation has none.
    public func predict(_ obs: FaceObservation) -> GazeAngles? {
        guard let p = prior(obs), let z = standardisedFeatures(obs) else { return nil }
        var pitch = p.pitch + interceptPitch, yaw = p.yaw + interceptYaw
        for i in 0..<z.count {
            pitch += weightsPitch[i] * z[i]
            yaw += weightsYaw[i] * z[i]
        }
        return GazeAngles(pitch: pitch, yaw: yaw)
    }
}

/// Observation → gaze angles (camera frame) → on-screen point by ray/plane intersection from the head position.
/// Calibrating in angle space means head translation is handled by geometry, not learned.
public struct GazeModel: Codable, Sendable, Equatable {
    /// Map used when the network gaze is present.
    public var primary: GazeMap
    /// Map used when it is not (geometric prior: head pose + iris).
    public var fallback: GazeMap
    /// Residuals at spots the user taught in refinement, blended in near them (nil: none; older files lack it).
    public var local: LocalCorrection?

    public init(primary: GazeMap, fallback: GazeMap, local: LocalCorrection? = nil) {
        self.primary = primary
        self.fallback = fallback
        self.local = local
    }

    private enum CodingKeys: String, CodingKey { case primary, fallback, local }

    /// A file without `fallback` (written by a version that had none, or hand-edited) keeps the uncalibrated
    /// fallback instead of failing to load and losing the calibration in `primary`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        primary = try c.decode(GazeMap.self, forKey: .primary)
        fallback = try c.decodeIfPresent(GazeMap.self, forKey: .fallback) ?? Self.uncalibrated.fallback
        local = try c.decodeIfPresent(LocalCorrection.self, forKey: .local)
    }

    /// Network passthrough; head rotation + iris offsets with default gains when the network did not run.
    public static let uncalibrated = GazeModel(primary: .passthrough(.network), fallback: .passthrough(.geometric))

    /// Identifier of the primary map's feature set.
    public var featureSet: GazeFeatureSet { primary.featureSet }

    /// The global maps alone, without the local correction.
    public func predictGlobalAngles(_ obs: FaceObservation) -> GazeAngles {
        primary.predict(obs) ?? fallback.predict(obs) ?? geometricGaze(obs)
    }

    public func predictAngles(_ obs: FaceObservation) -> GazeAngles {
        let global = predictGlobalAngles(obs)
        guard let local else { return global }
        let c = local.correction(at: global, head: obs.headYawPitchRoll)
        return GazeAngles(pitch: global.pitch + c.pitch, yaw: global.yaw + c.yaw)
    }

    public func predictScreenMM(_ obs: FaceObservation, screen: ScreenGeometry) -> Vec2? {
        screen.intersect(origin: obs.headPosition, direction: predictAngles(obs).vector)
    }
}

/// A spot where the residual of the global model was measured: where the global model put the gaze and what it missed by.
public struct GazeAnchor: Codable, Sendable, Equatable {
    /// Mean global prediction over the anchor's frames, camera-frame angles (radians).
    public var predicted: GazeAngles
    /// Mean of (true − global prediction) over those frames, radians.
    public var residual: GazeAngles
    /// Noise of `residual` relative to the residual field's prior variance: the kernel-ridge term on this anchor.
    /// Small (taught spot) lands the prediction on the target; large shrinks the anchor toward no correction.
    public var noise: Double
    /// Mean head yaw, pitch, roll over the anchor's frames, radians (nil: the kernel ignores head pose for it).
    public var head: Vec3?

    public init(predicted: GazeAngles, residual: GazeAngles, noise: Double, head: Vec3? = nil) {
        self.predicted = predicted; self.residual = residual; self.noise = noise; self.head = head
    }
}

/// Local residual correction: the posterior mean of a zero-mean Gaussian-process residual field with a Gaussian kernel
/// over the predicted gaze direction, conditioned on the anchors. At a lone anchor it adds `residual / (1 + noise)`;
/// it fades to nothing a few `widthRadians` away. Anchors close together share their evidence (two at one spot give
/// their noise-weighted mean), and the correction never exceeds the largest anchor residual in size.
public struct LocalCorrection: Codable, Sendable, Equatable {
    public var widthRadians: Double
    /// Width of the kernel over head pose (yaw, pitch, roll), radians; nil ignores head pose.
    public var headWidthRadians: Double?
    public var anchors: [GazeAnchor]
    /// Kernel weights solved from the anchors.
    public var weightsPitch: [Double]
    public var weightsYaw: [Double]

    public init(anchors: [GazeAnchor], widthRadians: Double, headWidthRadians: Double? = nil) {
        self.anchors = anchors
        self.widthRadians = widthRadians
        self.headWidthRadians = headWidthRadians
        weightsPitch = []; weightsYaw = []
        let n = anchors.count
        var k = [Double](repeating: 0, count: n * n)
        for i in 0..<n {
            for j in 0..<n { k[i * n + j] = kernel(anchors[i].predicted, anchors[i].head, anchors[j]) }
            k[i * n + i] += max(anchors[i].noise, 1e-4)
        }
        weightsPitch = Self.solve(k, anchors.map(\.residual.pitch))
        weightsYaw = Self.solve(k, anchors.map(\.residual.yaw))
    }

    func kernel(_ a: GazeAngles, _ head: Vec3?, _ anchor: GazeAnchor) -> Double {
        let b = anchor.predicted
        let dp = a.pitch - b.pitch, dy = (a.yaw - b.yaw) * cos((a.pitch + b.pitch) / 2)
        var exponent = (dp * dp + dy * dy) / (2 * widthRadians * widthRadians)
        if let hw = headWidthRadians, let h = head, let ah = anchor.head {
            exponent += simd_length_squared(h - ah) / (2 * hw * hw)
        }
        return exp(-exponent)
    }

    /// Correction to add to a global prediction `p` (radians) made with the head at `head` (yaw, pitch, roll).
    public func correction(at p: GazeAngles, head: Vec3? = nil) -> GazeAngles {
        var cp = 0.0, cy = 0.0, bound = 0.0
        for (i, a) in anchors.enumerated() {
            let w = kernel(p, head, a)
            cp += weightsPitch[i] * w
            cy += weightsYaw[i] * w
            bound = max(bound, (a.residual.pitch * a.residual.pitch + a.residual.yaw * a.residual.yaw).squareRoot())
        }
        let size = (cp * cp + cy * cy).squareRoot()
        if size > bound, size > 0 { cp *= bound / size; cy *= bound / size }
        return GazeAngles(pitch: cp, yaw: cy)
    }

    /// Gaussian elimination with partial pivoting on a small dense system (row-major `a`, n × n).
    static func solve(_ a: [Double], _ b: [Double]) -> [Double] {
        let n = b.count
        var m = a, x = b
        for col in 0..<n {
            let pivot = (col..<n).max { abs(m[$0 * n + col]) < abs(m[$1 * n + col]) }!
            guard abs(m[pivot * n + col]) > 1e-12 else { return [Double](repeating: 0, count: n) }
            if pivot != col {
                for c in 0..<n { m.swapAt(col * n + c, pivot * n + c) }
                x.swapAt(col, pivot)
            }
            for r in (col + 1)..<n {
                let f = m[r * n + col] / m[col * n + col]
                guard f != 0 else { continue }
                for c in col..<n { m[r * n + c] -= f * m[col * n + c] }
                x[r] -= f * x[col]
            }
        }
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = x[r]
            for c in (r + 1)..<n { s -= m[r * n + c] * x[c] }
            x[r] = s / m[r * n + r]
        }
        return x
    }

    /// One anchor per target: the mean global prediction of `model` over the target's frames and the mean residual to
    /// the target (a head-sweep target gives its mean over the sweep).
    public static func anchors(model: GazeModel, samples: [CalibrationRunSample], screen: ScreenGeometry,
                               noise: (Int) -> Double) -> [GazeAnchor] {
        var order: [Int] = []
        var sums: [Int: (p: Double, y: Double, rp: Double, ry: Double, h: Vec3, n: Double)] = [:]
        for s in samples where s.observation.headPosition.z > 0 {
            let predicted = model.predictGlobalAngles(s.observation)
            let actual = screen.angles(from: s.observation.headPosition, toScreenMM: screen.mm(fromPoints: s.targetPoint))
            if sums[s.targetID] == nil { order.append(s.targetID) }
            var e = sums[s.targetID] ?? (0, 0, 0, 0, .zero, 0)
            e.h += s.observation.headYawPitchRoll
            e.p += predicted.pitch; e.y += predicted.yaw
            e.rp += actual.pitch - predicted.pitch; e.ry += actual.yaw - predicted.yaw
            e.n += 1
            sums[s.targetID] = e
        }
        return order.map { id in
            let e = sums[id]!
            return GazeAnchor(predicted: GazeAngles(pitch: e.p / e.n, yaw: e.y / e.n),
                              residual: GazeAngles(pitch: e.rp / e.n, yaw: e.ry / e.n), noise: noise(id), head: e.h / e.n)
        }
    }
}
