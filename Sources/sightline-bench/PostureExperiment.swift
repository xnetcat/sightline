// `sightline-bench session <A> <B> --posture <B-later>`: does the calibration hold at a posture it never saw?
// Fit on B's base dots, test on the refinement targets the user looked at later from another position (13 cm further
// back, head lower in the camera frame, chin up). Variants change the assumed geometry (depth scale, lateral scale,
// camera tilt, camera offset) or the fit; the upper bound adds some later targets to the fit.

import Foundation
import SightlineCore
import simd

/// A change of the physical model, applied to fit and test data alike.
struct PostureGeometry {
    var depthScale = 1.0
    var lateralScale = 1.0
    var tiltDegrees = 0.0
    var cameraDY = 0.0
    var cameraDZ = 0.0
    /// True focal length / assumed, applied the way the pipeline would see it: z scales, x and y do not (they come
    /// from the iris size), and every camera-frame direction derived from the face's image position (network gaze
    /// de-normalisation, head rotation) turns with the face's viewing ray.
    var focal = 1.0

    func observation(_ o: FaceObservation) -> FaceObservation {
        var o = o
        if focal != 1 {
            let d = simd_normalize(o.headPosition)
            let p = Vec3(o.headPosition.x, o.headPosition.y, focal * o.headPosition.z)
            let q = simd_quatd(from: d, to: simd_normalize(p))
            if let n = o.networkGaze { o.networkGaze = GazeAngles(vector: q.act(n.vector)) }
            o.headRotation = q * o.headRotation
            let zs = Vec3(1, 1, focal)
            o.headPosition *= zs; o.eyeLeft *= zs; o.eyeRight *= zs
        }
        let s = Vec3(depthScale * lateralScale, depthScale * lateralScale, depthScale)
        o.headPosition *= s; o.eyeLeft *= s; o.eyeRight *= s
        return o
    }

    func screen(_ base: ScreenGeometry) -> ScreenGeometry {
        guard tiltDegrees != 0 || cameraDY != 0 || cameraDZ != 0 else { return base }
        let t = radians(tiltDegrees), c = cos(t), s = sin(t)
        let rx = simd_double3x3([Vec3(1, 0, 0), Vec3(0, c, s), Vec3(0, -s, c)])
        let r0 = simd_double3x3([Vec3(-1, 0, 0), Vec3(0, 1, 0), Vec3(0, 0, -1)])
        var g = base
        g.pose = ScreenPose(rotation: rx * r0, translation: rx * Vec3(base.cameraMM.x, -(base.cameraMM.y + cameraDY), cameraDZ))
        return g
    }
}

struct PostureScore {
    var target = Double.nan, frame = Double.nan, dx = Double.nan, dy = Double.nan, n = 0
    var text: String { String(format: "%4.2f° fr %4.2f° (%+4.0f,%+4.0f pt) [%d]", target, frame, dx, dy, n) }
}

func postureScore(_ model: GazeModel, _ samples: [CalibrationRunSample], _ screen: ScreenGeometry) -> PostureScore {
    guard !samples.isEmpty else { return PostureScore() }
    let cs = samples.map { CalibrationSample(observation: $0.observation, targetMM: screen.mm(fromPoints: $0.targetPoint), targetID: $0.targetID) }
    let ev = GazeCalibrator.evaluate(model: model, samples: cs, screen: screen)
    var dx = 0.0, dy = 0.0, n = 0.0
    for t in ev.targets {
        guard let p = t.meanPredictedMM else { continue }
        let d = screen.points(fromMM: p) - screen.points(fromMM: t.targetMM)
        dx += d.x; dy += d.y; n += 1
    }
    var fr = 0.0, fn = 0.0
    for s in cs where !s.observation.eyesClosed {
        let l = screen.angles(from: s.observation.headPosition, toScreenMM: s.targetMM)
        fr += degrees(model.predictAngles(s.observation).angle(to: l)); fn += 1
    }
    return PostureScore(target: ev.meanErrorDegrees, frame: fr / max(fn, 1), dx: dx / max(n, 1), dy: dy / max(n, 1), n: ev.targets.count)
}

