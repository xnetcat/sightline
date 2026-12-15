// `sightline-bench session <file> [<file2> …] [--json]`: re-runs the engine's calibration fit on raw calibration
// sessions saved by the app (~/Library/Application Support/Sightline/sessions/calibration-*.json).

import Foundation
import SightlineCore
import simd

struct SessionSignedMean: Codable {
    var dots: Int
    var meanErrorDegrees: Double
    /// Mean of (predicted − target): +x = right of the dot, +y = below it.
    var dxMM: Double, dyMM: Double, dxPt: Double, dyPt: Double
}

struct SessionDotError: Codable {
    var id: Int
    var kind: String
    var targetPt: [Double]
    var predictedPt: [Double]
    var dxPt: Double, dyPt: Double, dxMM: Double, dyMM: Double
    var errorDegrees: Double
    var errorMM: Double
}

struct SessionRunReport: Codable {
    var accuracyDegrees: Double?
    var accuracyMM: Double?
    var precisionDegrees: Double?
    var detail: String?
    var error: String?
    var validation: [SessionDotError]
    /// Signed error of the model measured on the validation dots (fit on the fit dots only), per phase, and of the
    /// uncalibrated network on the same dots: a shift present in the uncalibrated row comes from the inputs.
    var fitDots: SessionSignedMean?
    var validationDots: SessionSignedMean?
    var uncalibratedFitDots: SessionSignedMean?
    var uncalibratedValidationDots: SessionSignedMean?
}

struct SessionLODORow: Codable {
    var featureSet: String
    var meanErrorDegrees: Double?
    var fitDots: SessionSignedMean?
    var validationDots: SessionSignedMean?
}

struct SessionReport: Codable {
    var file: String
    var date: Date
    var screenMM: [Double]
    var screenPt: [Double]
    var cameraFOVDegrees: Double
    var cameraFOVSource: String
    var lidAngle: Double?
    var headphoneFusion: CalibrationSession.HeadphoneFusion
    var targets: Int
    var frames: Int
    var keptFrames: Int
    var dropReasons: [String: Int]
    var recorded: CalibrationSession.Outcome?
    var fused: SessionRunReport
    var visionOnly: SessionRunReport
    var lodoFused: [SessionLODORow]
    var lodoVisionOnly: [SessionLODORow]
}

struct SessionCrossRow: Codable {
    var train: String
    var test: String
    var meanErrorDegrees: Double
    var dots: SessionSignedMean?
}

struct SessionBenchOutput: Codable {
    var sessions: [SessionReport]
    var cross: [SessionCrossRow]
}

/// Feature sets compared leave-one-dot-out. The engine's candidates are uncalibrated and personal (network prior) with
/// the geometric sets as fallback; the other network sets are older candidates kept for comparison.
private let lodoFeatureSets: [GazeFeatureSet] = [.uncalibrated, .bias, .affine, .iris, .headPose, .quadratic, .personal,
                                                 .geometricBias, .geometricIris, .geometricHeadPose]

private func calibrationSamples(_ samples: [CalibrationRunSample], screen: ScreenGeometry) -> [CalibrationSample] {
    samples.map { CalibrationSample(observation: $0.observation, targetMM: screen.mm(fromPoints: $0.targetPoint), targetID: $0.targetID) }
}

/// Per-dot evaluation of `model` on the given samples (one entry per dot with a prediction).
private func dotErrors(_ model: GazeModel, _ samples: [CalibrationRunSample], screen: ScreenGeometry,
                       kinds: [Int: CalibrationDotKind]) -> [SessionDotError] {
    GazeCalibrator.evaluate(model: model, samples: calibrationSamples(samples, screen: screen), screen: screen).targets.compactMap { t in
        guard let p = t.meanPredictedMM, let mm = t.errorMM else { return nil }
        let d = p - t.targetMM, dp = screen.points(fromMM: p) - screen.points(fromMM: t.targetMM)
        let tp = screen.points(fromMM: t.targetMM), pp = screen.points(fromMM: p)
        return SessionDotError(id: t.targetID, kind: kinds[t.targetID]?.rawValue ?? "?", targetPt: [tp.x, tp.y], predictedPt: [pp.x, pp.y],
                               dxPt: dp.x, dyPt: dp.y, dxMM: d.x, dyMM: d.y, errorDegrees: t.errorDegrees, errorMM: mm)
    }
}

private func signedMean(_ dots: [SessionDotError]) -> SessionSignedMean? {
    guard !dots.isEmpty else { return nil }
    let n = Double(dots.count)
    func m(_ f: (SessionDotError) -> Double) -> Double { dots.map(f).reduce(0, +) / n }
    return SessionSignedMean(dots: dots.count, meanErrorDegrees: m(\.errorDegrees), dxMM: m(\.dxMM), dyMM: m(\.dyMM), dxPt: m(\.dxPt), dyPt: m(\.dyPt))
}

private func runReport(_ session: CalibrationSession, visionOnly: Bool) -> SessionRunReport {
    let samples = session.samples(visionOnly: visionOnly)
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    let fixations = samples.filter { $0.kind == .fit }, validation = samples.filter { $0.kind == .validation }
    var report = SessionRunReport(validation: [])
    let uncalibrated = GazeModel.uncalibrated
    report.uncalibratedFitDots = signedMean(dotErrors(uncalibrated, fixations, screen: session.screen, kinds: kinds))
    report.uncalibratedValidationDots = signedMean(dotErrors(uncalibrated, validation, screen: session.screen, kinds: kinds))
    do {
        let result = try CalibrationRun.run(samples: samples, currentModel: session.previousModel, screen: session.screen)
        report.accuracyDegrees = result.accuracyDegrees
        report.accuracyMM = result.accuracyMM
        report.precisionDegrees = result.precisionDegrees
        report.detail = result.detail
        report.validation = dotErrors(result.measuredModel, validation, screen: session.screen, kinds: kinds)
        report.fitDots = signedMean(dotErrors(result.measuredModel, fixations, screen: session.screen, kinds: kinds))
        report.validationDots = signedMean(report.validation)
    } catch {
        report.error = "\(error)"
    }
    return report
}

