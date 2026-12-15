// `sightline-bench session <A> <B> … --robust`: fit variants that limit or clean the head-sweep frames, scored on
// still validation (signed bias), leave-one-dot-out on still dots, held-out sweep frames at moderate pose, and
// cross-session (fit on one session, test on the other's still dots). Also a per-dot pose/bias table.

import Foundation
import SightlineCore
import simd

private struct RobustVariant {
    var name: String
    var options = CalibrationOptions()
    /// Extra filter on head-sweep frames: (pose offset from the still pose in degrees (yaw, pitch, roll), frame
    /// error under the session's no-sweep model in degrees) -> keep.
    var keepSweep: ((Vec3, Double) -> Bool)? = nil
}

private struct Prepped {
    var name: String
    var session: CalibrationSession
    var kinds: [Int: CalibrationDotKind]
    var refPose: Vec3
    /// Per frame (index into session.frames): pose offset, error under the no-sweep model (nan when unusable).
    var pose: [Vec3]
    var noSweepErr: [Double]
}

private func deg3(_ v: Vec3) -> Vec3 { v * (180 / .pi) }

private func prep(_ name: String, _ s: CalibrationSession) -> Prepped {
    let kinds = Dictionary(s.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    let still = s.frames.filter { $0.kept && kinds[$0.targetID] == .fit }.map { deg3($0.observation.headYawPitchRoll) }
    let ref = Vec3(RobustStats.median(still.map(\.x)), RobustStats.median(still.map(\.y)), RobustStats.median(still.map(\.z)))
    let noSweep = (try? CalibrationRun.run(samples: s.samples().filter { $0.kind != .headSweep }, currentModel: s.previousModel,
                                           screen: s.screen).measuredModel) ?? .uncalibrated
    var pose: [Vec3] = [], err: [Double] = []
    for f in s.frames {
        let o = f.observation
        pose.append(deg3(o.headYawPitchRoll) - ref)
        guard o.networkGaze != nil, !o.eyesClosed, o.headPosition.z > 0 else { err.append(.nan); continue }
        let label = s.screen.angles(from: o.headPosition, toScreenMM: s.screen.mm(fromPoints: f.targetPoint))
        err.append(degrees(noSweep.predictAngles(o).angle(to: label)))
    }
    return Prepped(name: name, session: s, kinds: kinds, refPose: ref, pose: pose, noSweepErr: err)
}

private func samples(_ p: Prepped, _ v: RobustVariant) -> [CalibrationRunSample] {
    p.session.frames.indices.compactMap { i in
        let f = p.session.frames[i]
        guard f.kept, let kind = p.kinds[f.targetID] else { return nil }
        if kind == .headSweep, let keep = v.keepSweep, !keep(p.pose[i], p.noSweepErr[i]) { return nil }
        return CalibrationRunSample(observation: f.observation, targetPoint: f.targetPoint, targetID: f.targetID, kind: kind)
    }
}

private func run(_ p: Prepped, _ s: [CalibrationRunSample], _ o: CalibrationOptions) -> CalibrationRunResult? {
    try? CalibrationRun.run(samples: s, currentModel: p.session.previousModel, screen: p.session.screen, options: o)
}

private func stillDotErrors(_ model: GazeModel, _ p: Prepped, kinds keep: Set<CalibrationDotKind>, id: Int? = nil) -> (mean: Double, dx: Double, dy: Double) {
    let s = p.session.samples().filter { keep.contains($0.kind) && (id == nil || $0.targetID == id) }
    let ev = GazeCalibrator.evaluate(model: model, samples: s.map {
        CalibrationSample(observation: $0.observation, targetMM: p.session.screen.mm(fromPoints: $0.targetPoint), targetID: $0.targetID)
    }, screen: p.session.screen)
    var dx = 0.0, dy = 0.0, n = 0.0
    for t in ev.targets {
        guard let m = t.meanPredictedMM else { continue }
        let d = p.session.screen.points(fromMM: m) - p.session.screen.points(fromMM: t.targetMM)
        dx += d.x; dy += d.y; n += 1
    }
    return (ev.meanErrorDegrees, dx / max(n, 1), dy / max(n, 1))
}

private func rmean(_ x: [Double]) -> Double { x.isEmpty ? .nan : x.reduce(0, +) / Double(x.count) }

func runSweepRobustness(_ arguments: [String]) {
    // `--refined <file>`: a later file of the last session that adds refinement targets (`refinedTargetIDs`); models
    // fitted on the last session are tested on those targets.
    var paths = arguments
    var refined: CalibrationSession?
    if let i = paths.firstIndex(of: "--refined"), i + 1 < paths.count {
        refined = try? CalibrationSession.load(URL(fileURLWithPath: paths[i + 1]))
        paths.removeSubrange(i...(i + 1))
    }
    let sessions = paths.compactMap { path -> Prepped? in
        guard let s = try? CalibrationSession.load(URL(fileURLWithPath: path)) else { print("cannot read \(path)"); return nil }
        return prep(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, s)
    }

    // Per-dot table: pose offset from the still pose, head position, uncalibrated and no-sweep-model signed error.
    for p in sessions {
        print("== per dot: \(p.name) (ref pose yaw \(String(format: "%+.1f", p.refPose.x)) pitch \(String(format: "%+.1f", p.refPose.y)) roll \(String(format: "%+.1f", p.refPose.z)))")
        let noSweep = run(p, p.session.samples().filter { $0.kind != .headSweep }, .init())?.measuredModel ?? .uncalibrated
        let shipped = run(p, p.session.samples(), .init())?.measuredModel ?? .uncalibrated
        let fitIdx = p.session.frames.indices.filter { p.session.frames[$0].kept && p.kinds[p.session.frames[$0].targetID] == .fit }
        let refIdx = fitIdx.min { simd_length(p.pose[$0]) < simd_length(p.pose[$1]) }!
        let refRotation = p.session.frames[refIdx].observation.headRotation
        let visRef = RobustStats.median(fitIdx.map { deg3(p.session.frames[$0].visionObservation.headYawPitchRoll).y })
        for t in p.session.targets.sorted(by: { $0.order < $1.order }) where t.kind != .headSweep {
            let idx = p.session.frames.indices.filter { p.session.frames[$0].kept && p.session.frames[$0].targetID == t.id }
            guard !idx.isEmpty else { continue }
            let po = idx.map { p.pose[$0] }, pos = idx.map { p.session.frames[$0].observation.headPosition }
            let u = stillDotErrors(.uncalibrated, p, kinds: [t.kind], id: t.id), m = stillDotErrors(noSweep, p, kinds: [t.kind], id: t.id)
            let vis = idx.map { deg3(p.session.frames[$0].visionObservation.headYawPitchRoll) }
            // The same dot with every frame's head rotation replaced by the still reference frame's: what the
            // head-pose terms of the fit contribute.
            let frozen = idx.map { i -> CalibrationSample in
                var o = p.session.frames[i].observation
                o.headRotation = refRotation
                return CalibrationSample(observation: o, targetMM: p.session.screen.mm(fromPoints: p.session.frames[i].targetPoint), targetID: t.id)
            }
            let fz = GazeCalibrator.evaluate(model: noSweep, samples: frozen, screen: p.session.screen).targets.first
            let fzd = fz?.meanPredictedMM.map { p.session.screen.points(fromMM: $0) - p.session.screen.points(fromMM: fz!.targetMM) } ?? Vec2(.nan, .nan)
            let sh = stillDotErrors(shipped, p, kinds: [t.kind], id: t.id)
            print(String(format: "   %2d %@ %4d at (%5.0f,%5.0f): pose y %+5.1f p %+5.1f r %+5.1f vis p %+5.1f pos (%+4.0f,%+4.0f,%4.0f) | uncal dx %+5.0f dy %+5.0f | noSweep %4.2f° dx %+5.0f dy %+5.0f | frozen head dx %+5.0f dy %+5.0f | shipped %4.2f° dx %+5.0f dy %+5.0f",
                         t.order, t.kind.rawValue.prefix(3).description, t.id, t.point.x, t.point.y,
                         rmean(po.map(\.x)), rmean(po.map(\.y)), rmean(po.map(\.z)), rmean(vis.map(\.y)) - visRef,
                         rmean(pos.map(\.x)), rmean(pos.map(\.y)), rmean(pos.map(\.z)),
                         u.dx, u.dy, m.mean, m.dx, m.dy, fzd.x, fzd.y, sh.mean, sh.dx, sh.dy))
        }
        let sweepIdx = p.session.frames.indices.filter { p.kinds[p.session.frames[$0].targetID] == .headSweep && p.session.frames[$0].kept }
        for (lo, hi) in [(0.0, 3.0), (3, 6), (6, 10), (10, 20), (20, 1000)] {
            let e = sweepIdx.filter { p.noSweepErr[$0] >= lo && p.noSweepErr[$0] < hi }
            let maxOff = e.map { max(abs(p.pose[$0].x), abs(p.pose[$0].y)) }
            print(String(format: "   kept sweep frames with no-sweep-model error [%3.0f, %4.0f)°: n %4d, median max(|yaw|,|pitch|) offset %5.1f°, median speed %4.0f°/s",
                         lo, hi, e.count, maxOff.isEmpty ? .nan : RobustStats.median(maxOff), e.isEmpty ? .nan : RobustStats.median(e.map { p.session.frames[$0].headSpeed })))
        }
    }

    var variants: [RobustVariant] = [
        RobustVariant(name: "default (as shipped)"),
        RobustVariant(name: "no sweeps", keepSweep: { _, _ in false }),
    ]
    for l in [8.0, 10, 12, 15, 20] {
        variants.append(RobustVariant(name: "sweep |yaw|,|pitch| <= \(Int(l))", keepSweep: { p, _ in abs(p.x) <= l && abs(p.y) <= l }))
    }
    for g in [5.0, 8] {
        variants.append(RobustVariant(name: "oracle: drop err > \(Int(g))°", keepSweep: { _, e in !(e > g) }))
    }
    for (ly, lp) in [(12.0, 10.0), (20.0, 15.0)] {
        variants.append(RobustVariant(name: "sweep |yaw| <= \(Int(ly)), |pitch| <= \(Int(lp))", keepSweep: { p, _ in abs(p.x) <= ly && abs(p.y) <= lp }))
    }

    let moderate = 15.0
    print("== variants (still val: mean° dx/dy pt; LODO still; held-out sweep per-frame, slow <20°/s, |yaw|,|pitch| <= \(Int(moderate))° of still pose, all usable frames; cross: train -> other's still dots)")
    for v in variants {
        var line = "   " + v.name.padding(toLength: 30, withPad: " ", startingAt: 0)
        var models: [String: GazeModel] = [:]
        for p in sessions {
            let s = samples(p, v)
            let r = run(p, s, v.options)
            models[p.name] = r?.model
            let val = r.map { stillDotErrors($0.measuredModel, p, kinds: [.validation]) }
            // LODO over still dots (fit + validation), sweeps in training.
            var lodo: [Double] = []
            for dot in Set(s.filter { $0.kind != .headSweep }.map(\.targetID)).sorted() {
                let train = s.filter { $0.targetID != dot }.map {
                    CalibrationSample(observation: $0.observation, targetMM: p.session.screen.mm(fromPoints: $0.targetPoint), targetID: $0.targetID)
                }
                let m = GazeCalibrator.fit(samples: train, screen: p.session.screen, options: v.options).model
                let test = s.filter { $0.targetID == dot }.map {
                    CalibrationSample(observation: $0.observation, targetMM: p.session.screen.mm(fromPoints: $0.targetPoint), targetID: dot)
                }
                lodo.append(GazeCalibrator.evaluate(model: m, samples: test, screen: p.session.screen).meanErrorDegrees)
            }
            // Held-out sweep frames: each sweep predicted by the fit without it.
            var sweepErr: [Double] = []
            for id in p.session.targets.filter({ $0.kind == .headSweep }).map(\.id) {
                guard let m = run(p, s.filter { $0.targetID != id }, v.options)?.model else { continue }
                for i in p.session.frames.indices where p.session.frames[i].targetID == id {
                    let f = p.session.frames[i], o = f.observation
                    guard !p.noSweepErr[i].isNaN, o.confidence >= 0.3, f.headSpeed < 20,
                          abs(p.pose[i].x) <= moderate, abs(p.pose[i].y) <= moderate else { continue }
                    let label = p.session.screen.angles(from: o.headPosition, toScreenMM: p.session.screen.mm(fromPoints: f.targetPoint))
                    sweepErr.append(degrees(m.predictAngles(o).angle(to: label)))
                }
            }
            line += String(format: " | %@ val %4.2f (%+4.0f,%+4.0f) lodo %4.2f sweep %4.2f/%4.2fmed n%3d",
                           String(p.name.suffix(6)), val?.mean ?? .nan, val?.dx ?? .nan, val?.dy ?? .nan, rmean(lodo), rmean(sweepErr),
                           sweepErr.isEmpty ? .nan : RobustStats.median(sweepErr), sweepErr.count)
        }
        for train in sessions {
            for test in sessions where test.name != train.name {
                guard let m = models[train.name] else { continue }
                let c = stillDotErrors(m, test, kinds: [.fit, .validation])
                line += String(format: " | %@->%@ %4.2f (%+4.0f,%+4.0f)", String(train.name.suffix(6)), String(test.name.suffix(6)), c.mean, c.dx, c.dy)
            }
        }
        if let refined, let train = sessions.last, let m = models[train.name] {
            line += " | later: " + refinedTest(m, refined, refPose: train.refPose)
        }
        print(line)
    }
}

/// `model` on the refinement targets of `session`: still targets (mean-prediction error per target, signed dx/dy pt,
/// per-frame mean/median) and head-sweep targets (per target, per frame), kept frames.
private func refinedTest(_ model: GazeModel, _ session: CalibrationSession, refPose: Vec3) -> String {
    let ids = Set(session.refinedTargetIDs ?? [])
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    var out = ""
    for sweep in [false, true] {
        let frames = session.frames.filter { $0.kept && ids.contains($0.targetID) && (kinds[$0.targetID] == .headSweep) == sweep }
        let cs = frames.map { CalibrationSample(observation: $0.observation, targetMM: session.screen.mm(fromPoints: $0.targetPoint), targetID: $0.targetID) }
        let ev = GazeCalibrator.evaluate(model: model, samples: cs, screen: session.screen)
        var dx = 0.0, dy = 0.0
        for t in ev.targets {
            guard let p = t.meanPredictedMM else { continue }
            let d = session.screen.points(fromMM: p) - session.screen.points(fromMM: t.targetMM)
            dx += d.x / Double(ev.targets.count); dy += d.y / Double(ev.targets.count)
        }
        let perFrame = frames.map { f -> Double in
            let o = f.observation
            let label = session.screen.angles(from: o.headPosition, toScreenMM: session.screen.mm(fromPoints: f.targetPoint))
            return degrees(model.predictAngles(o).angle(to: label))
        }
        let po = frames.map { deg3($0.observation.headYawPitchRoll) - refPose }
        let un = GazeCalibrator.evaluate(model: .uncalibrated, samples: cs, screen: session.screen)
        var udy = 0.0
        for t in un.targets { if let p = t.meanPredictedMM { udy += (session.screen.points(fromMM: p) - session.screen.points(fromMM: t.targetMM)).y / Double(un.targets.count) } }
        out += String(format: "[pose y %+4.1f p %+4.1f, pos y %+4.0f z %4.0f, uncal dy %+4.0f] ", rmean(po.map(\.x)), rmean(po.map(\.y)),
                      rmean(frames.map(\.observation.headPosition.y)), rmean(frames.map(\.observation.headPosition.z)), udy)
        out += String(format: "%@ %4.2f (%+4.0f,%+4.0f) fr %4.2f/%4.2fmed [%d/%d] ", sweep ? "sweep" : "still", ev.meanErrorDegrees, dx, dy,
                      rmean(perFrame), perFrame.isEmpty ? .nan : RobustStats.median(perFrame), ev.targets.count, frames.count)
    }
    return out
}