/// Geometry-invariant score: the on-screen prediction made under a changed geometry (`t`, transformed samples and
/// screen) judged as an angle from the eye position of the original data (`o`, same samples untransformed), so a
/// depth change cannot shrink the error just by moving the eye away. Per target: mean predicted screen point.
func invariantScore(_ model: GazeModel, _ t: [CalibrationRunSample], _ ts: ScreenGeometry,
                    _ o: [CalibrationRunSample], _ os: ScreenGeometry) -> PostureScore {
    var order: [Int] = []
    var acc: [Int: (mm: Vec2, eye: Vec3, target: Vec2, n: Double)] = [:]
    var fr = 0.0, fn = 0.0
    for (a, b) in zip(t, o) where !a.observation.eyesClosed && a.observation.headPosition.z > 0 {
        let m = model.predictScreenMM(a.observation, screen: ts) ?? Vec2(.nan, .nan)
        guard m.x.isFinite else { continue }
        // The changed geometry's screen point, re-expressed on the original screen (same physical panel).
        let mm = os.screenMM(fromCameraPlanePoint: os.cameraPoint(fromScreenMM: m))
        let target = os.mm(fromPoints: b.targetPoint), eye = b.observation.headPosition
        fr += degrees(os.angles(from: eye, toScreenMM: mm).angle(to: os.angles(from: eye, toScreenMM: target))); fn += 1
        if acc[a.targetID] == nil { order.append(a.targetID) }
        var e = acc[a.targetID] ?? (.zero, .zero, target, 0)
        e.mm += mm; e.eye += eye; e.n += 1
        acc[a.targetID] = e
    }
    var errs: [Double] = [], dx = 0.0, dy = 0.0
    for id in order {
        let e = acc[id]!
        let mm = e.mm / e.n, eye = e.eye / e.n
        errs.append(degrees(os.angles(from: eye, toScreenMM: mm).angle(to: os.angles(from: eye, toScreenMM: e.target))))
        let d = os.points(fromMM: mm) - os.points(fromMM: e.target)
        dx += d.x / Double(order.count); dy += d.y / Double(order.count)
    }
    return PostureScore(target: errs.isEmpty ? .nan : errs.reduce(0, +) / Double(errs.count), frame: fr / max(fn, 1),
                        dx: dx, dy: dy, n: order.count)
}

struct PostureSet {
    var name: String
    var screen: ScreenGeometry
    var samples: [CalibrationRunSample]
    var previous: GazeModel

    func applying(_ g: PostureGeometry) -> PostureSet {
        var p = self
        p.screen = g.screen(screen)
        p.samples = samples.map { var s = $0; s.observation = g.observation(s.observation); return s }
        return p
    }
}

func postureSet(_ path: String) -> (PostureSet, CalibrationSession) {
    let s = try! CalibrationSession.load(URL(fileURLWithPath: path))
    let samples = s.samples().map { var x = $0; x.taught = false; return x }
    return (PostureSet(name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, screen: s.screen,
                       samples: samples, previous: s.previousModel), s)
}

private func pmean(_ x: [Double]) -> Double { x.isEmpty ? .nan : x.reduce(0, +) / Double(x.count) }

