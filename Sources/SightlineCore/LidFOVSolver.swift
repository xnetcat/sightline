import Foundation
import simd

/// Recovers the camera focal length from a lid sweep: the user holds their head still while tilting the screen.
///
/// Geometry (hinge axis ∥ camera x; camera at distance L from the hinge along the screen plane; lid angle θ between
/// base and screen, 90° = upright). With the eye at a fixed point E given by distance ρ from the hinge and elevation
/// φ above the base plane, toward the user:
///     camera position  P = L (cos θ, sin θ) in (toward-user, up) coordinates
///     camera +y (image down) = −(cos θ, sin θ),  camera +z (toward user) = (sin θ, −cos θ)
///     y_c = L − ρ cos(θ−φ),   z_c = ρ sin(θ−φ)
/// Image: eye row v − c_y = f y_c / z_c and iris diameter d = f D / z_c (D = 11.7 mm).
///
/// Fitted model, per frame i (time t_i):
///     v_i = c_y + f y_c(θ_i) / z_c(θ_i),   ln d_i = ln f + ln D − ln z_c(θ_i),   y_c gets an extra w (t_i − t̄)
/// for slow vertical head drift. dv/dθ = f (z_c² − y_c (L − y_c)) / z_c² ≈ f: a rotating camera moves the image by
/// f pixels per radian, so f is pinned by how far the eyes move in the image per degree of lid, and the iris size
/// pins the distance. Lid-angle errors are therefore what limits the result: the sensor reports whole degrees,
/// polled at 10 Hz, and late. The solver
///  1. de-quantises the readings (the true angle crossed the boundary between two readings when they changed),
///  2. estimates the lag τ (θ_i = reading timeline at t_i + τ) by grid search; back-and-forth motion makes it
///     observable because a wrong lag opens a hysteresis loop between the forward and backward passes,
///  3. fits (ρ, φ, ln f, w) by Levenberg–Marquardt from a linear start, with Huber weights (IRLS) and trimming,
///  4. takes the uncertainty of f as the larger of the formal one (inflated for correlated residuals) and a
///     jackknife over the sweep's passes, and accepts when it is small and the field of view is plausible.
/// A constant offset in θ (e.g. truncating vs rounding sensor) is absorbed by φ, a constant delay by τ.
public struct LidFOVSolver: Sendable {
    public struct Sample: Sendable, Equatable {
        public var lidAngleDegrees: Double
        public var eyeImageY: Double
        public var irisDiameterPx: Double
        public var timestamp: Double?
        /// False for frames that only contribute to the lid-angle timeline (eyes closed, head turning).
        public var usable: Bool

        public init(lidAngleDegrees: Double, eyeImageY: Double, irisDiameterPx: Double, timestamp: Double?, usable: Bool = true) {
            self.lidAngleDegrees = lidAngleDegrees; self.eyeImageY = eyeImageY; self.irisDiameterPx = irisDiameterPx
            self.timestamp = timestamp; self.usable = usable
        }
    }

    /// Why the data does not (yet) give an accepted solution.
    public enum Failure: String, Sendable, Codable, Equatable {
        case notEnoughSamples, needsMoreTilt, needsMorePasses, headMoved, readingUnstable
    }

    public struct Solution: Sendable, Equatable, Codable {
        public var focalLengthPx: Double
        public var horizontalFOVDegrees: Double
        /// One-sigma relative uncertainty of the focal length: max(formal, jackknife).
        public var relativeUncertainty: Double
        public var horizontalFOVUncertaintyDegrees: Double
        public var formalUncertainty: Double
        /// Nil when there were too few blocks to leave out.
        public var jackknifeUncertainty: Double?
        /// Estimated lid sensor lag, s: the reading at time t + lag describes the lid at frame time t.
        public var lagSeconds: Double
        /// Mean camera-frame depth of the eyes over the sweep, mm.
        public var eyeDistanceMM: Double
        /// Eye position relative to the hinge.
        public var eyeFromHingeMM: Double
        public var eyeElevationDegrees: Double
        /// Fitted vertical head drift, mm/s.
        public var headDriftMMPerSecond: Double
        /// Robust RMS of the eye-row residuals, px.
        public var residualPx: Double
        /// The same expressed at the eye, mm.
        public var residualMM: Double
        /// Robust RMS relative residual of the iris sizes.
        public var irisResidual: Double
        /// Fraction of samples trimmed as outliers.
        public var outlierFraction: Double
        public var angleSpanDegrees: Double
        public var sampleCount: Int
        public var passCount: Int
    }

