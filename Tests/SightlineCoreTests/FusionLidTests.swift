import Foundation
import Testing
import simd
@testable import SightlineCore

// MARK: - Head pose fusion

private func trueHead(_ t: Double) -> simd_quatd {
    headQuat(yaw: radians(20) * sin(2 * .pi * 0.4 * t) + radians(8) * sin(2 * .pi * 1.1 * t + 1),
             pitch: radians(10) * sin(2 * .pi * 0.3 * t + 0.5) + radians(4) * sin(2 * .pi * 0.9 * t),
             roll: radians(5) * sin(2 * .pi * 0.5 * t + 2))
}

private func headRate(_ t: Double) -> Vec3 {
    let h = 1e-4
    return (trueHead(t - h).inverse * trueHead(t + h)).rotationVector / (2 * h)
}

private enum Event { case vision(Double, simd_quatd), imu(Double, Vec3) }

/// Vision at 30 Hz (0.8°/axis noise, arrives 45 ms late), gyro at 50 Hz (stamped `lag` late, biased, noisy).
private func events(duration: Double, seed: UInt64, mounting: simd_quatd, lag: Double, withIMU: Bool = true,
                    camera: (Double) -> simd_quatd = { _ in .identity }) -> [(arrival: Double, event: Event, truth: simd_quatd)] {
    var rng = SimRNG(seed: seed)
    let bias = Vec3(0.02, -0.015, 0.01)
    var out: [(Double, Event, simd_quatd)] = []
    var t = 0.0
    while t < duration {
        let truth = camera(t) * trueHead(t)
        let q = simd_normalize(truth * simd_quatd(rotationVector: rng.gauss3(radians(0.8))))
        out.append((t + 0.045, .vision(t, q), truth))
        t += 1.0 / 30
    }
    if withIMU {
        t = 0.003
        while t < duration {
            let w = mounting.inverse.act(headRate(t)) + bias + rng.gauss3(0.01)
            out.append((t + lag, .imu(t + lag, w), trueHead(t)))
            t += 1.0 / 50
        }
    }
    return out.sorted { $0.0 < $1.0 }
}

private struct FusionRun {
    var visionErr: [Double] = []
    var fusedErr: [Double] = []
    var fusion = HeadPoseFusion()
    var alignedAt: Double?
}

private func run(_ evs: [(arrival: Double, event: Event, truth: simd_quatd)], from: Double,
                 onVision: (inout HeadPoseFusion, Double) -> Void = { _, _ in }) -> FusionRun {
    var r = FusionRun()
    for e in evs {
        switch e.event {
        case .imu(let ts, let w): r.fusion.addIMU(rotationRate: w, timestamp: ts)
        case .vision(let t, let q):
            onVision(&r.fusion, t)
            let fused = r.fusion.addVision(rotation: q, timestamp: t)
            if r.fusion.isAligned && r.alignedAt == nil { r.alignedAt = t }
            if t >= from {
                r.visionErr.append(degrees(q.angle(to: e.truth)))
                r.fusedErr.append(degrees(fused.angle(to: e.truth)))
            }
        }
    }
    return r
}

@Test func headPoseFusionAlignsAndReducesNoise() {
    let mounting = simd_quatd(angle: radians(70), axis: simd_normalize(Vec3(1, -2, 0.5)))
    let r = run(events(duration: 20, seed: 3, mounting: mounting, lag: 0.06), from: 6)
    let f = r.fusion
    let mountErr = degrees(f.mounting.angle(to: mounting))
    let v = RobustStats.rms(r.visionErr), fu = RobustStats.rms(r.fusedErr)
    print(String(format: "fusion: aligned at t=%.1f s, quality %.3f, mounting error %.2f°, lag estimate %.1f ms (true 60), bias %.4f rad/s (true 0.0269)",
                 r.alignedAt ?? -1, f.alignmentQuality, mountErr, -f.imuTimeOffset * 1000, simd_length(f.gyroBias)))
    print(String(format: "fusion: head rotation RMS error vision %.2f° -> fused %.2f° (×%.1f)", v, fu, v / fu))
    #expect(f.isAligned)
    #expect(mountErr < 3)
    #expect(abs(f.imuTimeOffset + 0.06) < 0.015)
    #expect(fu < 0.6 * v)
    #expect(f.rotation(at: 19.9) != nil)
}

