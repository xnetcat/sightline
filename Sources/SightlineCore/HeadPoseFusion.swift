import Foundation
import simd

/// Fuses the vision head rotation (30 Hz, noisy, delayed) with AirPods gyro rates (unknown mounting, unknown lag).
///
/// Alignment (re-run every 0.5 s until aligned, every 2 s after): over a sliding window, vision rotation increments
/// over 4-frame spans (head frame) are compared with the gyro integrated over the same spans.
///   1. Lag: the rotation-invariant speed signals |Δθ_vision| and |∫ω_gyro| are cross-correlated over ±maxIMULag.
///   2. Mounting: Wahba's problem (Davenport q-method) between the increment vectors, alternating with a gyro
///      bias estimate.
///   3. Quality: cosine similarity between vision increments and rotated gyro increments; excitation about at
///      least two axes is required.
/// Fusion: the gyro (rotated into the head frame) is integrated into a relative orientation G(t). The vision
/// measurement V(t_k) at its own capture time gives C_k = V(t_k)·G(t_k)⁻¹ (camera ← gyro-world), which is constant
/// apart from noise and drift, so C is low-passed with time constant ~0.7 s and the output is C·G(t).
public struct HeadPoseFusion: Sendable {
    public struct Configuration: Codable, Sendable, Equatable {
        public var visionTimeConstant = 0.7
        /// Used for `cameraMovedDuration` seconds after `noteCameraMoved()`.
        public var cameraMovedTimeConstant = 0.1
        public var cameraMovedDuration = 1.5
        public var alignmentWindow = 5.0
        public var maxIMULag = 0.15
        public var spanFrames = 4
        public var minAlignmentQuality = 0.8
        public var minLagCorrelation = 0.5
        /// RMS rotation per span about the second principal axis needed to identify the mounting, radians.
        public var minSecondAxisExcitation = 0.012
        /// Head speed below which `isHeadStill` is true, rad/s.
        public var stillThreshold = 0.15
        /// IMU data older than this (relative to a vision frame) is considered absent.
        public var imuStaleAfter = 0.3
        /// A gap in the IMU stream longer than this (or a timestamp jumping backwards by more) discards the IMU
        /// history and the alignment: the AirPods may have been reseated or reconnected with a different lag/bias.
        public var imuGapReset = 0.5
        /// Spans of vision increments within this long before a `noteCameraMoved()` call are left out of alignment
        /// (lid readings lag the actual movement).
        public var cameraMovedLookback = 0.5
        public init() {}
    }

    struct Stamped<T: Sendable>: Sendable { var t: Double; var v: T }

    public var configuration: Configuration
    public private(set) var isAligned = false
    /// 0…1, cosine similarity of vision and rotated gyro increments in the last accepted alignment.
    public private(set) var alignmentQuality = 0.0
    /// Rotation taking IMU sensor-frame vectors into the head frame.
    public private(set) var mounting = simd_quatd.identity
    /// Add to an IMU timestamp to get the matching vision capture time.
    public private(set) var imuTimeOffset = 0.0
    /// Gyro bias, sensor frame, rad/s.
    public private(set) var gyroBias = Vec3.zero
    /// Smoothed head angular speed, rad/s (gyro when present, else vision).
    public private(set) var angularSpeed = 0.0
    public var isHeadStill: Bool { angularSpeed < configuration.stillThreshold }

    private var vision: [Stamped<simd_quatd>] = []
    private var imu: [Stamped<Vec3>] = []          // raw stamps
    private var integrated: [Stamped<simd_quatd>] = [] // vision clock
    private var lastHeadRate = Vec3.zero
    private var correction: simd_quatd?
    private var lastCorrectionTime: Double?
    private var nextAlignmentTime = -Double.infinity
    private var failedAlignments = 0
    private var cameraMovedUntil = -Double.infinity
    private var lastIMUArrival = -Double.infinity
    /// Vision-clock times of recent `noteCameraMoved()` calls, pruned to the alignment window.
    private var cameraMoves: [Double] = []
    /// Number of IMU gaps that reset the fusion (diagnostics).
    public private(set) var imuResets = 0