    public struct Analysis: Sendable, Equatable {
        /// The best fit so far, when one could be made (also when it is not accepted).
        public var estimate: Solution?
        public var failure: Failure?
        public var angleSpanDegrees: Double
        public var usableSampleCount: Int
        public var passCount: Int
        public var solution: Solution? { failure == nil ? estimate : nil }
    }

    /// Distance from the hinge axis to the camera along the screen, mm.
    public var hingeToCameraMM: Double
    public var minAngleSpanDegrees = 10.0
    public var minSamples = 60
    /// Monotone passes of at least `passFraction × minAngleSpanDegrees` needed (forward, back, forward).
    public var minPasses = 3
    public var passFraction = 0.6
    /// Accepted one-sigma relative uncertainty of f.
    public var maxRelativeUncertainty = 0.02
    /// Eye-row residual (as an angle, σ_v / f) above which the head is taken to have moved.
    public var maxResidualDegrees = 0.75
    /// Accepted horizontal field of view. Mac built-in cameras are ~55–80° (FaceTime HD) and up to ~110° (Center Stage
    /// ultra-wide); anything outside 45–125° means the sweep was bad.
    public var plausibleHorizontalFOV: ClosedRange<Double> = 45...125
    /// Integer lid angles are de-quantised by interpolating between the points where the reading changes.
    public var dequantize = true
    /// Searched sensor lags, s.
    public var lagRange: ClosedRange<Double> = -0.1...0.8
    public var lagStep = 0.02
    public var estimatesLag = true
    public private(set) var samples: [Sample] = []

    public init(hingeToCameraMM: Double) { self.hingeToCameraMM = hingeToCameraMM }

    /// L ≈ panel height − camera y + bezel below the panel.
    public init(screen: ScreenGeometry, bezelMM: Double = 14) {
        self.init(hingeToCameraMM: screen.sizeMM.y - screen.cameraMM.y + bezelMM)
    }

    /// Frames with `usable == false` (or without a valid eye measurement) still feed the lid-angle timeline.
    public mutating func add(lidAngleDegrees: Double, eyeImageY: Double, irisDiameterPx: Double, timestamp: Double? = nil,
                             usable: Bool = true) {
        guard lidAngleDegrees.isFinite else { return }
        let valid = irisDiameterPx > 0 && irisDiameterPx.isFinite && eyeImageY.isFinite
        samples.append(Sample(lidAngleDegrees: lidAngleDegrees, eyeImageY: eyeImageY.isFinite ? eyeImageY : 0,
                              irisDiameterPx: valid ? irisDiameterPx : 0, timestamp: timestamp, usable: usable && valid))
    }

    public mutating func reset() { samples.removeAll() }

    public var usableSampleCount: Int { samples.reduce(0) { $0 + ($1.usable ? 1 : 0) } }

    /// Range of lid angles covered by usable samples.
    public var angleSpanDegrees: Double {
        let a = samples.lazy.filter(\.usable).map(\.lidAngleDegrees)
        return (a.max() ?? 0) - (a.min() ?? 0)
    }

    /// - Parameters:
    ///   - imageHeight: pixel height of the analysed image (used with `imageWidth` for the FOV).
    ///   - cy: principal point row (usually imageHeight / 2).
    ///   - imageWidth: defaults to a 16:9 frame.
    public func solve(imageHeight: Double, cy: Double, imageWidth: Double? = nil) -> Solution? {
        analyse(imageHeight: imageHeight, cy: cy, imageWidth: imageWidth).solution
    }