@Test func headPoseFusionDiagnosticSpeedsAgree() {
    // The diagnostics panel shows gyro and camera head speed side by side: once aligned they must follow each other.
    let mounting = simd_quatd(angle: radians(40), axis: simd_normalize(Vec3(0, 1, 1)))
    var pairs: [(gyro: Double, camera: Double)] = []
    let r = run(events(duration: 20, seed: 5, mounting: mounting, lag: 0.08), from: 6) { f, t in
        guard t > 8, let camera = f.visionSpeed, let gyro = f.gyroSpeed(endingAt: t - 1.0 / 30) else { return }
        pairs.append((degrees(gyro), degrees(camera)))
    }
    let diffs = pairs.map { abs($0.gyro - $0.camera) }.sorted()
    let correlation = RobustStats.correlation(pairs.map(\.gyro), pairs.map(\.camera))
    print(String(format: "fusion diagnostics: %d pairs, gyro vs camera speed median |Δ| %.1f°/s, correlation %.3f, lag %.0f ms (true 80)",
                 pairs.count, diffs[diffs.count / 2], correlation, -r.fusion.imuTimeOffset * 1000))
    #expect(r.fusion.isAligned)
    #expect(pairs.count > 300)
    #expect(diffs[diffs.count / 2] < 8)
    #expect(correlation > 0.8)
    #expect(r.fusion.lastIMUVisionTime != nil)
}

@Test func headPoseFusionWithoutIMUPassesVisionThrough() {
    var f = HeadPoseFusion()
    var rng = SimRNG(seed: 4)
    var identical = true
    var stillSeen = false
    for k in 0..<120 {
        let t = Double(k) / 30
        let q = simd_normalize(headQuat(yaw: 0.1, pitch: -0.05) * simd_quatd(rotationVector: rng.gauss3(radians(0.5))))
        let out = f.addVision(rotation: q, timestamp: t)
        identical = identical && simd_length(out.vector - q.vector) < 1e-12
        if k > 30 && f.isHeadStill { stillSeen = true }
    }
    #expect(identical && !f.isAligned)
    #expect(stillSeen)
    // Moving head (vision only): not still.
    for k in 120..<180 { _ = f.addVision(rotation: trueHead(Double(k) / 30), timestamp: Double(k) / 30) }
    print(String(format: "fusion (vision only): still-head speed estimate < %.2f rad/s threshold, moving head %.2f rad/s", f.configuration.stillThreshold, f.angularSpeed))
    #expect(!f.isHeadStill)
}

@Test func headPoseFusionFollowsCameraMove() {
    let mounting = simd_quatd(angle: radians(40), axis: simd_normalize(Vec3(0.3, 1, -0.2)))
    // At t = 12 s the lid tilts by 5° (camera rotates about its x axis).
    let tilt = simd_quatd(angle: radians(5), axis: Vec3(1, 0, 0))
    let evs = events(duration: 14, seed: 8, mounting: mounting, lag: 0.03, camera: { $0 >= 12 ? tilt : .identity })
    func errorAfterMove(note: Bool) -> Double {
        var noted = false
        let r = run(evs, from: 12.4) { f, t in
            if note && !noted && t >= 12 { f.noteCameraMoved(); noted = true }
        }
        return RobustStats.mean(Array(r.fusedErr.prefix(4))) // 0.4–0.5 s after the move
    }
    let with = errorAfterMove(note: true), without = errorAfterMove(note: false)
    print(String(format: "fusion: 5° camera tilt, error 0.4–0.5 s later: %.2f° with noteCameraMoved(), %.2f° without", with, without))
    #expect(with < 1.0)
    #expect(with < without)
}