/// Leave-one-dot-out: each fixation or validation dot is predicted by a model fitted on every other dot (head sweeps
/// stay in training). "selected" is the engine's own candidate choice.
private func leaveOneDotOut(_ session: CalibrationSession, visionOnly: Bool) -> [SessionLODORow] {
    let samples = session.samples(visionOnly: visionOnly)
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    var dots: [Int] = []
    for s in samples where s.kind != .headSweep && !dots.contains(s.targetID) { dots.append(s.targetID) }
    let names = ["selected"] + lodoFeatureSets.map(\.rawValue)
    return names.map { name in
        var errors: [SessionDotError] = []
        var supported = true
        for dot in dots {
            let train = calibrationSamples(samples.filter { $0.targetID != dot }, screen: session.screen)
            let model: GazeModel?
            if name == "selected" {
                model = GazeCalibrator.fit(samples: train, screen: session.screen).model
            } else {
                model = GazeCalibrator.fit(samples: train, screen: session.screen, featureSet: GazeFeatureSet(rawValue: name)!)
            }
            guard let model else { supported = false; break }
            errors += dotErrors(model, samples.filter { $0.targetID == dot }, screen: session.screen, kinds: kinds)
        }
        guard supported else { return SessionLODORow(featureSet: name) }
        return SessionLODORow(featureSet: name, meanErrorDegrees: signedMean(errors)?.meanErrorDegrees,
                              fitDots: signedMean(errors.filter { $0.kind == "fit" }),
                              validationDots: signedMean(errors.filter { $0.kind == "validation" }))
    }
}

private func describe(_ m: SessionSignedMean?) -> String {
    guard let m else { return "-" }
    return String(format: "%5.2f° dx %+6.1f pt (%+5.1f mm) dy %+6.1f pt (%+5.1f mm) [%d dots]", m.meanErrorDegrees, m.dxPt, m.dxMM, m.dyPt, m.dyMM, m.dots)
}

private func f(_ v: Double?, _ digits: Int = 2) -> String { v.map { String(format: "%.\(digits)f", $0) } ?? "-" }

private func printReport(_ r: SessionReport) {
    print("== \(r.file)")
    print("date \(r.date), screen \(r.screenMM[0])x\(r.screenMM[1]) mm / \(r.screenPt[0])x\(r.screenPt[1]) pt, FOV \(f(r.cameraFOVDegrees, 1))° (\(r.cameraFOVSource)), lid \(f(r.lidAngle, 1))°")
    print("AirPods fusion: enabled \(r.headphoneFusion.enabled), active \(r.headphoneFusion.active), aligned \(r.headphoneFusion.aligned)")
    let drops = r.dropReasons.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    print("\(r.targets) dots, \(r.frames) frames offered, \(r.keptFrames) kept; dropped: \(drops.isEmpty ? "none" : drops)")
    if let o = r.recorded {
        print("recorded: \(f(o.accuracyDegrees, 3))° / \(f(o.accuracyMM, 1)) mm\(o.error.map { ", error \($0)" } ?? "")")
    }
    for (label, run) in [("fused (as recorded)", r.fused), ("vision-only head rotation", r.visionOnly)] {
        print("-- replay, \(label): \(run.error.map { "error \($0)" } ?? "\(f(run.accuracyDegrees, 3))° / \(f(run.accuracyMM, 1)) mm, precision \(f(run.precisionDegrees))°")")
        if let detail = run.detail { print("   \(detail)") }
        for d in run.validation {
            print(String(format: "   validation dot %4d at (%6.0f, %6.0f) pt: %5.2f° %5.1f mm  dx %+6.1f pt (%+5.1f mm) dy %+6.1f pt (%+5.1f mm)",
                         d.id, d.targetPt[0], d.targetPt[1], d.errorDegrees, d.errorMM, d.dxPt, d.dxMM, d.dyPt, d.dyMM))
        }
        print("   signed mean, fit dots (in-sample):  \(describe(run.fitDots))")
        print("   signed mean, validation dots:       \(describe(run.validationDots))")
        print("   uncalibrated, fit dots:             \(describe(run.uncalibratedFitDots))")
        print("   uncalibrated, validation dots:      \(describe(run.uncalibratedValidationDots))")
    }
    for (label, rows) in [("fused", r.lodoFused), ("vision-only", r.lodoVisionOnly)] {
        print("-- leave-one-dot-out, \(label) head rotation (mean error; signed mean on fit dots | validation dots)")
        for row in rows {
            let name = row.featureSet.padding(toLength: 18, withPad: " ", startingAt: 0)
            guard let e = row.meanErrorDegrees else { print("   \(name)    - (too few dots)"); continue }
            let fit = row.fitDots.map { String(format: "%+6.1f,%+6.1f pt", $0.dxPt, $0.dyPt) } ?? "-"
            let val = row.validationDots.map { String(format: "%+6.1f,%+6.1f pt", $0.dxPt, $0.dyPt) } ?? "-"
            print("   \(name) \(String(format: "%5.2f°", e))  fit \(fit) | validation \(val)")
        }
    }
}

func runSessions(paths: [String], json: Bool) {
    if paths.contains("--dump") {
        for path in paths where path != "--dump" { dumpSessionFrames(path) }
        return
    }
    if paths.contains("--anchors") {
        for path in paths where path != "--anchors" { runAnchorExperiment(path) }
        return
    }
    if paths.contains("--posture") {
        runPostureExperiment(paths)
        return
    }
    if paths.contains("--robust") {
        runSweepRobustness(paths.filter { $0 != "--robust" })
        return
    }
    if paths.contains("--head-exp") {
        for path in paths where path != "--head-exp" { runHeadExperiment(path) }
        return
    }
    if paths.contains("--head") {
        for path in paths where path != "--head" { runHeadMotion(path) }
        return
    }
    var sessions: [(name: String, session: CalibrationSession)] = []
    for path in paths {
        do {
            sessions.append((URL(fileURLWithPath: path).lastPathComponent, try CalibrationSession.load(URL(fileURLWithPath: path))))
        } catch {
            FileHandle.standardError.write(Data("cannot read \(path): \(error)\n".utf8))
            exit(1)
        }
    }

    var reports: [SessionReport] = []
    for (name, s) in sessions {
        let drops = Dictionary(grouping: s.frames.compactMap(\.dropReason), by: { $0 }).mapValues(\.count)
        let report = SessionReport(file: name, date: s.date, screenMM: [s.screen.sizeMM.x, s.screen.sizeMM.y],
                                   screenPt: [s.screen.sizePoints.x, s.screen.sizePoints.y], cameraFOVDegrees: s.cameraFOVDegrees,
                                   cameraFOVSource: s.cameraFOVSource, lidAngle: s.lidAngle, headphoneFusion: s.headphoneFusion,
                                   targets: s.targets.count, frames: s.frames.count, keptFrames: s.frames.filter(\.kept).count,
                                   dropReasons: drops, recorded: s.outcome,
                                   fused: runReport(s, visionOnly: false), visionOnly: runReport(s, visionOnly: true),
                                   lodoFused: leaveOneDotOut(s, visionOnly: false), lodoVisionOnly: leaveOneDotOut(s, visionOnly: true))
        reports.append(report)
        if !json { printReport(report) }
    }

    // Fit on each session (the engine's final model), test on the fixation and validation dots of the others.
    var cross: [SessionCrossRow] = []
    if sessions.count > 1 {
        for (trainName, train) in sessions {
            guard let model = try? train.replay().model else { continue }
            for (testName, test) in sessions where testName != trainName {
                let kinds = Dictionary(test.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
                let dots = dotErrors(model, test.samples().filter { $0.kind != .headSweep }, screen: test.screen, kinds: kinds)
                guard let m = signedMean(dots) else { continue }
                cross.append(SessionCrossRow(train: trainName, test: testName, meanErrorDegrees: m.meanErrorDegrees, dots: m))
            }
        }
        if !json {
            print("== cross-session (fit on one, test on another's fixation + validation dots)")
            for row in cross { print("   \(row.train) -> \(row.test): \(describe(row.dots))") }
        }
    }

    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        if let data = try? encoder.encode(SessionBenchOutput(sessions: reports, cross: cross)) {
            print(String(decoding: data, as: UTF8.self))
        }
    }
}

