import Foundation
import Testing
import simd
@testable import SightlineCore

// Realistic lid-sweep simulation: 30 fps camera, lid moved back and forth by hand, integer lid sensor polled at
// 10 Hz with a delay, noisy eye row and iris size, a slowly drifting head that leans in when the screen tilts away.

private struct SweepConfig {
    var fovDegrees = 68.0
    var seed: UInt64 = 1
    var low = 95.0
    var high = 115.0
    /// Back-and-forth cycles after the initial hold; nil picks 2, 2.5 or 3 from the seed.
    var cycles: Double?
    var duration = 20.0
    var eyeRowNoisePx = 1.5
    var irisNoise = 0.03
    var driftMM = 3.0
    /// Lean toward the screen at the far end of the tilt, mm.
    var leanMM = 3.0
    /// A step of the head position at `shiftTime` (toward-user, up), mm.
    var shift = Vec2.zero
    var shiftTime = 10.0
    var outlierRate = 0.01
}

private struct SimulatedSweep {
    var solver: LidFOVSolver
    var f: Double
    var lag: Double
}

private func simulate(_ c: SweepConfig) -> SimulatedSweep {
    var rng = SimRNG(seed: c.seed &* 7919)
    let L = LidFOVSolver(screen: .macBookPro14).hingeToCameraMM
    let f = 960 / tan(radians(c.fovDegrees) / 2)
    let cy = 540.0
    func camera(_ theta: Double) -> (p: Vec2, y: Vec2, z: Vec2) {
        (L * Vec2(cos(theta), sin(theta)), -Vec2(cos(theta), sin(theta)), Vec2(sin(theta), -cos(theta)))
    }
    // Eye 450–650 mm in front of the camera, a little above or below its axis, with the lid at 105°.
    let ref = camera(radians(105))
    let eye0 = ref.p + rng.uniform(450, 650) * ref.z + rng.uniform(-40, 60) * ref.y

    let lag = rng.uniform(0.1, 0.4)
    let cycles = c.cycles ?? [2, 2.5, 3][Int(c.seed % 3)]
    let lo = c.low + rng.uniform(-1, 1), hi = c.high + rng.uniform(-2, 2)
    let hold = 1.5, warpPhase = rng.uniform(0, 2 * .pi)
    let driftPeriods = (rng.uniform(15, 40), rng.uniform(15, 40)), driftPhases = (rng.uniform(0, 6.3), rng.uniform(0, 6.3))
    func lid(_ t: Double) -> Double {
        guard t > hold else { return lo }
        let s = (t - hold) / (c.duration - hold)
        let w = s + 0.02 * sin(2 * .pi * 1.7 * s + warpPhase) // uneven hand speed
        return lo + (hi - lo) * 0.5 * (1 - cos(2 * .pi * cycles * w))
    }
    func head(_ t: Double, _ theta: Double) -> Vec2 {
        let drift = c.driftMM * Vec2(sin(2 * .pi * t / driftPeriods.0 + driftPhases.0), sin(2 * .pi * t / driftPeriods.1 + driftPhases.1))
        let lean = -c.leanMM * max(0, (theta - lo) / max(hi - lo, 1)) * Vec2(1, 0.3)
        let step = c.shift * max(0, min(1, (t - c.shiftTime) / 0.5))
        return eye0 + drift + lean + step
    }

    var solver = LidFOVSolver(screen: .macBookPro14)
    let pollPhase = rng.uniform(0, 0.1)
    var held = lid(0).rounded()
    var nextPoll = pollPhase
    for k in 0..<Int(c.duration * 30) {
        let t = Double(k) / 30 + rng.uniform(-0.002, 0.002)
        while nextPoll <= t { held = lid(nextPoll - lag).rounded(); nextPoll += 0.1 }
        let theta = lid(t)
        let cam = camera(radians(theta))
        let e = head(t, theta) - cam.p
        let yc = simd_dot(e, cam.y), zc = simd_dot(e, cam.z)
        var v = cy + f * yc / zc + rng.gauss(c.eyeRowNoisePx)
        var d = f * Anthropometry.irisDiameterMM / zc * (1 + rng.gauss(c.irisNoise))
        if rng.uniform(0, 1) < c.outlierRate {
            v += rng.uniform(10, 30) * (rng.uniform(0, 1) < 0.5 ? -1 : 1)
            d *= 1 + rng.uniform(0.15, 0.3) * (rng.uniform(0, 1) < 0.5 ? -1 : 1)
        }
        solver.add(lidAngleDegrees: held, eyeImageY: v, irisDiameterPx: d, timestamp: 1000 + t)
    }
    return SimulatedSweep(solver: solver, f: f, lag: lag)
}

private func percentile(_ x: [Double], _ p: Double) -> Double {
    guard !x.isEmpty else { return .nan }
    let s = x.sorted()
    return s[min(s.count - 1, Int((p * Double(s.count - 1)).rounded()))]
}