func runPostureExperiment(_ arguments: [String]) {
    var paths = arguments
    guard let i = paths.firstIndex(of: "--posture"), i + 1 < paths.count else { print("need --posture <later file>"); return }
    let laterPath = paths[i + 1]
    paths.removeSubrange(i...(i + 1))
    let sessions = paths.filter { !$0.hasPrefix("--") }.map { postureSet($0).0 }
    guard let b = sessions.last else { return }
    let (laterAll, laterSession) = postureSet(laterPath)
    let refined = Set(laterSession.refinedTargetIDs ?? [])
    let laterStill = PostureSet(name: "later", screen: laterAll.screen,
                                samples: laterAll.samples.filter { refined.contains($0.targetID) && $0.kind != .headSweep }, previous: b.previous)
    let laterSweep = PostureSet(name: "laterSweep", screen: laterAll.screen,
                                samples: laterAll.samples.filter { refined.contains($0.targetID) && $0.kind == .headSweep }, previous: b.previous)

    var before = CalibrationOptions()
    before.personalFeatureSet = .personal
    func fit(_ p: PostureSet, _ o: CalibrationOptions = .init(), extra: [CalibrationRunSample] = []) -> CalibrationRunResult? {
        try? CalibrationRun.run(samples: p.samples + extra, currentModel: p.previous, screen: p.screen, options: o)
    }

    // Per-target table: pose and signed pitch/yaw angular error (degrees), uncalibrated and B model.
    let bFit = fit(b, before)!
    let ref = { (s: [CalibrationRunSample]) -> Vec3 in
        let v = s.filter { $0.kind == .fit }.map { $0.observation.headYawPitchRoll * (180 / .pi) }
        return Vec3(RobustStats.median(v.map(\.x)), RobustStats.median(v.map(\.y)), RobustStats.median(v.map(\.z)))
    }(b.samples)
    print("== per target (B ref pose yaw \(String(format: "%+.1f", ref.x)) pitch \(String(format: "%+.1f", ref.y))): pose offset, head pos mm, signed error deg (pitch, yaw) uncal | B model")
    var rows: [(set: String, hp: Double, hy: Double, z: Double, py: Double, px: Double, ep: Double, ey: Double, mp: Double, my: Double, tp: Double, ty: Double)] = []
    for (label, set) in [("B", b), ("later", laterStill)] {
        var order: [Int] = []
        var by: [Int: [CalibrationRunSample]] = [:]
        for s in set.samples where s.kind != .headSweep && !s.observation.eyesClosed && s.observation.networkGaze != nil {
            if by[s.targetID] == nil { order.append(s.targetID) }
            by[s.targetID, default: []].append(s)
        }
        for id in order {
            let g = by[id]!
            var acc = [Double](repeating: 0, count: 11)
            for s in g {
                let o = s.observation
                let l = set.screen.angles(from: o.headPosition, toScreenMM: set.screen.mm(fromPoints: s.targetPoint))
                let u = o.networkGaze!, m = bFit.model.predictAngles(o)
                let h = o.headYawPitchRoll * (180 / .pi) - ref
                let v: [Double] = [h.y, h.x, o.headPosition.z, o.headPosition.y, o.headPosition.x,
                                   degrees(u.pitch - l.pitch), degrees(u.yaw - l.yaw), degrees(m.pitch - l.pitch), degrees(m.yaw - l.yaw),
                                   degrees(l.pitch), degrees(l.yaw)]
                for k in 0..<11 { acc[k] += v[k] / Double(g.count) }
            }
            rows.append((label, acc[0], acc[1], acc[2], acc[3], acc[4], acc[5], acc[6], acc[7], acc[8], acc[9], acc[10]))
            print(String(format: "   %@ %@ %3d: head p %+5.1f y %+5.1f | pos x %+4.0f y %+4.0f z %4.0f | label p %+5.1f y %+5.1f | uncal %+5.2f %+5.2f | B %+5.2f %+5.2f",
                         label.padding(toLength: 5, withPad: " ", startingAt: 0), g[0].kind.rawValue.prefix(3).description, id,
                         acc[0], acc[1], acc[4], acc[3], acc[2], acc[9], acc[10], acc[5], acc[6], acc[7], acc[8]))
        }
    }
    for set in ["B", "later"] {
        let r = rows.filter { $0.set == set }
        print(String(format: "   mean %@: head p %+5.1f, z %4.0f, pos y %+4.0f | uncal pitch err %+5.2f yaw %+5.2f | B model pitch %+5.2f yaw %+5.2f", set,
                     pmean(r.map(\.hp)), pmean(r.map(\.z)), pmean(r.map(\.py)), pmean(r.map(\.ep)), pmean(r.map(\.ey)), pmean(r.map(\.mp)), pmean(r.map(\.my))))
    }
    // Within-set regressions of the signed uncalibrated / B-model pitch error.
    func regress(_ x: [[Double]], _ y: [Double]) -> [Double] {
        let m = x[0].count
        var a = [Double](repeating: 0, count: m * m), bb = [Double](repeating: 0, count: m)
        for (xi, yi) in zip(x, y) { for r in 0..<m { bb[r] += xi[r] * yi; for c in 0..<m { a[r * m + c] += xi[r] * xi[c] } } }
        return SmallLinearAlgebra.ridgeSolve(a, n: m, penalty: [Double](repeating: 1e-9, count: m), rhs: [bb])?[0] ?? []
    }
    for set in ["B", "later", "all"] {
        let r = rows.filter { set == "all" || $0.set == set }
        for (name, ys) in [("uncal pitch", r.map(\.ep)), ("B pitch", r.map(\.mp))] {
            let c1 = regress(r.map { [1, $0.tp] }, ys)
            let c2 = regress(r.map { [1, $0.hp] }, ys)
            print(String(format: "   %@ %@ err: vs label pitch %+.3f °/°, vs head pitch %+.3f °/°", set, name, c1[1], c2[1]))
        }
    }

    // Baseline and geometric variants.
    func report(_ name: String, _ g: PostureGeometry, _ o: CalibrationOptions? = nil) {
        let o = o ?? before
        let bs = b.applying(g)
        guard let r = fit(bs, o) else { print("   \(name): fit failed"); return }
        let still = invariantScore(r.model, laterStill.applying(g).samples, bs.screen, laterStill.samples, b.screen)
        let sweep = invariantScore(r.model, laterSweep.applying(g).samples, bs.screen, laterSweep.samples, b.screen)
        var line = "   " + name.padding(toLength: 34, withPad: " ", startingAt: 0) + " later still " + still.text
        line += String(format: " | sweep %4.2f° fr %4.2f°", sweep.target, sweep.frame)
        for s in sessions {
            let ss = s.applying(g)
            let v = fit(ss, o)
            let val = { (x: PostureSet) in x.samples.filter { $0.kind == .validation } }
            let sc = v.map { invariantScore($0.measuredModel, val(ss), ss.screen, val(s), s.screen) } ?? PostureScore()
            line += String(format: " | %@ val %4.2f° (%+4.0f,%+4.0f)", String(s.name.suffix(6)), sc.target, sc.dx, sc.dy)
        }
        print(line)
    }
    print("== geometry variants with .personal (fit on B base, test on later targets; errors judged from the original eye position)")
    report("as shipped", PostureGeometry())
    for k in [0.8, 0.9, 1.1, 1.2, 1.3] { report("depth scale \(k)", PostureGeometry(depthScale: k)) }
    for m in [0.8, 0.9, 1.1, 1.2] { report("lateral scale \(m)", PostureGeometry(lateralScale: m)) }
    for t in [-6.0, -3, 3, 6] { report("camera tilt \(t)°", PostureGeometry(tiltDegrees: t)) }
    for d in [-30.0, -15, 15, 30] { report("camera y offset \(d) mm", PostureGeometry(cameraDY: d)) }
    for d in [-30.0, 30] { report("screen plane z offset \(d) mm", PostureGeometry(cameraDZ: d)) }
    for f in [0.8, 0.9, 1.1, 1.25] { report("focal length x\(f) (position only)", PostureGeometry(depthScale: f, lateralScale: 1 / f)) }
    for f in [0.8, 0.9, 1.1, 1.2, 1.25, 1.3, 1.4] { report("focal length x\(f) (faithful)", PostureGeometry(focal: f)) }
    for k in [1.1, 1.2, 1.3] { for m in [0.7, 0.8, 0.9] { report("depth x\(k) lateral x\(m)", PostureGeometry(depthScale: k, lateralScale: m)) } }
    if CommandLine.arguments.contains("--geometry-only") { return }

    // Held-out head sweeps (each predicted by the fit without it), mean per-frame error: the pose-change proxy.
    func heldOutSweeps(_ p: PostureSet, _ o: CalibrationOptions) -> Double {
        var errs: [Double] = []
        for id in Set(p.samples.filter { $0.kind == .headSweep }.map(\.targetID)).sorted() {
            guard let r = try? CalibrationRun.run(samples: p.samples.filter { $0.targetID != id }, currentModel: p.previous,
                                                  screen: p.screen, options: o) else { continue }
            for s in p.samples where s.targetID == id && !s.observation.eyesClosed {
                let l = p.screen.angles(from: s.observation.headPosition, toScreenMM: p.screen.mm(fromPoints: s.targetPoint))
                errs.append(degrees(r.model.predictAngles(s.observation).angle(to: l)))
            }
        }
        return pmean(errs)
    }
    func reportFit(_ name: String, _ o: CalibrationOptions) {
        guard let r = fit(b, o) else { print("   \(name): fit failed"); return }
        let still = postureScore(r.model, laterStill.samples, b.screen)
        let sweep = postureScore(r.model, laterSweep.samples, b.screen)
        var line = "   " + name.padding(toLength: 34, withPad: " ", startingAt: 0) + " later still " + still.text
        line += String(format: " | sweep %4.2f° fr %4.2f°", sweep.target, sweep.frame)
        func coef(_ m: GazeModel) -> String {
            let p = m.primary
            guard p.featureSet == .personalCameraRay else { return "" }
            return String(format: " [cam-dir coef p<-p %+.2f y<-y %+.2f p<-y %+.2f y<-p %+.2f]", p.weightsPitch[10] / p.scale[10], p.weightsYaw[11] / p.scale[11],
                          p.weightsPitch[11] / p.scale[11], p.weightsYaw[10] / p.scale[10])
        }
        line += coef(r.model)
        for s in sessions {
            let v = fit(s, o)
            line += String(format: " | %@ val %4.2f° held-out sweeps %4.2f°", String(s.name.suffix(6)), v?.accuracyDegrees ?? .nan, heldOutSweeps(s, o))
            line += v.map { coef($0.model) } ?? ""
            if CommandLine.arguments.contains("--no-sweep-check"), let ns = fit(PostureSet(name: s.name, screen: s.screen, samples: s.samples.filter { $0.kind != .headSweep }, previous: s.previous), o) {
                line += String(format: " noSweep val %4.2f°", ns.accuracyDegrees) + coef(ns.model)
            }
        }
        print(line)
    }
    print("== fit variants (fit on B base, test on later targets; A/B still validation; held-out sweep frames)")
    func opts(_ f: (inout CalibrationOptions) -> Void) -> CalibrationOptions { var o = CalibrationOptions(); f(&o); return o }
    let variants: [(String, CalibrationOptions)] = [
        ("before (.personal)", before),
        ("shipped (.personalCameraRay)", .init()),
        ("camera ray, zero-mean prior .52", opts { $0.cameraRayPriorMean = (0, 0); $0.cameraRayPriorSD = (0.52, 0.17) }),
        ("camera ray, mean .23 sd .09", opts { $0.cameraRayPriorSD = (0.09, 0.17) }),
        ("camera ray fixed at .23", opts { $0.cameraRayPriorSD = (0.006, 0.006) }),
    ]
    if !CommandLine.arguments.contains("--skip-fit") { for (name, o) in variants { reportFit(name, o) } }

    // Upper bound: B base + some later still targets in the fit, the rest tested.
    let laterIDs = Array(Set(laterStill.samples.map(\.targetID))).sorted()
    print("== upper bound: B base + n later targets (as fit dots), test the other later targets; 8 random splits each; B val = B's still validation with the augmented fit")
    for (name, o) in variants {
        print("   " + name)
        for n in [2, 4, 6, 12] {
            var errs: [Double] = [], frames: [Double] = [], dys: [Double] = [], base: [Double] = [], bval: [Double] = []
            var seed: UInt64 = 12345
            for _ in 0..<8 {
                var ids = laterIDs
                for j in stride(from: ids.count - 1, to: 0, by: -1) {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    ids.swapAt(j, Int((seed >> 33) % UInt64(j + 1)))
                }
                let train = Set(ids.prefix(n))
                let extra = laterStill.samples.filter { train.contains($0.targetID) }.map { var s = $0; s.kind = .fit; return s }
                guard let r = fit(b, o, extra: extra) else { continue }
                let sc = postureScore(r.model, laterStill.samples.filter { !train.contains($0.targetID) }, b.screen)
                errs.append(sc.target); frames.append(sc.frame); dys.append(sc.dy); bval.append(r.accuracyDegrees)
                base.append(postureScore(bFit.model, laterStill.samples.filter { !train.contains($0.targetID) }, b.screen).target)
            }
            print(String(format: "     n %2d: later held-out %4.2f° fr %4.2f° dy %+4.0f pt, B val %4.2f° (B-only on the same targets %4.2f°)",
                         n, pmean(errs), pmean(frames), pmean(dys), pmean(bval), pmean(base)))
        }
    }

    // Posture clusters of the later targets: data at one other posture, tested at the remaining ones.
    var clusters: [String: Set<Int>] = [:]
    for id in laterIDs {
        let g = laterStill.samples.filter { $0.targetID == id }
        let z = pmean(g.map(\.observation.headPosition.z)), y = pmean(g.map(\.observation.headPosition.y))
        clusters[z < 600 ? "close (z 450)" : y > 90 ? "far+low (y 125)" : "far (z 730)", default: []].insert(id)
    }
    print("== posture clusters: " + clusters.map { "\($0.key): \($0.value.count)" }.sorted().joined(separator: ", "))
    for (cname, ids) in clusters.sorted(by: { $0.key < $1.key }) {
        let test = laterStill.samples.filter { !ids.contains($0.targetID) }
        var line = "   train B + " + cname.padding(toLength: 16, withPad: " ", startingAt: 0)
        line += String(format: " test rest: B-only %4.2f°", postureScore(bFit.model, test, b.screen).target)
        for (name, o) in variants {
            let extra = laterStill.samples.filter { ids.contains($0.targetID) }.map { var s = $0; s.kind = .fit; return s }
            guard let r = fit(b, o, extra: extra) else { continue }
            let sc = postureScore(r.model, test, b.screen)
            let alone = fit(b, o).map { postureScore($0.model, test, b.screen).target } ?? .nan
            line += String(format: " | %@: %4.2f° (B-only %4.2f°) dy %+4.0f B val %4.2f°", String(name.prefix(24)), sc.target, alone, sc.dy, r.accuracyDegrees)
        }
        print(line)
    }
}