    public func analyse(imageHeight: Double, cy: Double, imageWidth: Double? = nil) -> Analysis {
        let usable = samples.indices.filter { samples[$0].usable }
        let span = angleSpanDegrees
        var analysis = Analysis(estimate: nil, failure: nil, angleSpanDegrees: span, usableSampleCount: usable.count, passCount: 0)
        guard usable.count >= minSamples, samples.count >= 2 else { analysis.failure = .notEnoughSamples; return analysis }

        let times = samples.enumerated().map { $0.element.timestamp ?? Double($0.offset) / 30 }
        let timeline = LidTimeline(times: times, angles: samples.map(\.lidAngleDegrees), dequantize: dequantize)
        let data = FitData(t: usable.map { times[$0] }, v: usable.map { samples[$0].eyeImageY },
                           logD: usable.map { log(samples[$0].irisDiameterPx) }, timeline: timeline,
                           L: hingeToCameraMM, cy: cy)
        let all = Array(0..<usable.count)

        let lag = estimatesLag ? data.bestLag(all, range: lagRange, step: lagStep) : 0
        let anglesDeg = all.map { timeline.angle(at: data.t[$0] + lag) }
        let segments = Self.passes(anglesDeg, hysteresis: 1.5)
        let passMin = passFraction * minAngleSpanDegrees
        let major = segments.filter { s in
            let a = anglesDeg[s.0...s.1]
            return (a.max()! - a.min()!) >= passMin
        }
        analysis.passCount = major.count
        guard span >= minAngleSpanDegrees else { analysis.failure = .needsMoreTilt; return analysis }

        // Head drift is only separable from the tilt when the lid comes back over the same angles.
        let drift = major.count >= 2
        guard let fit = data.fit(all, lag: lag, start: nil, outerIterations: 6, drift: drift) else {
            analysis.failure = .readingUnstable; return analysis
        }

        // Jackknife over passes (or, with fewer than three, over four time blocks).
        var block = [Int](repeating: 0, count: all.count)
        let blockCount: Int
        if major.count >= 3 {
            blockCount = min(major.count, 8)
            var p = 0
            for i in all {
                while p + 1 < major.count, major[p + 1].0 <= i { p += 1 }
                block[i] = p * blockCount / major.count
            }
        } else {
            blockCount = 4
            for i in all { block[i] = i * 4 / all.count }
        }
        var leaveOut: [Double] = []
        for b in 0..<blockCount {
            let subset = all.filter { block[$0] != b }
            guard subset.count >= minSamples / 2 else { continue }
            let l = estimatesLag ? data.bestLag(subset, range: (lag - 0.1)...(lag + 0.1), step: lagStep) : 0
            if let r = data.fit(subset, lag: l, start: fit.p, outerIterations: 3, drift: drift) { leaveOut.append(r.p[2]) }
        }
        var jackknife: Double?
        if leaveOut.count >= 3 {
            let k = Double(leaveOut.count), m = leaveOut.reduce(0, +) / k
            jackknife = ((k - 1) / k * leaveOut.reduce(0) { $0 + ($1 - m) * ($1 - m) }).squareRoot()
        }

        let f = exp(fit.p[2])
        let width = imageWidth ?? imageHeight * 16 / 9
        let q = width / 2 / f
        let fov = degrees(2 * atan(q))
        let rel = max(fit.relFormal, jackknife ?? 0)
        let rho = fit.p[0], phi = fit.p[1]
        let residualDegrees = degrees(fit.sigmaV / f)
        analysis.estimate = Solution(
            focalLengthPx: f, horizontalFOVDegrees: fov, relativeUncertainty: rel,
            horizontalFOVUncertaintyDegrees: degrees(2 * q / (1 + q * q)) * rel,
            formalUncertainty: fit.relFormal, jackknifeUncertainty: jackknife, lagSeconds: lag,
            eyeDistanceMM: fit.meanZ, eyeFromHingeMM: rho, eyeElevationDegrees: degrees(phi),
            headDriftMMPerSecond: fit.p[3], residualPx: fit.sigmaV, residualMM: fit.sigmaV * fit.meanZ / f,
            irisResidual: fit.sigmaD, outlierFraction: fit.outlierFraction, angleSpanDegrees: span,
            sampleCount: usable.count, passCount: major.count)

        if major.count < minPasses {
            analysis.failure = .needsMorePasses
        } else if residualDegrees > maxResidualDegrees {
            analysis.failure = .headMoved
        } else if fit.outlierFraction > 0.25 || !plausibleHorizontalFOV.contains(fov) || !(150...1500).contains(fit.meanZ) {
            analysis.failure = .readingUnstable
        } else if rel > maxRelativeUncertainty {
            // Passes that disagree mean the head moved between them; otherwise more passes average the noise down.
            analysis.failure = (jackknife ?? 0) > 2 * fit.relFormal ? .readingUnstable : .needsMorePasses
        }
        return analysis
    }