@Test func headPoseFusionSurvivesIMUGap() {
    let mounting = simd_quatd(angle: radians(70), axis: simd_normalize(Vec3(1, -2, 0.5)))
    // AirPods stop delivering samples for 3.5 s (Bluetooth blip), then resume.
    let gap = 10.0..<13.5
    let evs = events(duration: 26, seed: 5, mounting: mounting, lag: 0.06).filter {
        if case .imu(let ts, _) = $0.event { return !gap.contains(ts) }
        return true
    }
    var f = HeadPoseFusion()
    var alignedBeforeGap = false, lostDuringGap = false, imuDuringGap = false
    var gapDeviation = 0.0
    var realignedAt: Double?
    var visionErr: [Double] = [], fusedErr: [Double] = []
    for e in evs {
        switch e.event {
        case .imu(let ts, let w): f.addIMU(rotationRate: w, timestamp: ts)
        case .vision(let t, let q):
            let fused = f.addVision(rotation: q, timestamp: t)
            if t < gap.lowerBound { alignedBeforeGap = f.isAligned }
            // (Vision frames arrive 45 ms late, so the last frames before 13.5 s already see resumed samples.)
            if t >= gap.lowerBound + 0.7 && t < gap.upperBound - 0.15 {
                lostDuringGap = lostDuringGap || !f.isAligned
                imuDuringGap = imuDuringGap || f.hasIMU
                gapDeviation = max(gapDeviation, degrees(fused.angle(to: q)))
            }
            if t >= gap.upperBound && f.isAligned && realignedAt == nil { realignedAt = t }
            if t >= 20 {
                visionErr.append(degrees(q.angle(to: e.truth)))
                fusedErr.append(degrees(fused.angle(to: e.truth)))
            }
        }
    }
    let v = RobustStats.rms(visionErr), fu = RobustStats.rms(fusedErr)
    print(String(format: "fusion: 3.5 s IMU gap: aligned before %@, lost during %@, max fused-vs-vision deviation in gap %.3f°, re-aligned %.1f s after resume, RMS vision %.2f° -> fused %.2f°",
                 "\(alignedBeforeGap)", "\(lostDuringGap)", gapDeviation, (realignedAt ?? .nan) - gap.upperBound, v, fu))
    #expect(alignedBeforeGap)
    #expect(lostDuringGap && !imuDuringGap)
    #expect(gapDeviation < 1e-6) // vision passes straight through during the gap
    #expect(realignedAt != nil && realignedAt! < gap.upperBound + 4)
    #expect(f.isAligned && f.imuResets == 1)
    #expect(fu < 0.6 * v)
}

@Test func headPoseFusionRealignsWithRepeatedCameraMoves() {
    let mounting = simd_quatd(angle: radians(40), axis: simd_normalize(Vec3(0.3, 1, -0.2)))
    // Lid jitter: noteCameraMoved() every 0.7 s for the whole run.
    var nextNote = 0.0
    let r = run(events(duration: 20, seed: 9, mounting: mounting, lag: 0.03), from: 12) { f, t in
        if t >= nextNote { f.noteCameraMoved(); nextNote = t + 0.7 }
    }
    let v = RobustStats.rms(r.visionErr), fu = RobustStats.rms(r.fusedErr)
    print(String(format: "fusion: noteCameraMoved() every 0.7 s: aligned at t=%.1f s, RMS vision %.2f° -> fused %.2f°", r.alignedAt ?? -1, v, fu))
    #expect(r.alignedAt != nil && r.fusion.isAligned)
    #expect(fu < v)
}

// MARK: - Lid FOV solver

private struct LidSweep {
    var L = 207.0
    var rho = 620.0
    var phi = radians(33)
    var f = 1000.0
    var cy = 540.0

    func sample(theta: Double, eyeOffset: Vec2 = .zero) -> (v: Double, d: Double) {
        // Eye in (toward-user, up) coordinates relative to the hinge.
        let e = Vec2(rho * cos(phi), rho * sin(phi)) + eyeOffset
        let p = L * Vec2(cos(theta), sin(theta))
        let yAxis = -Vec2(cos(theta), sin(theta)), zAxis = Vec2(sin(theta), -cos(theta))
        let yc = simd_dot(e - p, yAxis), zc = simd_dot(e - p, zAxis)
        return (cy + f * yc / zc, f * 11.7 / zc)
    }
}