// MARK: - Head motion (`session <file> --head`)

/// One sweep-dot frame scored by several models: per-frame angular error, degrees, and signed (pitch, yaw·cos pitch).
private struct HeadFrame {
    var speed: Double
    var kept: Bool
    /// Head yaw/pitch/roll offset from the still dots' median pose, degrees; head position offset, mm.
    var pose: Vec3
    var position: Vec3
    var err: [Double]
    var signed: [Vec2]
    /// Head yaw/pitch rate, °/s (central difference within the dot).
    var rate: Vec2 = .zero
}

private func headFrames(_ session: CalibrationSession, frames: [CalibrationSession.Frame], visionOnly: Bool,
                        models: [(Int) -> GazeModel], refPose: Vec3, refPosition: Vec3) -> [HeadFrame] {
    func ypr(_ i: Int) -> Vec3 { (visionOnly ? frames[i].visionObservation : frames[i].observation).headYawPitchRoll }
    return frames.indices.compactMap { i in
        let f = frames[i]
        let o = visionOnly ? f.visionObservation : f.observation
        var rate = Vec2.zero
        let a = i > 0 && frames[i - 1].targetID == f.targetID ? i - 1 : i
        let b = i + 1 < frames.count && frames[i + 1].targetID == f.targetID ? i + 1 : i
        let dt = frames[b].observation.timestamp - frames[a].observation.timestamp
        if b > a, dt > 0, dt < 0.2 { let d = ypr(b) - ypr(a); rate = Vec2(degrees(d.x), degrees(d.y)) / dt }
        guard o.networkGaze != nil, !o.eyesClosed, o.confidence >= 0.3, o.headPosition.z > 0 else { return nil }
        let label = session.screen.angles(from: o.headPosition, toScreenMM: session.screen.mm(fromPoints: f.targetPoint))
        var errs: [Double] = [], signed: [Vec2] = []
        for m in models {
            let p = m(f.targetID).predictAngles(o)
            errs.append(degrees(p.angle(to: label)))
            signed.append(Vec2(degrees(p.pitch - label.pitch), degrees((p.yaw - label.yaw) * cos(label.pitch))))
        }
        let ypr = o.headYawPitchRoll
        return HeadFrame(speed: f.headSpeed, kept: f.kept, pose: Vec3(degrees(ypr.x), degrees(ypr.y), degrees(ypr.z)) - refPose,
                         position: o.headPosition - refPosition, err: errs, signed: signed, rate: rate)
    }
}

private func avg(_ x: [Double]) -> Double { x.isEmpty ? .nan : x.reduce(0, +) / Double(x.count) }

/// Least squares y ≈ b0 + b·x (x: rows of regressors). Nil when singular.
private func leastSquares(_ x: [[Double]], _ y: [Double]) -> [Double]? {
    guard let k = x.first.map({ $0.count + 1 }), x.count > k else { return nil }
    var a = [[Double]](repeating: [Double](repeating: 0, count: k + 1), count: k)
    for (row, v) in zip(x, y) {
        let r = [1.0] + row
        for i in 0..<k { for j in 0..<k { a[i][j] += r[i] * r[j] }; a[i][k] += r[i] * v }
    }
    for c in 0..<k {
        guard let p = (c..<k).max(by: { abs(a[$0][c]) < abs(a[$1][c]) }), abs(a[p][c]) > 1e-12 else { return nil }
        a.swapAt(c, p)
        for r in 0..<k where r != c {
            let f = a[r][c] / a[c][c]
            for j in c...k { a[r][j] -= f * a[c][j] }
        }
    }
    return (0..<k).map { a[$0][k] / a[$0][$0] }
}