    /// Monotone runs of `a` between turning points (a reversal of more than `hysteresis`), as inclusive index ranges.
    static func passes(_ a: [Double], hysteresis h: Double) -> [(Int, Int)] {
        guard a.count >= 2 else { return [] }
        var turns = [0]
        var dir = 0, ext = 0, lo = 0, hi = 0
        for i in 1..<a.count {
            switch dir {
            case 0:
                if a[i] < a[lo] { lo = i }
                if a[i] > a[hi] { hi = i }
                if a[i] - a[lo] > h { if lo > 0 { turns.append(lo) }; dir = 1; ext = i }
                else if a[hi] - a[i] > h { if hi > 0 { turns.append(hi) }; dir = -1; ext = i }
            case 1:
                if a[i] >= a[ext] { ext = i } else if a[i] < a[ext] - h { turns.append(ext); dir = -1; ext = i }
            default:
                if a[i] <= a[ext] { ext = i } else if a[i] > a[ext] + h { turns.append(ext); dir = 1; ext = i }
            }
        }
        if turns.last != a.count - 1 { turns.append(a.count - 1) }
        return zip(turns, turns.dropFirst()).map { ($0, $1) }
    }

    // MARK: CSV (diagnostics and replay)

    public static let csvHeader = "timestamp,lid_deg,eye_row_px,iris_px,image_w,image_h,used"

    public func csv(imageWidth: Double, imageHeight: Double) -> String {
        var out = "# sightline lid sweep, hinge_to_camera_mm=\(hingeToCameraMM)\n\(Self.csvHeader)\n"
        for (i, s) in samples.enumerated() {
            out += String(format: "%.4f,%.2f,%.3f,%.3f,%.0f,%.0f,%d\n", s.timestamp ?? Double(i) / 30, s.lidAngleDegrees,
                          s.eyeImageY, s.irisDiameterPx, imageWidth, imageHeight, s.usable ? 1 : 0)
        }
        return out
    }

    /// Parses `csv(imageWidth:imageHeight:)` output. Returns nil when no sample row could be read.
    public static func load(csv text: String) -> (solver: LidFOVSolver, imageWidth: Double, imageHeight: Double)? {
        var solver = LidFOVSolver(screen: .macBookPro14)
        var width = 1920.0, height = 1080.0
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#") {
                if let r = line.range(of: "hinge_to_camera_mm="), let l = Double(line[r.upperBound...].trimmingCharacters(in: .whitespaces)) {
                    solver.hingeToCameraMM = l
                }
                continue
            }
            let f = line.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard f.count >= 4, let t = f[0], let a = f[1], let v = f[2], let d = f[3] else { continue }
            if f.count >= 6, let w = f[4], let h = f[5] { width = w; height = h }
            let used = f.count >= 7 ? (f[6] ?? 1) != 0 : true
            solver.add(lidAngleDegrees: a, eyeImageY: v, irisDiameterPx: d, timestamp: t, usable: used)
        }
        return solver.samples.isEmpty ? nil : (solver, width, height)
    }
}

// MARK: - Lid-angle timeline

/// The lid angle as a function of time, from the readings each frame saw.
struct LidTimeline: Sendable {
    let times: [Double]
    let held: [Double]
    let anchorT: [Double]
    let anchorA: [Double]