    // MARK: Diagnostics (read-only)

    /// Head speed seen by the camera alone over the last ~0.2 s of vision frames, rad/s; nil without enough frames.
    public var visionSpeed: Double? {
        guard let last = vision.last, let earlier = vision.last(where: { $0.t <= last.t - 0.19 }), last.t - earlier.t < 0.5 else { return nil }
        return last.v.angle(to: earlier.v) / (last.t - earlier.t)
    }

    /// Head speed from the gyro alone (bias removed) over the `window` seconds ending at vision-clock time `t`, rad/s;
    /// nil without gyro samples in that span.
    public func gyroSpeed(endingAt t: TimeInterval, window: Double = 0.2) -> Double? {
        let t1 = t - imuTimeOffset, t0 = t1 - window
        var sum = Vec3.zero, n = 0
        for s in imu.reversed() {
            if s.t <= t0 { break }
            if s.t <= t1 { sum += s.v - gyroBias; n += 1 }
        }
        return n > 0 ? simd_length(sum / Double(n)) : nil
    }

    /// Newest gyro sample time on the vision clock; nil when none is buffered.
    public var lastIMUVisionTime: TimeInterval? { imu.last.map { $0.t + imuTimeOffset } }

    public init(configuration: Configuration = .init()) { self.configuration = configuration }

    /// True when gyro data recent relative to the latest vision frame exists.
    public var hasIMU: Bool {
        guard let lv = vision.last?.t, let li = imu.last?.t else { return false }
        return li + imuTimeOffset > lv - configuration.imuStaleAfter
    }

    // MARK: Inputs

    public mutating func addIMU(rotationRate: Vec3, timestamp: TimeInterval) {
        if let last = imu.last {
            if timestamp <= last.t {
                // Small reorderings are dropped; a large backward jump means a new clock base, so start over
                // instead of rejecting every later sample.
                guard last.t - timestamp > configuration.imuGapReset else { return }
                resetIMU()
            } else if timestamp - last.t > configuration.imuGapReset {
                resetIMU()
            }
        }
        imu.append(Stamped(t: timestamp, v: rotationRate))
        let keep = timestamp - configuration.alignmentWindow - 2 * configuration.maxIMULag - 0.5
        if let first = imu.first, first.t < keep { imu.removeAll { $0.t < keep } }

        let speed = simd_length(rotationRate - gyroBias)
        angularSpeed += 0.25 * (speed - angularSpeed)

        if isAligned { integrate(Stamped(t: timestamp, v: rotationRate)) }
    }

    /// Adds a vision measurement (head → camera, at frame capture time) and returns the fused rotation for that frame.
    public mutating func addVision(rotation q: simd_quatd, timestamp t: TimeInterval) -> simd_quatd {
        var q = simd_normalize(q)
        if let last = vision.last {
            guard t > last.t else { return q }
            q = last.v.sameHemisphere(q)
        }
        vision.append(Stamped(t: t, v: q))
        let keep = t - configuration.alignmentWindow
        if let first = vision.first, first.t < keep { vision.removeAll { $0.t < keep } }

        // IMU silent for longer than the gap limit: fall back to vision only and forget the old alignment, so
        // nothing is integrated across the gap and the alignment is redone from fresh samples.
        if let li = imu.last, t - (li.t + imuTimeOffset) > configuration.imuGapReset { resetIMU() }

        if !hasIMU { updateVisionSpeed() }

        if t >= nextAlignmentTime {
            runAlignment(now: t)
            nextAlignmentTime = t + (isAligned ? 2.0 : 0.5)
        }

        guard isAligned, hasIMU, let g = integratedRotation(at: t) else {
            correction = nil
            return q
        }
        let measured = simd_normalize(q * g.inverse)
        if let c = correction, let lt = lastCorrectionTime {
            let tau = t < cameraMovedUntil ? configuration.cameraMovedTimeConstant : configuration.visionTimeConstant
            let a = 1 - exp(-max(0, min(0.2, t - lt)) / tau)
            correction = c.slerpShortest(to: measured, a)
        } else {
            correction = measured
        }
        lastCorrectionTime = t
        return simd_normalize(correction! * g)
    }