private func headMotionReport(_ session: CalibrationSession, visionOnly: Bool) {
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    let samples = session.samples(visionOnly: visionOnly)
    let sweeps = session.targets.filter { $0.kind == .headSweep }.map(\.id)
    let model: (([CalibrationRunSample]) -> GazeModel?) = {
        try? CalibrationRun.run(samples: $0, currentModel: session.previousModel, screen: session.screen).model
    }
    guard let shipped = model(samples) else { print("   fit failed"); return }
    var heldOut: [Int: GazeModel] = [:]
    for id in sweeps { heldOut[id] = model(samples.filter { $0.targetID != id }) }
    let stillOnly = model(samples.filter { $0.kind != .headSweep }) ?? .uncalibrated
    let names = ["uncal", "shipped", "heldout", "stillOnly"]
    let models: [(Int) -> GazeModel] = [{ _ in .uncalibrated }, { _ in shipped }, { heldOut[$0] ?? shipped }, { _ in stillOnly }]

    // Reference pose: median over the kept frames of the still fit dots.
    let still = session.frames.filter { $0.kept && kinds[$0.targetID] == .fit }.map { visionOnly ? $0.visionObservation : $0.observation }
    let ypr = still.map(\.headYawPitchRoll)
    let refPose = Vec3(degrees(RobustStats.median(ypr.map(\.x))), degrees(RobustStats.median(ypr.map(\.y))), degrees(RobustStats.median(ypr.map(\.z))))
    let refPos = Vec3(RobustStats.median(still.map(\.headPosition.x)), RobustStats.median(still.map(\.headPosition.y)), RobustStats.median(still.map(\.headPosition.z)))
    print(String(format: "   still reference pose yaw %+.1f° pitch %+.1f° roll %+.1f°, position (%+.0f, %+.0f, %.0f) mm", refPose.x, refPose.y, refPose.z, refPos.x, refPos.y, refPos.z))

    let sweepFrames = session.frames.filter { kinds[$0.targetID] == .headSweep }
    let hf = headFrames(session, frames: sweepFrames, visionOnly: visionOnly, models: models, refPose: refPose, refPosition: refPos)
    // Still baseline: validation-dot frames, model fitted without them (per-frame noise at the calibration pose).
    let valFrames = session.frames.filter { kinds[$0.targetID] == .validation }
    let measured = (try? CalibrationRun.run(samples: samples, currentModel: session.previousModel, screen: session.screen).measuredModel) ?? shipped
    let vf = headFrames(session, frames: valFrames, visionOnly: visionOnly, models: [{ _ in .uncalibrated }, { _ in measured }],
                        refPose: refPose, refPosition: refPos)
    print(String(format: "   baseline, still validation frames (held out): per-frame mean %.2f° kept, %.2f° all (n %d); uncal %.2f°",
                 avg(vf.filter(\.kept).map { $0.err[1] }), avg(vf.map { $0.err[1] }), vf.count, avg(vf.map { $0.err[0] })))
    print("   sweep frames usable \(hf.count) of \(sweepFrames.count) (kept \(hf.filter(\.kept).count))")
    for id in sweeps {
        let fr = sweepFrames.filter { $0.targetID == id }
        let h = headFrames(session, frames: fr, visionOnly: visionOnly, models: models, refPose: refPose, refPosition: refPos)
        let y = h.map(\.pose.x), p = h.map(\.pose.y)
        print(String(format: "   sweep %d: %d frames, kept %d, yaw %+.0f…%+.0f°, pitch %+.0f…%+.0f° (5–95%%), speed median %.0f°/s p90 %.0f°/s; per-frame mean err: uncal %.2f shipped %.2f heldout %.2f (kept %.2f) stillOnly %.2f",
                     id, fr.count, fr.filter(\.kept).count, RobustStats.quantile(y, 0.05), RobustStats.quantile(y, 0.95),
                     RobustStats.quantile(p, 0.05), RobustStats.quantile(p, 0.95),
                     RobustStats.median(h.map(\.speed)), RobustStats.quantile(h.map(\.speed), 0.9),
                     avg(h.map { $0.err[0] }), avg(h.map { $0.err[1] }), avg(h.map { $0.err[2] }),
                     avg(h.filter(\.kept).map { $0.err[2] }), avg(h.map { $0.err[3] })))
    }

    func table(_ title: String, edges: [Double], value: (HeadFrame) -> Double, frames: [HeadFrame]) {
        print("   -- per-frame mean error vs \(title) (n all/kept; \(names.joined(separator: " / ")); heldout kept | dropped; heldout median)")
        for i in 0..<(edges.count - 1) {
            let inBin = frames.filter { value($0) >= edges[i] && value($0) < edges[i + 1] }
            guard !inBin.isEmpty else { continue }
            let cols = (0..<names.count).map { j in String(format: "%5.2f", avg(inBin.map { $0.err[j] })) }.joined(separator: " ")
            let k = inBin.filter(\.kept).map { $0.err[2] }, d = inBin.filter { !$0.kept }.map { $0.err[2] }
            print(String(format: "      [%+6.0f, %+6.0f) n %4d/%4d  %@  | %5.2f | %5.2f | med %5.2f", edges[i], edges[i + 1], inBin.count, k.count,
                         cols, avg(k), avg(d), RobustStats.median(inBin.map { $0.err[2] })))
        }
    }
    let inf = Double.infinity
    table("head speed °/s", edges: [0, 5, 10, 20, 40, 80, 160, inf], value: \.speed, frames: hf)
    let poseEdges: [Double] = [-inf, -15, -10, -6, -3, 3, 6, 10, 15, inf]
    let slow = hf.filter { $0.speed < 20 }
    for (axis, getter) in [("yaw", \HeadFrame.pose.x), ("pitch", \HeadFrame.pose.y), ("roll", \HeadFrame.pose.z)] as [(String, KeyPath<HeadFrame, Double>)] {
        table("head \(axis) offset °, all speeds", edges: poseEdges, value: { $0[keyPath: getter] }, frames: hf)
        table("head \(axis) offset °, speed < 20°/s", edges: poseEdges, value: { $0[keyPath: getter] }, frames: slow)
    }
    let posEdges: [Double] = [-inf, -40, -20, -10, -4, 4, 10, 20, 40, inf]
    for (axis, getter) in [("x", \HeadFrame.position.x), ("y", \HeadFrame.position.y), ("z", \HeadFrame.position.z)] as [(String, KeyPath<HeadFrame, Double>)] {
        table("head position \(axis) offset mm", edges: posEdges, value: { $0[keyPath: getter] }, frames: hf)
    }

    // Signed error regressed on pose offset (and speed): degrees of gaze error per degree of head rotation.
    // Separate pose from motion: unsigned held-out error on |pose offset| and speed; signed error on pose and head rate.
    if let b = leastSquares(hf.map { [abs($0.pose.x), abs($0.pose.y), abs($0.pose.z), $0.speed] }, hf.map { $0.err[2] }) {
        print(String(format: "   -- heldout |err| = %.2f° + %.3f·|yaw| + %.3f·|pitch| + %.3f·|roll| (°/°) + %.4f·speed (°/(°/s))", b[0], b[1], b[2], b[3], b[4]))
    }
    for (j, name) in names.enumerated() {
        for (comp, label) in [(0, "pitch err"), (1, "yaw err  ")] {
            guard let b = leastSquares(hf.map { [$0.pose.x, $0.pose.y, $0.pose.z, $0.rate.x, $0.rate.y] }, hf.map { $0.signed[j][comp] }) else { continue }
            print(String(format: "      %-9@ %@ with rate: yaw %+.3f pitch %+.3f roll %+.3f | yawRate %+.4f pitchRate %+.4f s (lag = −coef of matching axis)", name, label, b[1], b[2], b[3], b[4], b[5]))
        }
    }
    print("   -- signed error slopes on sweep frames: err = b0 + b·(yaw, pitch, roll offset °) [deg/deg]; R² of the pose terms")
    for (j, name) in names.enumerated() {
        for (comp, label) in [(0, "pitch err"), (1, "yaw err  ")] {
            let y = hf.map { $0.signed[j][comp] }
            guard let b = leastSquares(hf.map { [$0.pose.x, $0.pose.y, $0.pose.z] }, y) else { continue }
            let my = avg(y), tot = y.reduce(0) { $0 + ($1 - my) * ($1 - my) }
            let res = zip(hf, y).reduce(0.0) { s, e in let r = e.1 - (b[0] + b[1] * e.0.pose.x + b[2] * e.0.pose.y + b[3] * e.0.pose.z); return s + r * r }
            print(String(format: "      %-9@ %@: b0 %+5.2f°  yaw %+.3f  pitch %+.3f  roll %+.3f  R² %.2f", name, label, b[0], b[1], b[2], b[3], 1 - res / max(tot, 1e-12)))
        }
    }
}