    /// With integer readings: when the reading changes between two frames, the true angle crossed the boundary
    /// between the two readings at about their midpoint in time. Angles are interpolated between those anchors and
    /// clamped to the held reading's ±0.5° cell (a constant delay of this estimate is absorbed by the lag).
    init(times: [Double], angles: [Double], dequantize: Bool) {
        self.times = times; held = angles
        var at: [Double] = [], aa: [Double] = []
        if dequantize, angles.count >= 2, angles.allSatisfy({ $0 == $0.rounded() }) {
            for i in 1..<angles.count where angles[i] != angles[i - 1] {
                at.append(0.5 * (times[i] + times[i - 1])); aa.append(0.5 * (angles[i] + angles[i - 1]))
            }
        }
        if at.count >= 2 { anchorT = at; anchorA = aa } else { anchorT = []; anchorA = [] }
    }

    /// First index whose value is > t.
    private static func upper(_ a: [Double], _ t: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi { let m = (lo + hi) / 2; if a[m] <= t { lo = m + 1 } else { hi = m } }
        return lo
    }

    func angle(at t: Double) -> Double {
        let i = max(0, Self.upper(times, t) - 1)
        if !anchorT.isEmpty {
            let j = max(1, min(anchorT.count - 1, Self.upper(anchorT, t)))
            let p0 = anchorT[j - 1], p1 = anchorT[j], a0 = anchorA[j - 1], a1 = anchorA[j]
            let est = p1 > p0 ? a0 + (a1 - a0) * (t - p0) / (p1 - p0) : a0
            return max(held[i] - 0.5, min(held[i] + 0.5, est))
        }
        guard i + 1 < times.count, t > times[i], times[i + 1] > times[i] else { return held[i] }
        return held[i] + (held[i + 1] - held[i]) * (t - times[i]) / (times[i + 1] - times[i])
    }
}

// MARK: - Fitting

struct FitData {
    let t: [Double]
    let v: [Double]
    let logD: [Double]
    let timeline: LidTimeline
    let L: Double
    let cy: Double

    struct Result {
        /// ρ (mm), φ (rad), ln f, vertical drift w (mm/s).
        var p: [Double]
        var sigmaV: Double
        var sigmaD: Double
        var relFormal: Double
        var outlierFraction: Double
        var meanZ: Double
    }

    /// Lag minimising the residual of a model-free description of the eye row: quadratic in θ plus linear drift.
    func bestLag(_ idx: [Int], range: ClosedRange<Double>, step: Double) -> Double {
        let lo = range.lowerBound, hi = range.upperBound
        guard hi > lo, step > 0 else { return lo }
        // Only frames whose shifted time stays inside the recording for every candidate lag.
        let first = timeline.times.first ?? 0, last = timeline.times.last ?? 0
        var use = idx.filter { t[$0] + lo >= first && t[$0] + hi <= last }
        if use.count < 30 { use = idx }
        let grid = stride(from: lo, through: hi + 1e-9, by: step).map { $0 }
        let costs = grid.map { lagCost($0, use) }
        guard let k = costs.indices.min(by: { costs[$0] < costs[$1] }) else { return 0 }
        var best = grid[k]
        if k > 0, k < grid.count - 1 {
            let c0 = costs[k - 1], c1 = costs[k], c2 = costs[k + 1], den = c0 - 2 * c1 + c2
            if den > 0 { best += max(-1, min(1, 0.5 * (c0 - c2) / den)) * step }
        }
        return best
    }