@Test func lidSweepRealisticSimulation() {
    var accepted = 0, total = 0, within4 = 0, covered = 0
    var lagErrors: [Double] = []
    for fov in [60.0, 68, 80, 95] {
        var errs: [Double] = [], sigmas: [Double] = [], failures: [String] = []
        for seed in UInt64(1)...12 {
            let sim = simulate(SweepConfig(fovDegrees: fov, seed: seed))
            let a = sim.solver.analyse(imageHeight: 1080, cy: 540, imageWidth: 1920)
            total += 1
            guard let s = a.solution else {
                // A refused sweep tells the user to keep going: one more back-and-forth should then be accepted.
                let longer = simulate(SweepConfig(fovDegrees: fov, seed: seed, cycles: [2, 2.5, 3][Int(seed % 3)] + 1, duration: 27))
                let b = longer.solver.analyse(imageHeight: 1080, cy: 540, imageWidth: 1920)
                failures.append("[then with one more cycle: \(b.failure?.rawValue ?? "accepted") " + (b.estimate.map { String(format: "err %.2f%% σ %.2f%%", 100 * ($0.focalLengthPx / longer.f - 1), 100 * $0.relativeUncertainty) } ?? "") + "] ")
                failures.append("\(seed):\(a.failure?.rawValue ?? "?") passes \(a.passCount) " + (a.estimate.map { String(format: "err %.2f%% σ %.2f%% formal %.2f%% jk %.2f%% res %.2f px", 100 * ($0.focalLengthPx / sim.f - 1), 100 * $0.relativeUncertainty, 100 * $0.formalUncertainty, 100 * ($0.jackknifeUncertainty ?? -1), $0.residualPx) } ?? "")); continue }
            accepted += 1
            let err = s.focalLengthPx / sim.f - 1
            errs.append(100 * abs(err)); sigmas.append(100 * s.relativeUncertainty)
            if abs(err) <= 0.04 { within4 += 1 }
            if abs(err) <= 2 * s.relativeUncertainty { covered += 1 }
            lagErrors.append(abs(s.lagSeconds - sim.lag))
        }
        print(String(format: "lid sweep %.0f°: accepted %d/12, |f error| median %.2f%%, p90 %.2f%%, max %.2f%%; reported σ median %.2f%%; refused: %@",
                     fov, errs.count, percentile(errs, 0.5), percentile(errs, 0.9), errs.max() ?? .nan, percentile(sigmas, 0.5),
                     failures.joined(separator: ",")))
    }
    print(String(format: "lid sweep: accepted %d/%d, within 4%%: %d/%d, |error| ≤ 2σ: %d/%d, lag error median %.3f s, max %.3f s",
                 accepted, total, within4, accepted, covered, accepted, percentile(lagErrors, 0.5), lagErrors.max() ?? .nan))
    #expect(Double(accepted) >= 0.8 * Double(total))
    #expect(Double(within4) >= 0.9 * Double(accepted))
}

@Test func lidSweepNeedsMoreTiltForSmallSpan() {
    let sim = simulate(SweepConfig(seed: 3, low: 100, high: 105))
    let a = sim.solver.analyse(imageHeight: 1080, cy: 540, imageWidth: 1920)
    print("lid sweep, ~5° span: span \(a.angleSpanDegrees)°, failure \(a.failure?.rawValue ?? "none")")
    #expect(a.failure == .needsMoreTilt)
    #expect(a.solution == nil)
}

@Test func lidSweepSinglePassNeedsMorePasses() {
    let sim = simulate(SweepConfig(seed: 2, cycles: 0.5, duration: 6))
    let a = sim.solver.analyse(imageHeight: 1080, cy: 540, imageWidth: 1920)
    #expect(a.failure == .needsMorePasses)
}

@Test func lidSweepHeadShiftIsNotConfidentlyWrong() {
    var lines: [String] = []
    for (name, shift) in [("up 40 mm", Vec2(0, 40)), ("down 40 mm", Vec2(0, -40)), ("toward screen 40 mm", Vec2(-40, 0)),
                          ("away 40 mm", Vec2(40, 0))] {
        for seed in UInt64(1)...4 {
            let sim = simulate(SweepConfig(seed: seed, shift: shift, shiftTime: 9 + Double(seed)))
            let a = sim.solver.analyse(imageHeight: 1080, cy: 540, imageWidth: 1920)
            let err = a.estimate.map { $0.focalLengthPx / sim.f - 1 }
            lines.append("\(name) seed \(seed): \(a.failure?.rawValue ?? "accepted") error \(err.map { String(format: "%+.1f%%", 100 * $0) } ?? "-") σ \(a.estimate.map { String(format: "%.1f%%", 100 * $0.relativeUncertainty) } ?? "-")")
            if a.solution != nil, let err { #expect(abs(err) < 0.04) }
        }
    }
    print("lid sweep with a 40 mm head shift:\n  " + lines.joined(separator: "\n  "))
}

@Test func lidSweepCSVRoundTrip() throws {
    let sim = simulate(SweepConfig(seed: 5))
    let text = sim.solver.csv(imageWidth: 1920, imageHeight: 1080)
    #expect(text.contains(LidFOVSolver.csvHeader))
    let loaded = try #require(LidFOVSolver.load(csv: text))
    #expect(loaded.solver.samples.count == sim.solver.samples.count)
    #expect(loaded.imageWidth == 1920 && loaded.imageHeight == 1080)
    let a = sim.solver.solve(imageHeight: 1080, cy: 540, imageWidth: 1920)
    let b = loaded.solver.solve(imageHeight: loaded.imageHeight, cy: loaded.imageHeight / 2, imageWidth: loaded.imageWidth)
    if let a, let b { #expect(abs(a.focalLengthPx / b.focalLengthPx - 1) < 0.002) } else { #expect(Bool(false)) }
}

@Test func lidSweepPassSegmentation() {
    let a = (0..<300).map { 105 - 10 * cos(2 * .pi * Double($0) / 100) }
    let p = LidFOVSolver.passes(a, hysteresis: 1.5)
    #expect(p.count == 6)
}
