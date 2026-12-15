import Foundation
import Testing
import simd
@testable import SightlineCore

private let screen = ScreenGeometry.macBookPro14
private let distance = 600.0
private let mmPerDeg = distance * tan(radians(1))

@Test func gazeFilterFixationSaccadeOutlierBlink() {
    var rng = SimRNG(seed: 5)
    var f = GazeFilter(screen: screen)
    var t = 0.0
    func step(_ raw: Vec2?, closed: Bool = false) -> GazeSample {
        defer { t += 1.0 / 30 }
        return f.update(timestamp: t, rawMM: raw, eyesClosed: closed, confidence: 0.9, viewingDistanceMM: distance)!
    }
    func noisy(_ p: Vec2, _ sigmaDeg: Double = 1) -> Vec2 { p + Vec2(rng.gauss(sigmaDeg), rng.gauss(sigmaDeg)) * mmPerDeg }

    // 1. Fixation noise.
    let a = Vec2(90, 80)
    var rawDev: [Double] = [], outDev: [Double] = []
    var last: GazeSample!
    for k in 0..<300 {
        let r = noisy(a)
        last = step(r)
        if k >= 30 { rawDev.append(simd_distance(r, a) / mmPerDeg); outDev.append(simd_distance(last.pointMM, a) / mmPerDeg) }
    }
    let factor = RobustStats.rms(rawDev) / RobustStats.rms(outDev)
    print(String(format: "filter: fixation RMS raw %.2f° -> filtered %.2f° (noise reduction ×%.1f, smoothing %.1f, measured noise %.2f°/axis)",
                 RobustStats.rms(rawDev), RobustStats.rms(outDev), factor, f.configuration.smoothing, f.noiseDegrees))
    #expect(factor > 3)
    #expect(last.isFixation && last.fixationDuration > 5)

    // 2. Saccades of several sizes: frames until the output is within 1.5° of the new target.
    var latencies: [String] = []
    var from = a
    for (i, amp) in [15.0, 8.0, 5.0].enumerated() {
        let to = from + Vec2(i % 2 == 0 ? amp : -amp, 0) * mmPerDeg
        var latency = -1
        for k in 0..<20 {
            let s = step(noisy(to))
            if latency < 0 && simd_distance(s.pointMM, to) < 1.5 * mmPerDeg { latency = k }
        }
        for _ in 0..<40 { _ = step(noisy(to)) }
        latencies.append(String(format: "%.0f°: %d", amp, latency))
        if amp >= 8 { #expect(latency >= 0 && latency <= 2) }
        from = to
    }
    print("filter: saccade latency in frames after the first frame on the new target (0 = same frame) " + latencies.joined(separator: ", "))

    // 3. Single-frame outlier during a fixation.
    let settled = step(noisy(from)).pointMM
    let spike = step(from + Vec2(8, 3) * mmPerDeg).pointMM
    let after = step(noisy(from)).pointMM
    let spikeDeg = simd_distance(spike, settled) / mmPerDeg
    print(String(format: "filter: 8.5° single-frame outlier moved the output by %.2f° (next frame %.2f°)", spikeDeg, simd_distance(after, settled) / mmPerDeg))
    #expect(spikeDeg < 0.3)
    #expect(simd_distance(after, settled) / mmPerDeg < 0.5)

    // 4. Blink: closed for 5 frames, then 2 reopening frames with garbage, then normal.
    let before = step(noisy(from)).pointMM
    var maxMove = 0.0
    for _ in 0..<5 { maxMove = max(maxMove, simd_distance(step(from + Vec2(0, 20) * mmPerDeg, closed: true).pointMM, before)) }
    for _ in 0..<2 { maxMove = max(maxMove, simd_distance(step(from + Vec2(3, 10) * mmPerDeg).pointMM, before)) }
    print(String(format: "filter: max output movement during blink + 2 reopening frames: %.3f°", maxMove / mmPerDeg))
    #expect(maxMove / mmPerDeg < 0.01)

    // 5. False saccades during a long, noisy (1.5°) fixation.
    var g = GazeFilter(screen: screen)
    var jumps = 0
    var prev: Vec2?
    for k in 0..<900 {
        let out = g.update(timestamp: Double(k) / 30, rawMM: noisy(a, 1.5), viewingDistanceMM: distance)!.pointMM
        if let p = prev, simd_distance(p, out) > 1.5 * mmPerDeg { jumps += 1 }
        prev = out
    }
    print("filter: output jumps > 1.5° during 30 s of 1.5° RMS fixation noise: \(jumps)")
    #expect(jumps <= 1)
}

@Test func oneEuroFilterTracksConstantAndStep() {
    var f = OneEuroFilter(minCutoff: 1, beta: 0.05)
    var y = 0.0
    for k in 0..<60 { y = f.filter(k < 30 ? 1 : 3, timestamp: Double(k) / 30) }
    #expect(abs(y - 3) < 0.05)
    var g = OneEuroFilter2D(minCutoff: 1, beta: 0)
    var v = Vec2.zero
    for k in 0..<90 { v = g.filter(Vec2(2, -1), timestamp: Double(k) / 30) }
    #expect(simd_distance(v, Vec2(2, -1)) < 1e-9)
}

@Test func onlineRefinerConvergesGatesAndAdapts() {
    var rng = SimRNG(seed: 9)
    let eye = Vec3(0, 30, 580)
    var bias = Vec2(radians(-1.5), radians(2.0)) // actual = predicted + bias
    func click(_ r: inout OnlineRefiner, _ t: Double, offset: Vec2 = .zero) -> Bool {
        let p = Vec2(rng.uniform(10, 290), rng.uniform(10, 185))
        let actual = screen.angles(from: eye, toScreenMM: p)
        let predicted = GazeAngles(pitch: actual.pitch - bias.x - offset.x + radians(rng.gauss(0.5)),
                                   yaw: actual.yaw - bias.y - offset.y + radians(rng.gauss(0.5)))
        return r.addEvidence(predicted: predicted, actual: actual, at: p, timestamp: t)
    }
    func error(_ r: OnlineRefiner) -> Double {
        var e: [Double] = []
        for _ in 0..<50 {
            let p = Vec2(rng.uniform(10, 290), rng.uniform(10, 185))
            let actual = screen.angles(from: eye, toScreenMM: p)
            let predicted = GazeAngles(pitch: actual.pitch - bias.x, yaw: actual.yaw - bias.y)
            e.append(degrees(r.apply(predicted, at: p).angle(to: actual)))
        }
        return RobustStats.mean(e)
    }
    var r = OnlineRefiner(screenSizeMM: screen.sizeMM)
    let initial = error(r)
    var t = 0.0
    var errAt: [Int: Double] = [:]
    for k in 1...30 { _ = click(&r, t); t += 4; if [5, 10, 30].contains(k) { errAt[k] = error(r) } }
    print(String(format: "refiner: bias 2.5° -> error after 5/10/30 clicks: %.2f° / %.2f° / %.2f° (initial %.2f°)", errAt[5]!, errAt[10]!, errAt[30]!, initial))
    #expect(errAt[30]! < 0.35)

    let snapshot = r
    let accepted = click(&r, t, offset: Vec2(radians(12), radians(-9)))
    print("refiner: 15° outlier click accepted = \(accepted), rejected count \(r.rejectedCount)")
    #expect(!accepted)
    var decayed = snapshot
    decayed.advance(to: t)
    #expect(r.bias == decayed.bias)

    // The lid moved: the bias jumps by ~1.8°. With contextChanged() the refiner adapts faster.
    bias += Vec2(radians(1.0), radians(-1.5))
    var withContext = r, without = r
    withContext.contextChanged(at: t)
    var rngCopy = rng
    for _ in 0..<4 { _ = click(&withContext, t); t += 4 }
    rng = rngCopy
    t -= 16
    for _ in 0..<4 { _ = click(&without, t); t += 4 }
    rngCopy = rng
    let ew = error(withContext), eo = error(without)
    print(String(format: "refiner: after a 1.8° jump and 4 clicks: %.2f° with contextChanged(), %.2f° without", ew, eo))
    #expect(ew < eo)
    #expect(ew < 0.6)

    // Codable round trip.
    let data = try! JSONEncoder().encode(r)
    #expect(try! JSONDecoder().decode(OnlineRefiner.self, from: data) == r)
}