    private func lagCost(_ tau: Double, _ idx: [Int]) -> Double {
        let n = Double(idx.count)
        let th = idx.map { timeline.angle(at: t[$0] + tau) }
        let tm = idx.reduce(0) { $0 + t[$1] } / n, am = th.reduce(0, +) / n
        var a = [Double](repeating: 0, count: 16), b = [Double](repeating: 0, count: 4)
        var rows: [SIMD4<Double>] = []
        rows.reserveCapacity(idx.count)
        for (k, i) in idx.enumerated() {
            let x = (th[k] - am) / 10
            let r = SIMD4(1, x, x * x, (t[i] - tm) / 10)
            rows.append(r)
            for p in 0..<4 { b[p] += r[p] * v[i]; for q in 0..<4 { a[p * 4 + q] += r[p] * r[q] } }
        }
        for p in 0..<4 { a[p * 4 + p] += 1e-9 }
        guard let c = SmallLinearAlgebra.choleskySolve(a, n: 4, rhs: [b])?[0] else { return .infinity }
        let coef = SIMD4(c[0], c[1], c[2], c[3])
        var r2 = idx.indices.map { k -> Double in let e = v[idx[k]] - simd_dot(rows[k], coef); return e * e }
        r2.sort()
        let keep = max(1, Int(0.95 * Double(r2.count)))
        return r2[..<keep].reduce(0, +) / Double(keep)
    }

    /// Model values and derivatives with respect to (ρ, φ, ln f, w).
    @inline(__always)
    private func model(_ p: [Double], theta: Double, dt: Double) -> (v: Double, ld: Double, jv: SIMD4<Double>, jd: SIMD4<Double>, z: Double)? {
        let rho = p[0], phi = p[1], f = exp(p[2]), w = p[3]
        let a = theta - phi, ca = cos(a), sa = sin(a)
        let y = L - rho * ca + w * dt, z = rho * sa
        guard z > 30 else { return nil }
        let dy = SIMD4(-ca, -rho * sa, 0, dt), dz = SIMD4(sa, -rho * ca, 0, 0)
        var jv = f * (dy * z - y * dz) / (z * z)
        jv[2] = f * y / z
        var jd = -dz / z
        jd[2] = 1
        return (cy + f * y / z, p[2] + log(Anthropometry.irisDiameterMM) - log(z), jv, jd, z)
    }