func runHeadMotion(_ path: String) {
    guard let s = try? CalibrationSession.load(URL(fileURLWithPath: path)) else { print("cannot read \(path)"); exit(1) }
    for visionOnly in [false, true] {
        print("== head motion, \(visionOnly ? "vision-only" : "fused (as recorded)") head rotation: \(URL(fileURLWithPath: path).lastPathComponent)")
        headMotionReport(s, visionOnly: visionOnly)
    }
}

// MARK: - Head-motion fit variants (`session <file> --head-exp`)

private struct HeadVariant {
    var name: String
    var options = CalibrationOptions()
    /// Sweep frames the collector dropped as too fast are used for fitting too.
    var includeFast = false
    /// Re-simulates the collector's sweep acceptance with this head-speed limit (°/s), including its early completion
    /// once coverage is reached (frames after that point are discarded).
    var sweepSpeedLimit: Double?
}

/// The sweep frames the collector would have accepted with `limit`, stopping where it would have completed the dot.
private func resimulatedSweepFrames(_ session: CalibrationSession, limit: Double) -> Set<Int> {
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    var accepted = Set<Int>()
    var state: [Int: (n: Int, yaw: ClosedRange<Double>?, pitch: ClosedRange<Double>?, first: Double?, done: Bool)] = [:]
    for (i, f) in session.frames.enumerated() where kinds[f.targetID] == .headSweep {
        var st = state[f.targetID] ?? (0, nil, nil, nil, false)
        guard !st.done, f.kept || (f.dropReason == "headTooFast" && f.headSpeed < limit) else { continue }
        let ypr = f.observation.headYawPitchRoll * (180 / .pi), t = f.observation.timestamp
        st.n += 1
        st.yaw = st.yaw.map { min($0.lowerBound, ypr.x)...max($0.upperBound, ypr.x) } ?? ypr.x...ypr.x
        st.pitch = st.pitch.map { min($0.lowerBound, ypr.y)...max($0.upperBound, ypr.y) } ?? ypr.y...ypr.y
        st.first = st.first ?? t
        accepted.insert(i)
        let yaw = (st.yaw!.upperBound - st.yaw!.lowerBound) / 16, pitch = (st.pitch!.upperBound - st.pitch!.lowerBound) / 10
        let coverage = 0.45 * min(1, yaw) + 0.35 * min(1, pitch) + 0.2 * min(1, Double(st.n) / 90)
        if coverage >= 0.97 || (t - st.first! >= 10 && st.n >= 60) { st.done = true }
        state[f.targetID] = st
    }
    return accepted
}

private func headExperiment(_ session: CalibrationSession, visionOnly: Bool, variants: [HeadVariant]) {
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    let sweeps = session.targets.filter { $0.kind == .headSweep }.map(\.id)
    let sweepFrames = session.frames.filter { kinds[$0.targetID] == .headSweep }
    print("   variant                      | LOSO sweep per-frame: all  kept  fast | sweep dot | still val | LODO still")
    for v in variants {
        let resim = v.sweepSpeedLimit.map { resimulatedSweepFrames(session, limit: $0) }
        let samples: [CalibrationRunSample] = session.frames.enumerated().compactMap { i, f in
            guard let kind = kinds[f.targetID] else { return nil }
            if let resim, kind == .headSweep { guard resim.contains(i) else { return nil } }
            else { guard f.kept || (v.includeFast && kind == .headSweep && f.dropReason == "headTooFast") else { return nil } }
            return CalibrationRunSample(observation: visionOnly ? f.visionObservation : f.observation, targetPoint: f.targetPoint, targetID: f.targetID, kind: kind)
        }
        func run(_ s: [CalibrationRunSample]) -> CalibrationRunResult? {
            try? CalibrationRun.run(samples: s, currentModel: session.previousModel, screen: session.screen, options: v.options)
        }
        var held: [Int: GazeModel] = [:]
        for id in sweeps { held[id] = run(samples.filter { $0.targetID != id })?.model }
        let hf = headFrames(session, frames: sweepFrames, visionOnly: visionOnly, models: [{ held[$0] ?? .uncalibrated }], refPose: .zero, refPosition: .zero)
        // Mean-prediction accuracy of each held-out sweep dot over its usable frames.
        var dotErr: [Double] = []
        for id in sweeps {
            guard let m = held[id] else { continue }
            let s = sweepFrames.filter { $0.targetID == id }.map {
                CalibrationSample(observation: visionOnly ? $0.visionObservation : $0.observation, targetMM: session.screen.mm(fromPoints: $0.targetPoint), targetID: id)
            }
            dotErr.append(GazeCalibrator.evaluate(model: m, samples: s, screen: session.screen).meanErrorDegrees)
        }
        let full = run(samples)
        // Leave-one-dot-out over the still dots (fit + validation), sweeps in training.
        var lodo: [Double] = []
        let still = Array(Set(samples.filter { $0.kind != .headSweep }.map(\.targetID))).sorted()
        for dot in still {
            let train = calibrationSamples(samples.filter { $0.targetID != dot }, screen: session.screen)
            let m = GazeCalibrator.fit(samples: train, screen: session.screen, options: v.options).model
            lodo += dotErrors(m, samples.filter { $0.targetID == dot }, screen: session.screen, kinds: kinds).map(\.errorDegrees)
        }
        print(String(format: "   %-28@ |                      %5.2f %5.2f %5.2f |   %5.2f   |   %5.2f   |   %5.2f",
                     v.name, avg(hf.map { $0.err[0] }), avg(hf.filter(\.kept).map { $0.err[0] }), avg(hf.filter { $0.speed >= 70 }.map { $0.err[0] }),
                     avg(dotErr), full?.accuracyDegrees ?? .nan, avg(lodo)))
    }
}