    /// The camera itself rotated (lid angle changed): trust vision more for a while.
    /// May be called often (every lid reading); it only excludes the affected spans from alignment, so alignment
    /// still runs on the remaining spans and recovers as soon as the calls stop.
    public mutating func noteCameraMoved() {
        let now = max(vision.last?.t ?? 0, (imu.last?.t ?? 0) + imuTimeOffset)
        cameraMovedUntil = now + configuration.cameraMovedDuration
        // Vision increments across the move do not reflect head motion; keep them out of alignment.
        cameraMoves.append(now)
        let keep = now - configuration.alignmentWindow - configuration.cameraMovedLookback - 1
        cameraMoves.removeAll { $0 < keep }
    }

    private func spanCrossesCameraMove(_ t0: Double, _ t1: Double) -> Bool {
        cameraMoves.contains { m in t0 < m + 0.001 && t1 > m - configuration.cameraMovedLookback }
    }

    /// Drops all IMU-derived state; output falls back to vision until a fresh alignment succeeds.
    private mutating func resetIMU() {
        imu.removeAll()
        integrated.removeAll()
        lastHeadRate = .zero
        correction = nil
        lastCorrectionTime = nil
        isAligned = false
        failedAlignments = 0
        nextAlignmentTime = -.infinity
        imuResets += 1
    }

    /// Fused rotation at time `t` (vision clock), extrapolating up to 0.1 s past the newest gyro sample.
    /// Without alignment: the latest vision rotation.
    public func rotation(at t: TimeInterval) -> simd_quatd? {
        if isAligned, let c = correction, let g = integratedRotation(at: t) { return simd_normalize(c * g) }
        return vision.last?.v
    }

    // MARK: Gyro integration

    private mutating func integrate(_ s: Stamped<Vec3>) {
        let t = s.t + imuTimeOffset
        let rate = mounting.act(s.v - gyroBias)
        guard let last = integrated.last else {
            integrated = [Stamped(t: t, v: .identity)]
            lastHeadRate = rate
            return
        }
        let dt = t - last.t
        guard dt > 0 else { return }
        if dt > configuration.imuStaleAfter {
            integrated = [Stamped(t: t, v: .identity)]
            correction = nil
            lastHeadRate = rate
            return
        }
        let mid = 0.5 * (rate + lastHeadRate)
        integrated.append(Stamped(t: t, v: simd_normalize(last.v * simd_quatd(rotationVector: mid * dt))))
        lastHeadRate = rate
        let keep = t - 3
        if integrated.count > 400, let first = integrated.first, first.t < keep { integrated.removeAll { $0.t < keep } }
    }