private func buildSolver(_ sweep: LidSweep, from a0: Double, to a1: Double, n: Int = 150, integer: Bool, irisNoise: Double,
                         seed: UInt64 = 1, headMotion: Double = 0, dequantize: Bool = true) -> LidFOVSolver {
    var rng = SimRNG(seed: seed)
    var s = LidFOVSolver(screen: .macBookPro14)
    s.dequantize = dequantize
    // These are single monotone passes without sensor lag; the multi-pass behaviour is covered in LidSweepTests.
    s.minPasses = 1
    s.estimatesLag = false
    for i in 0..<n {
        let u = Double(i) / Double(n - 1)
        let deg = a0 + (a1 - a0) * (u - 0.04 * sin(2 * .pi * u)) // slightly uneven speed
        let wobble = headMotion * Vec2(sin(2 * .pi * 3.3 * u), cos(2 * .pi * 2.1 * u))
        let m = sweep.sample(theta: radians(deg), eyeOffset: wobble)
        s.add(lidAngleDegrees: integer ? deg.rounded() : deg, eyeImageY: m.v + rng.gauss(0.5),
              irisDiameterPx: m.d * (1 + rng.gauss(irisNoise)), timestamp: Double(i) / 30)
    }
    return s
}

@Test func lidFOVSolverRecoversFocalLength() {
    let sweep = LidSweep()
    #expect(abs(LidFOVSolver(screen: .macBookPro14).hingeToCameraMM - sweep.L) < 1e-9)
    let exact = buildSolver(sweep, from: 96, to: 114, integer: false, irisNoise: 0).solve(imageHeight: 1080, cy: 540, imageWidth: 1920)
    #expect(exact != nil)
    if let e = exact {
        print(String(format: "lid FOV: noiseless f = %.1f px (true 1000, %.2f%%), hFOV %.1f°, eye depth %.0f mm, residual %.2f mm",
                     e.focalLengthPx, 100 * (e.focalLengthPx / 1000 - 1), e.horizontalFOVDegrees, e.eyeDistanceMM, e.residualMM))
        #expect(abs(e.focalLengthPx / 1000 - 1) < 0.03)
    }
    var errs: [Double] = [], rawErrs: [Double] = []
    for seed in UInt64(1)...20 {
        if let s = buildSolver(sweep, from: 96, to: 110, integer: true, irisNoise: 0.02, seed: seed).solve(imageHeight: 1080, cy: 540, imageWidth: 1920) {
            errs.append(100 * abs(s.focalLengthPx / 1000 - 1))
        } else { errs.append(100) }
        if let s = buildSolver(sweep, from: 96, to: 110, integer: true, irisNoise: 0.02, seed: seed, dequantize: false).solve(imageHeight: 1080, cy: 540, imageWidth: 1920) {
            rawErrs.append(100 * abs(s.focalLengthPx / 1000 - 1))
        } else { rawErrs.append(100) }
    }
    print(String(format: "lid FOV: 14° sweep, integer angles, 2%% iris noise, 0.5 px eye noise, 20 runs: f error mean %.2f%%, max %.2f%% (without de-quantisation: mean %.2f%%, max %.2f%%)",
                 RobustStats.mean(errs), errs.max()!, RobustStats.mean(rawErrs), rawErrs.max()!))
    #expect(errs.max()! < 3)
}

@Test func lidFOVSolverRefusesBadSweeps() {
    let sweep = LidSweep()
    let small = buildSolver(sweep, from: 100, to: 108, integer: true, irisNoise: 0.02).solve(imageHeight: 1080, cy: 540)
    #expect(small == nil)
    let moving = buildSolver(sweep, from: 96, to: 114, integer: true, irisNoise: 0.02, headMotion: 25)
    let movingResult = moving.solve(imageHeight: 1080, cy: 540, imageWidth: 1920)
    print("lid FOV: sweep with ±25 mm head motion -> \(movingResult.map { String(format: "f=%.0f residual %.1f mm", $0.focalLengthPx, $0.residualMM) } ?? "refused")")
    #expect(movingResult == nil)
    let few = buildSolver(sweep, from: 96, to: 114, n: 10, integer: false, irisNoise: 0).solve(imageHeight: 1080, cy: 540)
    #expect(few == nil)
}