func runHeadExperiment(_ path: String) {
    guard let s = try? CalibrationSession.load(URL(fileURLWithPath: path)) else { print("cannot read \(path)"); exit(1) }
    func opts(_ f: (inout CalibrationOptions) -> Void) -> CalibrationOptions { var o = CalibrationOptions(); f(&o); return o }
    let quadrants = opts { $0.sweepBinsPerAxis = 2; $0.sweepBinWeight = 1 }
    let variants: [HeadVariant] = [
        HeadVariant(name: "quadrant bins (before)", options: quadrants),
        HeadVariant(name: "quadrants + fast frames", options: quadrants, includeFast: true),
        HeadVariant(name: "quadrants, sweep weight 2", options: opts { $0.sweepBinsPerAxis = 2; $0.sweepBinWeight = 2 }),
        HeadVariant(name: "quadrants, sweep weight 0.5", options: opts { $0.sweepBinsPerAxis = 2; $0.sweepBinWeight = 0.5 }),
        HeadVariant(name: "quadrants, priorScale 2", options: opts { $0.sweepBinsPerAxis = 2; $0.sweepBinWeight = 1; $0.priorScale = 2 }),
        HeadVariant(name: "3x3 bins (default)"),
        HeadVariant(name: "3x3, weight 1", options: opts { $0.sweepBinWeight = 1 }),
        HeadVariant(name: "4x4, weight 1/4", options: opts { $0.sweepBinsPerAxis = 4; $0.sweepBinWeight = 0.25 }),
        HeadVariant(name: "6x6, weight 1/9", options: opts { $0.sweepBinsPerAxis = 6; $0.sweepBinWeight = 1.0 / 9 }),
        HeadVariant(name: "3x3 + fast frames", includeFast: true),
        HeadVariant(name: "3x3, collector limit 70 resim", sweepSpeedLimit: 70),
        HeadVariant(name: "3x3, collector limit 120 resim", sweepSpeedLimit: 120),
    ]
    for visionOnly in [false, true] {
        print("== head-motion fit variants, \(visionOnly ? "vision-only" : "fused") head rotation")
        headExperiment(s, visionOnly: visionOnly, variants: variants)
        printFilterReplay(s, visionOnly: visionOnly, options: quadrants, includeFast: false, label: "quadrant bins")
        printFilterReplay(s, visionOnly: visionOnly, options: .init(), includeFast: false, label: "3x3 bins")
    }
}

// MARK: - Live filter on recorded frames

/// Runs the live `GazeFilter` over every frame of each dot of `kind` (fixed target), predictions by `model(dot)`, and
/// reports the per-frame angular error of the raw point, the filtered point, and a causal running mean as reference.
private func filterReplay(_ session: CalibrationSession, kind: CalibrationDotKind, visionOnly: Bool, model: (Int) -> GazeModel,
                          configure: (inout GazeFilter) -> Void = { _ in }) -> (raw: Double, filtered: Double, jumps: Double, fast: (raw: Double, filtered: Double)) {
    let ids = session.targets.filter { $0.kind == kind }.map(\.id)
    var raw: [Double] = [], filt: [Double] = [], fastRaw: [Double] = [], fastFilt: [Double] = []
    var jumps = 0, frames = 0
    for id in ids {
        var filter = GazeFilter(screen: session.screen)
        configure(&filter)
        var last: Vec2?
        for f in session.frames where f.targetID == id {
            let o = visionOnly ? f.visionObservation : f.observation
            guard o.headPosition.z > 0 else { continue }
            let m = model(id)
            let p = m.predictAngles(o)
            let rawMM = o.networkGaze == nil ? nil : session.screen.intersect(origin: o.headPosition, direction: p.vector)
            let out = filter.update(timestamp: o.timestamp, rawMM: rawMM, eyesClosed: o.eyesClosed, confidence: o.confidence,
                                    viewingDistanceMM: o.headPosition.z)
            guard !o.eyesClosed, let r = rawMM, let out else { continue }
            let target = session.screen.mm(fromPoints: f.targetPoint)
            let label = session.screen.angles(from: o.headPosition, toScreenMM: target)
            let er = degrees(session.screen.angles(from: o.headPosition, toScreenMM: r).angle(to: label))
            let ef = degrees(session.screen.angles(from: o.headPosition, toScreenMM: out.pointMM).angle(to: label))
            raw.append(er); filt.append(ef)
            if f.headSpeed >= 40 { fastRaw.append(er); fastFilt.append(ef) }
            if let l = last, simd_distance(l, out.pointMM) / o.headPosition.z * 180 / .pi > 2 { jumps += 1 }
            last = out.pointMM; frames += 1
        }
    }
    return (avg(raw), avg(filt), Double(jumps) / Double(max(frames, 1)), (avg(fastRaw), avg(fastFilt)))
}

private func printFilterReplay(_ session: CalibrationSession, visionOnly: Bool, options: CalibrationOptions, includeFast: Bool, label: String,
                               configs: [(String, (inout GazeFilter) -> Void)] = [("filter as shipped", { _ in })]) {
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    let samples: [CalibrationRunSample] = session.frames.compactMap { f in
        guard let kind = kinds[f.targetID], f.kept || (includeFast && kind == .headSweep && f.dropReason == "headTooFast") else { return nil }
        return CalibrationRunSample(observation: visionOnly ? f.visionObservation : f.observation, targetPoint: f.targetPoint, targetID: f.targetID, kind: kind)
    }
    func run(_ s: [CalibrationRunSample]) -> CalibrationRunResult? {
        try? CalibrationRun.run(samples: s, currentModel: session.previousModel, screen: session.screen, options: options)
    }
    guard let full = run(samples) else { return }
    var held: [Int: GazeModel] = [:]
    for t in session.targets where t.kind == .headSweep { held[t.id] = run(samples.filter { $0.targetID != t.id })?.model }
    for (name, cfg) in configs {
        let s = filterReplay(session, kind: .headSweep, visionOnly: visionOnly, model: { held[$0] ?? full.model }, configure: cfg)
        let v = filterReplay(session, kind: .validation, visionOnly: visionOnly, model: { _ in full.measuredModel }, configure: cfg)
        print(String(format: "   %@, %@: sweeps (LOSO) raw %.2f° → filtered %.2f° (head ≥40°/s: %.2f → %.2f), output jumps >2° %.1f%% | still validation raw %.2f → filtered %.2f, jumps %.1f%%",
                     label, name, s.raw, s.filtered, s.fast.raw, s.fast.filtered, 100 * s.jumps, v.raw, v.filtered, 100 * v.jumps))
    }
}