    private func integratedRotation(at t: Double) -> simd_quatd? {
        guard let first = integrated.first, let last = integrated.last, t >= first.t else { return nil }
        if t >= last.t {
            let ahead = t - last.t
            guard ahead <= 0.1 else { return nil }
            return simd_normalize(last.v * simd_quatd(rotationVector: lastHeadRate * ahead))
        }
        var lo = 0, hi = integrated.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if integrated[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = integrated[lo], b = integrated[hi]
        let f = (t - a.t) / max(b.t - a.t, 1e-9)
        return a.v.slerpShortest(to: b.v, f)
    }

    private mutating func rebuildIntegration() {
        integrated.removeAll()
        lastHeadRate = .zero
        for s in imu { integrate(s) }
        // Initialise the correction from the last second of vision so the switch-over is smooth.
        var sum = SIMD4<Double>.zero
        var ref: simd_quatd?
        let lastMove = cameraMoves.last ?? -.infinity
        for v in vision.suffix(30) where v.t >= lastMove {
            guard let g = integratedRotation(at: v.t) else { continue }
            var c = simd_normalize(v.v * g.inverse)
            if let r = ref { c = r.sameHemisphere(c) } else { ref = c }
            sum += c.vector
        }
        if simd_length(sum) > 0 {
            correction = simd_normalize(simd_quatd(vector: sum))
            lastCorrectionTime = vision.last?.t
        } else {
            correction = nil
        }
    }

    // MARK: Vision-only speed

    private mutating func updateVisionSpeed() {
        guard let last = vision.last else { return }
        // Rotation over ~0.2 s: finite differences of single frames are dominated by noise.
        guard let earlier = vision.last(where: { $0.t <= last.t - 0.19 }), last.t - earlier.t < 0.5 else { return }
        let speed = last.v.angle(to: earlier.v) / (last.t - earlier.t)
        angularSpeed += 0.3 * (speed - angularSpeed)
    }

    // MARK: Alignment

    private struct Span { var t0: Double; var t1: Double; var a: Vec3 }

    /// Cumulative trapezoid integral of the raw gyro (sensor frame) at IMU-clock time `t`.
    private static func cumulative(_ imu: [Stamped<Vec3>], _ cum: [Vec3], at t: Double) -> Vec3? {
        guard let first = imu.first, let last = imu.last, t >= first.t, t <= last.t else { return nil }
        var lo = 0, hi = imu.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if imu[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = imu[lo], b = imu[hi]
        let dt = b.t - a.t
        guard dt > 0 else { return cum[lo] }
        let f = (t - a.t) / dt
        // Integral of the linearly interpolated rate from a.t to t.
        let rateAtT = a.v + f * (b.v - a.v)
        return cum[lo] + 0.5 * (a.v + rateAtT) * (t - a.t)
    }

    private mutating func runAlignment(now: Double) {
        let window = vision.filter { $0.t >= now - configuration.alignmentWindow }
        let s = configuration.spanFrames
        guard window.count >= 45 + s, imu.count >= 20 else { return }

        var cum = [Vec3](repeating: .zero, count: imu.count)
        for i in 1..<imu.count { cum[i] = cum[i - 1] + 0.5 * (imu[i].v + imu[i - 1].v) * (imu[i].t - imu[i - 1].t) }
        func gyro(_ t0: Double, _ t1: Double, _ offset: Double) -> Vec3? {
            guard let c0 = Self.cumulative(imu, cum, at: t0 - offset), let c1 = Self.cumulative(imu, cum, at: t1 - offset) else { return nil }
            return c1 - c0
        }

        var spans: [Span] = []
        for k in 0..<(window.count - s) {
            if spanCrossesCameraMove(window[k].t, window[k + s].t) { continue }
            let a = (window[k].v.inverse * window[k + s].v).rotationVector
            spans.append(Span(t0: window[k].t, t1: window[k + s].t, a: a))
        }

        // 1. Lag from speed correlation.
        func lagScore(_ offset: Double) -> Double? {
            var va: [Double] = [], vb: [Double] = []
            for sp in spans {
                guard let b = gyro(sp.t0, sp.t1, offset) else { continue }
                va.append(simd_length(sp.a)); vb.append(simd_length(b - gyroBias * (sp.t1 - sp.t0)))
            }
            return va.count >= 30 ? RobustStats.correlation(va, vb) : nil
        }
        let step = 0.01
        var scored: [(Double, Double)] = []
        var o = -configuration.maxIMULag
        while o <= configuration.maxIMULag + 1e-9 {
            if let sc = lagScore(o) { scored.append((o, sc)) }
            o += step
        }
        guard let bestIndex = scored.indices.max(by: { scored[$0].1 < scored[$1].1 }) else { return }
        var offset = scored[bestIndex].0
        let lagCorrelation = scored[bestIndex].1
        if bestIndex > 0, bestIndex < scored.count - 1 {
            let ym = scored[bestIndex - 1].1, y0 = scored[bestIndex].1, yp = scored[bestIndex + 1].1
            let denom = ym - 2 * y0 + yp
            if denom < 0 { offset += step * max(-0.5, min(0.5, 0.5 * (ym - yp) / denom)) }
        }

        // 2. Mounting and bias.
        var pairs: [(a: Vec3, raw: Vec3, dt: Double)] = []
        for sp in spans { if let b = gyro(sp.t0, sp.t1, offset) { pairs.append((sp.a, b, sp.t1 - sp.t0)) } }
        guard pairs.count >= 30 else { return }

        // Excitation: second principal axis of the vision increments.
        var m = [Double](repeating: 0, count: 9)
        for p in pairs { for r in 0..<3 { for c in 0..<3 { m[r * 3 + c] += p.a[r] * p.a[c] } } }
        let eig = SmallLinearAlgebra.symmetricEigen(m, n: 3)
        let secondAxis = (max(0, eig.values[1]) / Double(pairs.count)).squareRoot()
        guard secondAxis >= configuration.minSecondAxisExcitation else { return }

        var bias = isAligned ? gyroBias : .zero
        var rot = simd_quatd.identity
        for _ in 0..<3 {
            rot = Self.wahba(pairs.map { ($0.a, $0.raw - bias * $0.dt) })
            var num = Vec3.zero, den = 0.0
            for p in pairs {
                num += p.dt * (p.raw - rot.inverse.act(p.a))
                den += p.dt * p.dt
            }
            bias = num / den
        }
        var dot = 0.0, na = 0.0, nb = 0.0
        for p in pairs {
            let b = rot.act(p.raw - bias * p.dt)
            dot += simd_dot(p.a, b); na += simd_length_squared(p.a); nb += simd_length_squared(b)
        }
        let quality = dot / max((na * nb).squareRoot(), 1e-12)

        if quality >= configuration.minAlignmentQuality && lagCorrelation >= configuration.minLagCorrelation {
            mounting = rot
            gyroBias = bias
            imuTimeOffset = offset
            alignmentQuality = quality
            isAligned = true
            failedAlignments = 0
            rebuildIntegration()
        } else {
            failedAlignments += 1
            if isAligned && failedAlignments >= 3 {
                isAligned = false
                alignmentQuality = quality
                correction = nil
                integrated.removeAll()
            }
        }
    }

    /// Rotation R minimising Σ |a − R b|² (Davenport q-method).
    static func wahba(_ pairs: [(Vec3, Vec3)]) -> simd_quatd {
        var b = simd_double3x3(0)
        for (a, v) in pairs { b += simd_double3x3(columns: (a * v.x, a * v.y, a * v.z)) } // a vᵀ
        func e(_ r: Int, _ c: Int) -> Double { b[c][r] }
        let sigma = e(0, 0) + e(1, 1) + e(2, 2)
        let z = Vec3(e(1, 2) - e(2, 1), e(2, 0) - e(0, 2), e(0, 1) - e(1, 0))
        var k = [Double](repeating: 0, count: 16)
        for r in 0..<3 {
            for c in 0..<3 { k[r * 4 + c] = e(r, c) + e(c, r) - (r == c ? sigma : 0) }
            k[r * 4 + 3] = z[r]; k[3 * 4 + r] = z[r]
        }
        k[15] = sigma
        let v = SmallLinearAlgebra.symmetricEigen(k, n: 4).vectors[0]
        let q = simd_normalize(simd_quatd(ix: v[0], iy: v[1], iz: v[2], r: v[3]))
        // Pick the convention that actually fits.
        func cost(_ r: simd_quatd) -> Double { pairs.reduce(0) { $0 + simd_length_squared($1.0 - r.act($1.1)) } }
        return cost(q) <= cost(q.conjugate) ? q : q.conjugate
    }
}