    /// Robust weighted least squares (Huber IRLS around Levenberg–Marquardt) at a fixed lag.
    func fit(_ idx: [Int], lag: Double, start: [Double]?, outerIterations: Int, drift: Bool) -> Result? {
        let n = idx.count
        guard n >= 8 else { return nil }
        let theta = idx.map { radians(timeline.angle(at: t[$0] + lag)) }
        let tm = idx.reduce(0) { $0 + t[$1] } / Double(n)
        let dt = idx.map { t[$0] - tm }
        let vs = idx.map { v[$0] }, ds = idx.map { logD[$0] }

        var p: [Double]
        if let start {
            p = start
            if !drift { p[3] = 0 }
        } else {
            // Linear start: f ≈ dv/dθ, then the distance from the iris size and the height from the eye row.
            let thm = theta.reduce(0, +) / Double(n), vm = vs.reduce(0, +) / Double(n)
            var sxy = 0.0, sxx = 0.0
            for k in 0..<n { sxy += (theta[k] - thm) * (vs[k] - vm); sxx += (theta[k] - thm) * (theta[k] - thm) }
            guard sxx > 0 else { return nil }
            let f0 = sxy / sxx
            guard f0 > 100 else { return nil }
            let z0 = f0 * Anthropometry.irisDiameterMM / exp(RobustStats.median(ds))
            let y0 = (RobustStats.median(vs) - cy) * z0 / f0
            p = [hypot(z0, L - y0), thm - atan2(z0, L - y0), log(f0), 0]
        }

        var sv = 3.0, sd = 0.04
        var wv = [Double](repeating: 1, count: n), wd = [Double](repeating: 1, count: n)
        func huber(_ u: Double) -> Double { let a = abs(u); return a <= 1.5 ? 1 : (a > 6 ? 0 : 1.5 / a) }
        func residuals(_ p: [Double]) -> ([Double], [Double])? {
            var rv = [Double](repeating: 0, count: n), rd = rv
            for k in 0..<n {
                guard let m = model(p, theta: theta[k], dt: dt[k]) else { return nil }
                rv[k] = vs[k] - m.v; rd[k] = ds[k] - m.ld
            }
            return (rv, rd)
        }
        func cost(_ p: [Double]) -> Double? {
            guard let (rv, rd) = residuals(p) else { return nil }
            var c = 0.0
            for k in 0..<n { c += wv[k] * rv[k] * rv[k] + wd[k] * rd[k] * rd[k] }
            return c
        }
        func normal(_ p: [Double]) -> (h: [Double], g: [Double])? {
            var h = [Double](repeating: 0, count: 16), g = [Double](repeating: 0, count: 4)
            for k in 0..<n {
                guard let m = model(p, theta: theta[k], dt: dt[k]) else { return nil }
                let rv = vs[k] - m.v, rd = ds[k] - m.ld
                for a in 0..<4 {
                    g[a] += wv[k] * rv * m.jv[a] + wd[k] * rd * m.jd[a]
                    for b in 0..<4 { h[a * 4 + b] += wv[k] * m.jv[a] * m.jv[b] + wd[k] * m.jd[a] * m.jd[b] }
                }
            }
            if !drift {
                for a in 0..<4 { h[a * 4 + 3] = 0; h[3 * 4 + a] = 0 }
                h[15] = 1; g[3] = 0
            }
            return (h, g)
        }
        func reweight(_ p: [Double]) -> Bool {
            guard let (rv, rd) = residuals(p) else { return false }
            sv = max(0.3, RobustStats.robustSigma(rv)); sd = max(0.003, RobustStats.robustSigma(rd))
            for k in 0..<n {
                wv[k] = huber(rv[k] / sv) / (sv * sv)
                wd[k] = huber(rd[k] / sd) / (sd * sd)
            }
            return true
        }

        for _ in 0..<outerIterations {
            guard reweight(p), var current = cost(p) else { return nil }
            var lambda = 1e-3
            for _ in 0..<20 {
                guard let (h, g) = normal(p) else { return nil }
                var improved = false
                for _ in 0..<10 {
                    var hl = h
                    for a in 0..<4 { hl[a * 4 + a] += lambda * max(h[a * 4 + a], 1e-12) }
                    guard let d = SmallLinearAlgebra.choleskySolve(hl, n: 4, rhs: [g])?[0] else { lambda *= 10; continue }
                    let trial = zip(p, d).map { $0 + $1 }
                    if let c = cost(trial), c < current {
                        let gain = current - c
                        p = trial; current = c; lambda = max(lambda / 3, 1e-9); improved = gain > 1e-9 * max(1, current)
                        break
                    }
                    lambda *= 4
                }
                if !improved { break }
            }
        }
        guard reweight(p), let (h, _) = normal(p), let (rv, rd) = residuals(p) else { return nil }
        guard let column = SmallLinearAlgebra.choleskySolve(h, n: 4, rhs: [[0, 0, 1, 0]])?[0], column[2] > 0 else { return nil }
        var chi2 = 0.0, outliers = 0
        for k in 0..<n {
            chi2 += wv[k] * rv[k] * rv[k] + wd[k] * rd[k] * rd[k]
            if abs(rv[k]) > 6 * sv || abs(rd[k]) > 6 * sd { outliers += 1 }
        }
        let scale = max(1, chi2 / Double(max(1, 2 * n - 4)))
        // Neighbouring frames share lid-angle and drift errors: inflate by the integrated autocorrelation time.
        let rn = rv.map { $0 / sv }
        var integrated = 1.0
        let s = rn.reduce(0) { $0 + $1 * $1 }
        for lagK in 1..<max(2, min(90, n / 4)) {
            var c = 0.0
            for k in lagK..<n { c += rn[k] * rn[k - lagK] }
            let rho = c / max(s, 1e-12)
            if rho < 0.05 { break }
            integrated += 2 * rho
        }
        let z = theta.map { p[0] * sin($0 - p[1]) }
        return Result(p: p, sigmaV: sv, sigmaD: sd, relFormal: (column[2] * scale * integrated).squareRoot(),
                      outlierFraction: Double(outliers) / Double(n), meanZ: z.reduce(0, +) / Double(n))
    }
}