/// `session <file> --dump`: per-frame CSV (features, labels, head state) for offline analysis. Private data: write it
/// somewhere local, never into the repository.
func dumpSessionFrames(_ path: String) {
    guard let s = try? CalibrationSession.load(URL(fileURLWithPath: path)) else { print("cannot read \(path)"); exit(1) }
    let kinds = Dictionary(s.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    print("t,target,kind,kept,reason,speed,closed,conf,np,ny,ilx,ily,irx,iry,open,yaw,pitch,roll,vyaw,vpitch,vroll,hx,hy,hz,lp,ly")
    for f in s.frames {
        let o = f.observation, v = f.visionObservation.headYawPitchRoll, h = o.headYawPitchRoll
        let l = s.screen.angles(from: o.headPosition, toScreenMM: s.screen.mm(fromPoints: f.targetPoint))
        let n = o.networkGaze
        let cols: [Double] = [f.headSpeed, o.eyesClosed ? 1 : 0, o.confidence, n?.pitch ?? .nan, n?.yaw ?? .nan,
                              o.irisLeft.x, o.irisLeft.y, o.irisRight.x, o.irisRight.y, (o.opennessLeft + o.opennessRight) / 2,
                              h.x, h.y, h.z, v.x, v.y, v.z, o.headPosition.x, o.headPosition.y, o.headPosition.z, l.pitch, l.yaw]
        print("\(o.timestamp),\(f.targetID),\(kinds[f.targetID]?.rawValue ?? "?"),\(f.kept ? 1 : 0),\(f.dropReason ?? ""),"
              + cols.map { String($0) }.joined(separator: ","))
    }
}

// MARK: - Local correction evidence (`session <file> --anchors`)

/// Error of the mean prediction (dot) and mean per-frame error of `model` on `frames`, degrees.
private func anchorDotError(_ model: GazeModel, _ frames: [CalibrationRunSample], screen: ScreenGeometry) -> (dot: Double, frame: Double) {
    var mp = 0.0, my = 0.0, tp = 0.0, ty = 0.0, e = 0.0, n = 0.0
    for s in frames where s.observation.headPosition.z > 0 {
        let p = model.predictAngles(s.observation)
        let t = screen.angles(from: s.observation.headPosition, toScreenMM: screen.mm(fromPoints: s.targetPoint))
        mp += p.pitch; my += p.yaw; tp += t.pitch; ty += t.yaw; e += p.angle(to: t); n += 1
    }
    guard n > 0 else { return (.nan, .nan) }
    return (degrees(GazeAngles(pitch: mp / n, yaw: my / n).angle(to: GazeAngles(pitch: tp / n, yaw: ty / n))), degrees(e / n))
}

private func withAnchors(_ m: GazeModel, _ anchors: [GazeAnchor], widthDegrees: Double, headWidthDegrees: Double? = nil) -> GazeModel {
    var r = m
    r.local = anchors.isEmpty ? nil : LocalCorrection(anchors: anchors, widthRadians: widthDegrees * .pi / 180,
                                                      headWidthRadians: headWidthDegrees.map { $0 * .pi / 180 })
    return r
}

private func anchorExperiment(_ session: CalibrationSession, visionOnly: Bool) {
    let screen = session.screen
    let samples = session.samples(visionOnly: visionOnly)
    let kinds = Dictionary(session.targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
    let still = session.targets.filter { $0.kind != .headSweep }.map(\.id).filter { id in samples.contains { $0.targetID == id } }
    let byID = Dictionary(grouping: samples, by: \.targetID)
    func run(_ s: [CalibrationRunSample]) -> CalibrationRunResult? { try? CalibrationRun.run(samples: s, currentModel: session.previousModel, screen: screen) }
    guard let full = run(samples) else { print("   fit failed"); return }
    let widths = [1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 9.0, 14.0]
    let noises = [0.04, 0.25, 0.5, 1.0, 2.0, 4.0]

    // 1. Leave-one-dot-out models and residuals.
    var heldModel: [Int: GazeModel] = [:]
    var lodoRes: [Int: GazeAnchor] = [:]
    for d in still {
        guard let m = run(samples.filter { $0.targetID != d })?.model else { continue }
        heldModel[d] = m
        lodoRes[d] = LocalCorrection.anchors(model: m, samples: byID[d]!, screen: screen, noise: { _ in 0 }).first
    }
    let ids = still.filter { lodoRes[$0] != nil }
    func deg(_ a: GazeAngles) -> Vec2 { Vec2(a.pitch, a.yaw) * 180 / .pi }
    let meanSq = ids.map { simd_length_squared(deg(lodoRes[$0]!.residual)) }.reduce(0, +) / Double(ids.count)
    print(String(format: "   %d still dots, held-out residual RMS %.2f° (mean |r| %.2f°)", ids.count, meanSq.squareRoot(),
                 ids.map { simd_length(deg(lodoRes[$0]!.residual)) }.reduce(0, +) / Double(ids.count)))
    print("   -- spatial correlation of held-out residual vectors (r_i·r_j / mean |r|²) vs separation of predicted gaze")
    let edges = [0.0, 4, 7, 10, 14, 20, 30, 90]
    var bins = [(sum: Double, n: Int)](repeating: (0, 0), count: edges.count - 1)
    for (a, i) in ids.enumerated() { for j in ids[(a + 1)...] {
        let s = simd_distance(deg(lodoRes[i]!.predicted), deg(lodoRes[j]!.predicted))
        guard let b = edges.indices.dropLast().last(where: { edges[$0] <= s }) else { continue }
        bins[b].sum += simd_dot(deg(lodoRes[i]!.residual), deg(lodoRes[j]!.residual)); bins[b].n += 1
    } }
    for b in bins.indices where bins[b].n > 0 {
        print(String(format: "      %4.0f–%-4.0f°: corr %+.2f (pairs %d)", edges[b], edges[b + 1], bins[b].sum / Double(bins[b].n) / meanSq, bins[b].n))
    }

    // 2. One taught anchor at dot d (its residual under the model fitted without e), effect on held-out dot e.
    print("   -- one taught anchor (noise 0.04) at dot d, held-out dot e: mean change of e's dot error by separation (negative = helps)")
    var header = "      width   "
    for b in edges.indices.dropLast() { header += String(format: "%4.0f–%-3.0f ", edges[b], edges[b + 1]) }
    print(header + "  all pairs")
    for w in widths {
        var acc = [(sum: Double, n: Int)](repeating: (0, 0), count: edges.count - 1)
        var total = 0.0, count = 0
        for e in ids { guard let m = heldModel[e] else { continue }
            let base = anchorDotError(m, byID[e]!, screen: screen).dot
            for d in ids where d != e {
                let a = LocalCorrection.anchors(model: m, samples: byID[d]!, screen: screen, noise: { _ in 0.04 })
                let after = anchorDotError(withAnchors(m, a, widthDegrees: w), byID[e]!, screen: screen).dot
                let s = simd_distance(deg(a[0].predicted), deg(lodoRes[e]!.predicted))
                guard let b = edges.indices.dropLast().last(where: { edges[$0] <= s }) else { continue }
                acc[b].sum += after - base; acc[b].n += 1; total += after - base; count += 1
            }
        }
        var line = String(format: "      %4.1f°  ", w)
        for b in acc.indices { line += acc[b].n > 0 ? String(format: "%+7.2f   ", acc[b].sum / Double(acc[b].n)) : "    -     " }
        print(line + String(format: "  %+.3f", total / Double(max(count, 1))))
    }

    // 3. All other dots (fit, validation, sweeps) as weak anchors, leave-one-dot-out.
    var baseLODO = 0.0
    for e in ids { baseLODO += anchorDotError(heldModel[e]!, byID[e]!, screen: screen).dot }
    baseLODO /= Double(ids.count)
    print(String(format: "   -- all other dots as weak anchors, LODO still-dot error (dot); without anchors %.3f°", baseLODO))
    for w in widths {
        var line = String(format: "      width %4.1f°:", w)
        for lam in noises {
            var sum = 0.0
            for e in ids {
                let m = heldModel[e]!
                let a = LocalCorrection.anchors(model: m, samples: samples.filter { $0.targetID != e }, screen: screen, noise: { _ in lam })
                sum += anchorDotError(withAnchors(m, a, widthDegrees: w), byID[e]!, screen: screen).dot
            }
            line += String(format: "  λ%.2f %.3f", lam, sum / Double(ids.count))
        }
        print(line)
    }

    // 4. Taught spot under the taught conditions: model fitted with d in (as in refinement), anchor from the first
    //    half of d's frames, error on the second half.
    print("   -- taught spot (fit with d, anchor from first half of d's frames, error on the second half): dot / per-frame error")
    for (w, lam) in [0.75, 1.0, 1.5, 2.0].flatMap({ w in [0.04, 0.3].map { (w, $0) } }) {
        var before = (0.0, 0.0), after = (0.0, 0.0), n = 0.0
        for d in ids where kinds[d] == .fit {
            let fr = byID[d]!
            let first = Array(fr.prefix(fr.count / 2)), second = Array(fr.suffix(from: fr.count / 2))
            var taughtSamples = samples
            for i in taughtSamples.indices where taughtSamples[i].targetID == d { taughtSamples[i].taught = true }
            guard let m = run(taughtSamples)?.model else { continue }
            var g = m; g.local = nil
            let a = LocalCorrection.anchors(model: g, samples: first, screen: screen, noise: { _ in lam })
            let b0 = anchorDotError(g, second, screen: screen), b1 = anchorDotError(withAnchors(g, a, widthDegrees: w), second, screen: screen)
            before.0 += b0.dot; before.1 += b0.frame; after.0 += b1.dot; after.1 += b1.frame; n += 1
        }
        print(String(format: "      width %.1f°, noise %.2f: %.3f° / %.3f° → %.3f° / %.3f° (%d fit dots)", w, lam, before.0 / n, before.1 / n, after.0 / n, after.1 / n, Int(n)))
    }

    // 5. Each fit dot taught in turn, as `CalibrationRun` ships it: in-sample error at the taught dot, held-out validation.
    print(String(format: "   -- each fit dot taught in turn (shipped options): validation as recorded %.3f°", full.accuracyDegrees))
    var vSum = 0.0, vMax = 0.0, tb = 0.0, ta = 0.0, n = 0.0
    for d in ids where kinds[d] == .fit {
        var t = samples
        for i in t.indices where t[i].targetID == d { t[i].taught = true }
        guard let r = run(t) else { continue }
        var g = r.model; g.local = nil
        tb += anchorDotError(g, byID[d]!, screen: screen).dot; ta += anchorDotError(r.model, byID[d]!, screen: screen).dot
        vSum += r.accuracyDegrees; vMax = max(vMax, r.accuracyDegrees); n += 1
    }
    print(String(format: "      taught dot (in-sample) %.3f° → %.3f°; validation mean %.3f°, worst %.3f° (%d runs)", tb / n, ta / n, vSum / n, vMax, Int(n)))


    // 6. Head-pose width of the kernel. (a) A taught spot's second half (pose as taught). (b) A taught head sweep:
    //    anchor from its odd frames, error on its even frames. (c) Every taught still dot's effect on the held-out
    //    still dots (as in 2, all pairs).
    let gw = CalibrationOptions().anchorWidthDegrees
    print("   -- head-pose kernel width (shipped gaze width): taught spot 2nd half dot | taught sweep even frames per-frame | pairs Δ")
    let sweeps = session.targets.filter { $0.kind == .headSweep }.map(\.id).filter { byID[$0] != nil }
    var sweepModel: [Int: GazeModel] = [:]
    for d in sweeps {
        var t = samples
        for i in t.indices where t[i].targetID == d { t[i].taught = true }
        if var m = run(t)?.model { m.local = nil; sweepModel[d] = m }
    }
    for hw in [nil, 20.0, 10.0, 5.0] as [Double?] {
        var spot = 0.0, spotN = 0.0
        for d in ids where kinds[d] == .fit {
            let fr = byID[d]!
            guard let m = heldModel[d] else { continue }
            _ = m
            var t = samples
            for i in t.indices where t[i].targetID == d { t[i].taught = true }
            guard var g = run(t)?.model else { continue }
            g.local = nil
            let a = LocalCorrection.anchors(model: g, samples: Array(fr.prefix(fr.count / 2)), screen: screen, noise: { _ in 0.04 })
            spot += anchorDotError(withAnchors(g, a, widthDegrees: gw, headWidthDegrees: hw), Array(fr.suffix(from: fr.count / 2)), screen: screen).dot
            spotN += 1
        }
        var sw0 = 0.0, sw1 = 0.0
        for d in sweeps { guard let g = sweepModel[d] else { continue }
            let fr = byID[d]!
            let odd = fr.enumerated().filter { $0.offset % 2 == 1 }.map(\.element), even = fr.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
            let a = LocalCorrection.anchors(model: g, samples: odd, screen: screen, noise: { _ in 0.04 })
            sw0 += anchorDotError(g, even, screen: screen).frame / Double(sweeps.count)
            sw1 += anchorDotError(withAnchors(g, a, widthDegrees: gw, headWidthDegrees: hw), even, screen: screen).frame / Double(sweeps.count)
        }
        var pairs = 0.0, pn = 0.0
        for e in ids { guard let m = heldModel[e] else { continue }
            let base = anchorDotError(m, byID[e]!, screen: screen).dot
            for d in ids where d != e {
                let a = LocalCorrection.anchors(model: m, samples: byID[d]!, screen: screen, noise: { _ in 0.04 })
                pairs += anchorDotError(withAnchors(m, a, widthDegrees: gw, headWidthDegrees: hw), byID[e]!, screen: screen).dot - base; pn += 1
            }
        }
        print(String(format: "      head width %@: spot %.3f° | sweep %.3f° → %.3f° | pairs %+.4f°", hw.map { String(format: "%4.0f°", $0) } ?? " none",
                     spot / spotN, sw0, sw1, pairs / pn))
    }
}

func runAnchorExperiment(_ path: String) {
    guard let s = try? CalibrationSession.load(URL(fileURLWithPath: path)) else { print("cannot read \(path)"); exit(1) }
    for visionOnly in [false, true] {
        print("== local correction evidence, \(visionOnly ? "vision-only" : "fused") head rotation")
        anchorExperiment(s, visionOnly: visionOnly)
    }
}
