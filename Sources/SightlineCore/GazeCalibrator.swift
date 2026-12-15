import Foundation
import simd

/// One frame recorded while the user looked at a known screen point.
public struct CalibrationSample: Sendable {
    public var observation: FaceObservation
    public var targetMM: Vec2
    /// Samples of one dot share an ID. A "head sweep" (looking at one dot while turning the head) is simply a
    /// target whose samples span a wide range of head poses; it is detected automatically.
    public var targetID: Int
    public var weight: Double

    public init(observation: FaceObservation, targetMM: Vec2, targetID: Int, weight: Double = 1) {
        self.observation = observation; self.targetMM = targetMM; self.targetID = targetID; self.weight = weight
    }
}

public struct CalibrationOptions: Sendable {
    /// Samples further than this many robust standard deviations from their target's median residual are dropped.
    public var outlierThreshold = 3.5
    /// Lower bound on the robust standard deviation used for cleaning, degrees.
    public var madFloorDegrees = 0.6
    /// A target whose head yaw or pitch spans more than this (10th–90th percentile) is treated as a head sweep.
    public var sweepRangeDegrees = 6.0
    /// Weight of each pose bin of a head sweep, in units of one fixation target.
    public var sweepBinWeight = 4.0 / 9
    /// A head sweep is split into this many pose bins per axis (quantiles of head yaw × pitch), each a CV fold and a
    /// point of the personal map's regression. The personal map regresses on bin means, so coarse bins average away
    /// the pose variation the sweep exists to show: on the one real session (3 sweeps, held out one at a time),
    /// 3×3 instead of quadrants cut the per-frame error on the held-out sweep from 4.59° to 4.26° and the still
    /// validation error from 1.46° to 1.21°. The weight keeps a sweep worth four targets, as with quadrants.
    public var sweepBinsPerAxis = 3
    /// Ridge strengths tried by cross-validation for the geometric fallback map, in units of "one target's worth of data".
    public var ridgeGrid: [Double] = [0.003, 0.01, 0.03, 0.1, 0.3, 1, 3, 10]
    /// Penalty on the constant offset (small: a bias is what calibration fixes first).
    public var interceptRidge = 0.05
    /// With a single target the bias is shrunk by 1/(1 + this).
    public var singleTargetRidge = 0.25
    /// Geometric fallback map: the simplest candidate whose CV error is within this fraction of the best one wins.
    public var simplerTolerance = 0.03
    /// Samples with face confidence below this are ignored.
    public var minConfidence = 0.3
    /// Targets with fewer usable frames than this are ignored (a live dot gathers ~20 frames; recorded
    /// datasets with one photo per target set this to 1).
    public var minSamplesPerTarget = 3
    /// Garbage guard: with at least `minGroupsForPlausibility` CV groups, the session is rejected (passthrough kept)
    /// when the personal map's held-out error is not clearly below that of ignoring the eyes altogether and
    /// predicting the mean label ("constant"). Real sessions sit below ~0.75 from 9 targets on; labels unrelated to
    /// where the user looked sit near 1. An absolute error level is not used: valid single-photo sessions reach 5–8°.
    public var maxCVToConstantRatio = 0.85
    public var minGroupsForPlausibility = 6
    /// Starting value and floor of the per-target residual noise (degrees per axis) that, divided by the prior
    /// variances, sets the personal map's ridge penalties. The estimate is refined by cross-validation.
    public var initialNoiseDegrees = 4.5
    public var noiseFloorDegrees = 0.5
    /// Multiplier on the prior standard deviations of the personal map (1 = population estimate).
    public var priorScale = 1.0
    /// Lower bound on any prior standard deviation, degrees per feature unit.
    public var priorFloorDegrees = 0.3
    /// Huber threshold (in units of the noise estimate) for down-weighting whole groups with large residuals;
    /// 0 disables the robust re-weighting.
    public var huberThreshold = 1.5
    /// Local correction at targets taught in refinement (`CalibrationRunSample.taught`): width of the Gaussian kernel
    /// over the predicted gaze direction, degrees, and the kernel-ridge noise of a taught anchor (residual left at a
    /// lone taught spot = noise / (1 + noise) of its residual).
    /// Evidence (`sightline-bench session <file> --anchors` on the real session; engine replay test on MPII photos):
    /// held-out residuals of neighbouring dots are uncorrelated from 4° apart (correlation −0.1…−0.2 at 4–7°), so a
    /// taught residual says nothing about other spots and the kernel only has to cover the taught one. Wider kernels
    /// cost held-out dots: MPII replay validation +0.35° at 2°, +0.20° at 1.5°, +0.05° at 1° (refits alone move it
    /// ±0.06°). On fresh frames of the taught dot (first half taught, second half tested) 1° is also best of
    /// 0.75–2°: 0.92° → 0.64° dot error (2°: 0.72°). Shrinkage (noise 0.3) changes that by ≤0.02°, so the taught spot
    /// lands: in-sample 0.90° → 0.25° on the real session, 1.7–5.2° → ≤0.17° on MPII. A head-pose term in the
    /// kernel (`anchorHeadWidthDegrees` 5–20°) changed nothing beyond 0.12° on either and is off.
    public var anchorWidthDegrees = 1.0
    public var taughtAnchorNoise = 0.04
    /// Width of the anchors' kernel over head pose (yaw, pitch, roll), degrees; nil ignores head pose.
    public var anchorHeadWidthDegrees: Double? = nil
    /// When set, every other non-validation target also becomes an anchor with this (larger) noise. Off: as weak
    /// anchors, leave-one-dot-out on the still dots (1.155° without), widths ≤ 4° gain at most 0.01° (and up to
    /// +0.14° worse), and the best of the whole 8 × 6 grid (14°, noise 1: 1.104°) is a 0.05° best-of-48 pick.
    public var weakAnchorNoise: Double? = nil
    /// Feature set of the network-prior map: `.personalCameraRay` (default) or `.personal` (diagnostics).
    public var personalFeatureSet: GazeFeatureSet = .personalCameraRay
    /// Prior of `.personalCameraRay`'s eye-to-camera terms, degrees of gaze correction per degree of the eye-to-camera
    /// direction: mean (pitch←pitch, yaw←yaw) and standard deviation (own axis, cross axis; also × `priorScale`).
    /// MPIIFaceGaze, per person, 100 photos, weak prior: pitch←pitch +0.31 +0.09 +0.24 +0.10 −0.15 +0.32 +0.09 +0.68
    /// +0.26 0.00 +0.39 +0.11 +0.41 +0.37 +0.20 (mean +0.23; even people +0.22, odd +0.24; RMS about the mean 0.18);
    /// yaw←yaw mean −0.03, so 0. A calibration spans ~1–2° of this direction, so without the mean the term is
    /// unidentified: its zero-mean fit came out +0.62 on one real session and −0.20 on another of the same user.
    /// Real session B, fitted at ~570 mm, tested on 23 targets looked at later from ~700 mm with the head 70 mm lower
    /// (`sightline-bench session A B --posture <later>`): 2.78° → 1.71° per target (signed dy +176 → +12 pt), per
    /// frame 3.01° → 2.07°; still validation A 1.21° → 1.24°, B 1.78° → 1.47°; MPII 16 / 100 samples 4.44° → 4.36°,
    /// 3.78° → 3.69°.
    public var cameraRayPriorMean = (pitch: 0.23, yaw: 0.0)
    public var cameraRayPriorSD = (own: 0.18, cross: 0.17)

    public init() {}
}

public struct TargetResidual: Codable, Sendable, Equatable {
    public var targetID: Int
    public var targetMM: Vec2
    public var isHeadSweep: Bool
    public var samplesUsed: Int
    public var samplesDropped: Int
    /// Angular error of the mean prediction with the final model (in-sample), degrees.
    public var fitErrorDegrees: Double
    /// The same with this target held out of the fit. Nil when cross-validation was not possible.
    public var cvErrorDegrees: Double?
}

public struct CandidateScore: Codable, Sendable, Equatable {
    public var featureSet: GazeFeatureSet
    public var eligible: Bool
    /// Ridge strength chosen by CV; for `.personal`, the estimated per-target noise (degrees) that scales its prior penalties.
    public var ridgePitch: Double
    public var ridgeYaw: Double
    /// Leave-one-target-out per-sample RMS angular error, degrees (in-sample for the passthrough).
    public var cvRMSDegrees: Double
}

public struct CalibrationFit: Sendable {
    public var model: GazeModel
    /// Name of the chosen feature set of the primary (network-based) map.
    public var candidate: String
    /// Mean over targets of the held-out angular error of the mean prediction, degrees. Nil with a single target.
    public var cvErrorDegrees: Double?
    /// Held-out per-sample RMS angular error (includes frame noise), degrees.
    public var cvRMSDegrees: Double?
    /// Mean over targets of the passthrough model's error on the same cleaned samples, degrees.
    public var uncalibratedErrorDegrees: Double
    public var candidates: [CandidateScore]
    public var fallbackCandidate: String
    public var residuals: [TargetResidual]
    public var samplesUsed: Int
    public var samplesDropped: Int
    /// True when the data looked implausible (the eye data predicted the held-out targets hardly better than their
    /// mean position did, see `CalibrationOptions.maxCVToConstantRatio`) and the uncalibrated model was kept.
    public var isRejected: Bool
}

public struct TargetEvaluation: Codable, Sendable, Equatable {
    public var targetID: Int
    public var targetMM: Vec2
    public var sampleCount: Int
    public var meanPredictedMM: Vec2?
    public var errorDegrees: Double
    public var errorMM: Double?
}

public struct CalibrationEvaluation: Codable, Sendable, Equatable {
    public var targets: [TargetEvaluation]
    /// Mean over targets of the angular error of the mean prediction (accuracy), degrees.
    public var meanErrorDegrees: Double
    public var maxErrorDegrees: Double
    public var meanErrorMM: Double
    /// RMS of sample-to-sample angular differences within each target (precision, RMS-S2S), degrees.
    public var precisionDegrees: Double
}

public enum GazeCalibrator {
    // MARK: Fit

    public static func fit(samples: [CalibrationSample], screen: ScreenGeometry, options: CalibrationOptions = .init()) -> CalibrationFit {
        let prepared = prepare(samples: samples, screen: screen, options: options)
        let rows = prepared.rows

        let netRows = rows.filter { $0.obs.networkGaze != nil }
        let primary = fitPersonal(rows: netRows, options: options)
        let fallback = fitMap(rows: rows, candidates: GazeFeatureSet.geometricCandidates, targets: prepared.targets, options: options)
        let model = GazeModel(primary: primary.map, fallback: fallback.map)

        // Per-target residuals with the final model.
        var residuals: [TargetResidual] = []
        for (ti, t) in prepared.targets.enumerated() {
            let tr = rows.filter { $0.target == ti }
            var fitErr = Double.nan
            if !tr.isEmpty {
                var sum = Vec2.zero, wsum = 0.0
                for r in tr {
                    let p = model.predictAngles(r.obs)
                    sum += r.weight * Vec2(p.pitch - r.label.pitch, (p.yaw - r.label.yaw) * cos(r.label.pitch))
                    wsum += r.weight
                }
                fitErr = degrees(simd_length(sum / wsum))
            }
            residuals.append(TargetResidual(targetID: t.id, targetMM: t.targetMM, isHeadSweep: t.isSweep,
                                            samplesUsed: tr.count, samplesDropped: t.dropped,
                                            fitErrorDegrees: fitErr, cvErrorDegrees: primary.targetCV[ti]))
        }

        return CalibrationFit(model: model, candidate: primary.map.featureSet.rawValue,
                              cvErrorDegrees: primary.cvAccuracy, cvRMSDegrees: primary.cvRMS,
                              uncalibratedErrorDegrees: primary.uncalibratedAccuracy,
                              candidates: primary.scores, fallbackCandidate: fallback.map.featureSet.rawValue,
                              residuals: residuals, samplesUsed: rows.count, samplesDropped: samples.count - rows.count,
                              isRejected: primary.rejected)
    }

    // MARK: Evaluate

    public static func evaluate(model: GazeModel, samples: [CalibrationSample], screen: ScreenGeometry) -> CalibrationEvaluation {
        var order: [Int] = []
        var byTarget: [Int: [CalibrationSample]] = [:]
        for s in samples where !s.observation.eyesClosed {
            if byTarget[s.targetID] == nil { order.append(s.targetID) }
            byTarget[s.targetID, default: []].append(s)
        }
        var targets: [TargetEvaluation] = []
        var s2s: [Double] = []
        for id in order {
            let group = byTarget[id]!.sorted { $0.observation.timestamp < $1.observation.timestamp }
            var predSum = Vec2.zero, labelSum = Vec2.zero
            var mmSum = Vec2.zero, mmCount = 0
            var previous: GazeAngles?
            for s in group {
                let p = model.predictAngles(s.observation)
                let l = screen.angles(from: s.observation.headPosition, toScreenMM: s.targetMM)
                predSum += Vec2(p.pitch, p.yaw)
                labelSum += Vec2(l.pitch, l.yaw)
                if let mm = screen.intersect(origin: s.observation.headPosition, direction: p.vector) { mmSum += mm; mmCount += 1 }
                if let q = previous { s2s.append(degrees(p.angle(to: q))) }
                previous = p
            }
            let n = Double(group.count)
            let mp = predSum / n, ml = labelSum / n
            let err = degrees(GazeAngles(pitch: mp.x, yaw: mp.y).angle(to: GazeAngles(pitch: ml.x, yaw: ml.y)))
            let meanMM = mmCount > 0 ? mmSum / Double(mmCount) : nil
            targets.append(TargetEvaluation(targetID: id, targetMM: group[0].targetMM, sampleCount: group.count,
                                            meanPredictedMM: meanMM, errorDegrees: err,
                                            errorMM: meanMM.map { simd_distance($0, group[0].targetMM) }))
        }
        let errs = targets.map(\.errorDegrees)
        let mms = targets.compactMap(\.errorMM)
        return CalibrationEvaluation(targets: targets, meanErrorDegrees: RobustStats.mean(errs), maxErrorDegrees: errs.max() ?? .nan,
                                     meanErrorMM: RobustStats.mean(mms), precisionDegrees: RobustStats.rms(s2s))
    }

    // MARK: - Internals

    struct Row {
        var obs: FaceObservation
        var label: GazeAngles
        var weight: Double
        var group: Int
        var target: Int
    }

    struct TargetInfo {
        var id: Int
        var targetMM: Vec2
        var isSweep: Bool
        var dropped: Int
    }

    struct Prepared {
        var rows: [Row]
        var targets: [TargetInfo]
        var groupCount: Int
    }

    /// Labels, per-target outlier cleaning, head-sweep detection, pose bins and weights.
    static func prepare(samples: [CalibrationSample], screen: ScreenGeometry, options: CalibrationOptions) -> Prepared {
        var order: [Int] = []
        var byTarget: [Int: [CalibrationSample]] = [:]
        for s in samples {
            if byTarget[s.targetID] == nil { order.append(s.targetID) }
            byTarget[s.targetID, default: []].append(s)
        }
        var rows: [Row] = []
        var targets: [TargetInfo] = []
        var groupCount = 0
        for id in order {
            let all = byTarget[id]!
            var candidates = all.filter {
                !$0.observation.eyesClosed && $0.observation.confidence >= options.minConfidence && $0.weight > 0
                    && $0.observation.headPosition.z > 0
            }
            let labels = candidates.map { screen.angles(from: $0.observation.headPosition, toScreenMM: $0.targetMM) }

            // Residual of each prior against the label: near-constant within a target for fixations and head sweeps
            // alike, so blinks and frames with the eye still in transit stand out.
            var keep = [Bool](repeating: true, count: candidates.count)
            let floor = radians(options.madFloorDegrees)
            func clean(_ values: [Double?]) {
                let present = values.compactMap { $0 }
                guard present.count >= 3 else { return }
                let med = RobustStats.median(present)
                let sigma = max(RobustStats.robustSigma(present), floor)
                for (i, v) in values.enumerated() {
                    if let v, abs(v - med) > options.outlierThreshold * sigma { keep[i] = false }
                }
            }
            let geo = candidates.map { geometricGaze($0.observation) }
            clean(candidates.indices.map { i in candidates[i].observation.networkGaze.map { $0.pitch - labels[i].pitch } })
            clean(candidates.indices.map { i in candidates[i].observation.networkGaze.map { $0.yaw - labels[i].yaw } })
            clean(candidates.indices.map { i in geo[i].pitch - labels[i].pitch })
            clean(candidates.indices.map { i in geo[i].yaw - labels[i].yaw })

            var kept: [(CalibrationSample, GazeAngles)] = []
            for i in candidates.indices where keep[i] { kept.append((candidates[i], labels[i])) }
            candidates = kept.map(\.0)
            let dropped = all.count - kept.count
            let tIndex = targets.count
            guard kept.count >= options.minSamplesPerTarget else {
                targets.append(TargetInfo(id: id, targetMM: all[0].targetMM, isSweep: false, dropped: all.count))
                continue
            }

            // Head sweep detection and pose bins.
            let yaws = kept.map { $0.0.observation.headYawPitchRoll.x }
            let pitches = kept.map { $0.0.observation.headYawPitchRoll.y }
            let range = max(RobustStats.quantile(yaws, 0.9) - RobustStats.quantile(yaws, 0.1),
                            RobustStats.quantile(pitches, 0.9) - RobustStats.quantile(pitches, 0.1))
            let isSweep = range > radians(options.sweepRangeDegrees)
            var bins = [Int](repeating: 0, count: kept.count)
            if isSweep {
                let n = max(1, options.sweepBinsPerAxis)
                let qy = (1..<n).map { RobustStats.quantile(yaws, Double($0) / Double(n)) }
                let qp = (1..<n).map { RobustStats.quantile(pitches, Double($0) / Double(n)) }
                for i in kept.indices { bins[i] = qy.filter { yaws[i] >= $0 }.count + n * qp.filter { pitches[i] >= $0 }.count }
            }
            let usedBins = Array(Set(bins)).sorted()
            for b in usedBins {
                let members = kept.indices.filter { bins[$0] == b }
                let wsum = members.reduce(0.0) { $0 + kept[$1].0.weight }
                let groupWeight = (isSweep ? options.sweepBinWeight : 1) * wsum / Double(members.count)
                for i in members {
                    rows.append(Row(obs: kept[i].0.observation, label: kept[i].1,
                                    weight: kept[i].0.weight / wsum * groupWeight, group: groupCount, target: tIndex))
                }
                groupCount += 1
            }
            targets.append(TargetInfo(id: id, targetMM: all[0].targetMM, isSweep: isSweep, dropped: dropped))
        }
        return Prepared(rows: rows, targets: targets, groupCount: groupCount)
    }

    struct MapFit {
        var map: GazeMap
        var scores: [CandidateScore]
        var cvRMS: Double?
        var cvAccuracy: Double?
        var uncalibratedAccuracy: Double
        var targetCV: [Int: Double]
        var rejected = false
    }

    /// Design matrix for one candidate: rows [1, standardised features], plus residual targets.
    struct Design {
        var featureSet: GazeFeatureSet
        var mean: [Double]
        var scale: [Double]
        var x: [[Double]]
        var rp: [Double]
        var ry: [Double]
        var cosPitch: [Double]
    }

    static func design(_ fs: GazeFeatureSet, rows: [Row]) -> Design {
        let p = fs.featureCount
        var raw: [[Double]] = []
        var rp: [Double] = [], ry: [Double] = [], cp: [Double] = []
        let template = GazeMap.passthrough(fs.prior)
        for r in rows {
            raw.append(fs.features(r.obs, network: r.obs.networkGaze))
            let prior = template.prior(r.obs)!
            rp.append(r.label.pitch - prior.pitch)
            ry.append(r.label.yaw - prior.yaw)
            cp.append(cos(r.label.pitch))
        }
        let wsum = rows.reduce(0.0) { $0 + $1.weight }
        var mean = [Double](repeating: 0, count: p), scale = fs.nominalScales
        for j in 0..<p {
            var m = 0.0
            for i in rows.indices { m += rows[i].weight * raw[i][j] }
            m /= wsum
            var v = 0.0
            for i in rows.indices { v += rows[i].weight * (raw[i][j] - m) * (raw[i][j] - m) }
            mean[j] = m
            if !fs.usesFixedScales { scale[j] = max(scale[j], (v / wsum).squareRoot()) }
        }
        let x = raw.map { f in [1.0] + (0..<p).map { (f[$0] - mean[$0]) / scale[$0] } }
        return Design(featureSet: fs, mean: mean, scale: scale, x: x, rp: rp, ry: ry, cosPitch: cp)
    }

    static func fitMap(rows: [Row], candidates: [GazeFeatureSet], targets: [TargetInfo], options: CalibrationOptions) -> MapFit {
        let prior = candidates[0].prior
        let passthrough = GazeMap.passthrough(prior)
        guard !rows.isEmpty else {
            return MapFit(map: passthrough, scores: [], cvRMS: nil, cvAccuracy: nil, uncalibratedAccuracy: .nan, targetCV: [:])
        }
        let groups = Array(Set(rows.map(\.group))).sorted()
        let groupIndex = Dictionary(uniqueKeysWithValues: groups.enumerated().map { ($1, $0) })
        let g = rows.map { groupIndex[$0.group]! }
        let nGroups = groups.count
        let wTotal = rows.reduce(0.0) { $0 + $1.weight }

        // Passthrough scores (no fitting, so in-sample is honest).
        let base = design(candidates[0], rows: rows)
        let zeroErrP = base.rp, zeroErrY = zip(base.ry, base.cosPitch).map { $0 * $1 }
        let uncalRMS = degrees(weightedRMS(zeroErrP, zeroErrY, rows))
        let uncalAcc = accuracy(errP: zeroErrP, errY: zeroErrY, rows: rows).mean

        var scores = [CandidateScore(featureSet: candidates[0], eligible: true, ridgePitch: 0, ridgeYaw: 0, cvRMSDegrees: uncalRMS)]

        if nGroups == 1 {
            // Cannot validate: a shrunken constant offset is the only safe correction.
            let d = design(.init(rawValue: prior == .network ? "bias" : "geometricBias")!, rows: rows)
            let sol = solve(d, rows: rows, include: { _ in true }, ridgeP: 0, ridgeY: 0, interceptRidge: options.singleTargetRidge * wTotal)
            let map = makeMap(d, sol)
            return MapFit(map: map, scores: scores, cvRMS: nil, cvAccuracy: nil, uncalibratedAccuracy: uncalAcc, targetCV: [:])
        }

        struct Best { var fs: GazeFeatureSet; var d: Design?; var lp: Double; var ly: Double; var score: Double }
        var evaluated: [Best] = [Best(fs: candidates[0], d: nil, lp: 0, ly: 0, score: uncalRMS)]
        for fs in candidates.dropFirst() {
            let eligible = nGroups >= fs.featureCount + 2
            guard eligible else {
                scores.append(CandidateScore(featureSet: fs, eligible: false, ridgePitch: .nan, ridgeYaw: .nan, cvRMSDegrees: .nan))
                continue
            }
            let d = design(fs, rows: rows)
            let acc = Accumulator(d, rows: rows, groupOf: g, nGroups: nGroups)
            var bestP = (Double.infinity, 0.0), bestY = (Double.infinity, 0.0)
            let grid = fs.featureCount == 0 ? [options.ridgeGrid[0]] : options.ridgeGrid
            for lam in grid {
                let cv = acc.crossValidate(ridgeP: lam, ridgeY: lam, interceptRidge: options.interceptRidge)
                let sp = cv.errP.indices.reduce(0.0) { $0 + rows[$1].weight * cv.errP[$1] * cv.errP[$1] }
                let sy = cv.errY.indices.reduce(0.0) { $0 + rows[$1].weight * cv.errY[$1] * cv.errY[$1] }
                if sp < bestP.0 { bestP = (sp, lam) }
                if sy < bestY.0 { bestY = (sy, lam) }
            }
            let score = degrees(((bestP.0 + bestY.0) / wTotal).squareRoot())
            scores.append(CandidateScore(featureSet: fs, eligible: true, ridgePitch: bestP.1, ridgeYaw: bestY.1, cvRMSDegrees: score))
            evaluated.append(Best(fs: fs, d: d, lp: bestP.1, ly: bestY.1, score: score))
        }

        let bestScore = evaluated.map(\.score).min()!
        let chosen = evaluated.first { $0.score <= bestScore * (1 + options.simplerTolerance) }!

        guard let d = chosen.d else {
            return MapFit(map: passthrough, scores: scores, cvRMS: uncalRMS, cvAccuracy: uncalAcc, uncalibratedAccuracy: uncalAcc,
                          targetCV: accuracy(errP: zeroErrP, errY: zeroErrY, rows: rows).perTarget)
        }
        let acc = Accumulator(d, rows: rows, groupOf: g, nGroups: nGroups)
        let cv = acc.crossValidate(ridgeP: chosen.lp, ridgeY: chosen.ly, interceptRidge: options.interceptRidge)
        let cvAcc = accuracy(errP: cv.errP, errY: cv.errY, rows: rows)
        let sol = solve(d, rows: rows, include: { _ in true }, ridgeP: chosen.lp,
                        ridgeY: chosen.ly, interceptRidge: options.interceptRidge)
        return MapFit(map: makeMap(d, sol), scores: scores, cvRMS: chosen.score, cvAccuracy: cvAcc.mean,
                      uncalibratedAccuracy: uncalAcc, targetCV: cvAcc.perTarget)
    }

    /// Prior standard deviations of the `.personal` correction, degrees per unit of standardised feature (index 0 =
    /// intercept, then `GazeFeatureSet.personal` order). Root-mean-square over people of the per-person least-squares
    /// coefficients (minus their estimation noise), MPIIFaceGaze even-numbered people, 200 photos each; validated on
    /// the odd-numbered ones. Small values mark corrections real people barely need (e.g. head roll → pitch).
    static let personalPriorPitch: [Double] = [5.75, 2.55, 1.9, 1.7, 1.55, 0.9, 1.65, 0.95, 1.4, 0.2, 1.85]
    static let personalPriorYaw: [Double] = [2.5, 0.35, 5.8, 2.9, 2.2, 2.1, 2.1, 2.95, 0.4, 0.65, 0.55]

    /// The network-prior map: one Bayesian ridge regression (`.personalCameraRay` features, population prior on every
    /// coefficient, zero-mean except the eye-to-camera pitch term) instead of picking among candidate feature sets,
    /// because with one noisy sample per target the cross-validated choice between candidates is itself noise. The only quantity estimated by cross-validation is
    /// the per-target noise level that trades the prior against the data, so the fit sharpens smoothly with N.
    static func fitPersonal(rows: [Row], options: CalibrationOptions) -> MapFit {
        let fs = options.personalFeatureSet == .personal ? GazeFeatureSet.personal : .personalCameraRay
        let passthrough = GazeMap.passthrough(.network)
        guard !rows.isEmpty else {
            return MapFit(map: passthrough, scores: [], cvRMS: nil, cvAccuracy: nil, uncalibratedAccuracy: .nan, targetCV: [:])
        }
        let groups = Array(Set(rows.map(\.group))).sorted()
        let groupIndex = Dictionary(uniqueKeysWithValues: groups.enumerated().map { ($1, $0) })
        let g = rows.map { groupIndex[$0.group]! }
        let nGroups = groups.count

        var d = design(fs, rows: rows)
        let zeroErrP = d.rp, zeroErrY = zip(d.ry, d.cosPitch).map { $0 * $1 }
        let uncalRMS = degrees(weightedRMS(zeroErrP, zeroErrY, rows))
        let uncalAcc = accuracy(errP: zeroErrP, errY: zeroErrY, rows: rows)
        // Prior means (coefficient index → value per standardised unit): fit the deviation from them.
        var meanP = [Int: Double](), meanY = [Int: Double]()
        if fs == .personalCameraRay {
            meanP[11] = options.cameraRayPriorMean.pitch * fs.nominalScales[10]
            meanY[12] = options.cameraRayPriorMean.yaw * fs.nominalScales[11]
        }
        for i in d.rp.indices {
            for (j, mu) in meanP { d.rp[i] -= mu * d.x[i][j] }
            for (j, mu) in meanY { d.ry[i] -= mu * d.x[i][j] }
        }
        var scores = [CandidateScore(featureSet: .uncalibrated, eligible: true, ridgePitch: 0, ridgeYaw: 0, cvRMSDegrees: uncalRMS)]

        if nGroups == 1 {
            // Cannot validate: a shrunken constant offset is the only safe correction.
            let b = design(.bias, rows: rows)
            let wTotal = rows.reduce(0.0) { $0 + $1.weight }
            let sol = solve(b, rows: rows, include: { _ in true }, ridgeP: 0, ridgeY: 0, interceptRidge: options.singleTargetRidge * wTotal)
            return MapFit(map: makeMap(b, sol), scores: scores, cvRMS: nil, cvAccuracy: nil, uncalibratedAccuracy: uncalAcc.mean, targetCV: [:])
        }

        // The regression runs on group means (one point per fixation target or sweep pose bin). Frames of one group
        // share a label, so their feature jitter carries no information about the mapping; left in, it lets a few
        // targets pin down many coefficients.
        let m = fs.featureCount + 1
        var ax = [[Double]](repeating: [Double](repeating: 0, count: m), count: nGroups)
        var arp = [Double](repeating: 0, count: nGroups), ary = arp, acp = arp, aw = arp, alp = arp, aly = arp
        var aRows: [Row] = []
        for i in rows.indices {
            let k = g[i], w = rows[i].weight
            for j in 0..<m { ax[k][j] += w * d.x[i][j] }
            arp[k] += w * d.rp[i]; ary[k] += w * d.ry[i]; acp[k] += w * d.cosPitch[i]
            alp[k] += w * rows[i].label.pitch; aly[k] += w * rows[i].label.yaw; aw[k] += w
        }
        for k in 0..<nGroups {
            let first = rows[g.firstIndex(of: k)!]
            for j in 0..<m { ax[k][j] /= aw[k] }
            arp[k] /= aw[k]; ary[k] /= aw[k]; acp[k] /= aw[k]; alp[k] /= aw[k]; aly[k] /= aw[k]
            aRows.append(Row(obs: first.obs, label: GazeAngles(pitch: alp[k], yaw: aly[k]), weight: aw[k], group: k, target: first.target))
        }
        let ad = Design(featureSet: fs, mean: d.mean, scale: d.scale, x: ax, rp: arp, ry: ary, cosPitch: acp)
        let ag = Array(0..<nGroups)

        func tau(_ v: [Double]) -> [Double] { v.map { radians(max($0, options.priorFloorDegrees) * options.priorScale) } }
        var tauP = tau(personalPriorPitch), tauY = tau(personalPriorYaw)
        if fs == .personalCameraRay {
            let own = options.cameraRayPriorSD.own * options.priorScale, cross = options.cameraRayPriorSD.cross * options.priorScale
            tauP += [own * fs.nominalScales[10], cross * fs.nominalScales[11]]
            tauY += [cross * fs.nominalScales[10], own * fs.nominalScales[11]]
        }
        func penalties(_ s2: Double) -> (p: [Double], y: [Double]) { (tauP.map { s2 / ($0 * $0) }, tauY.map { s2 / ($0 * $0) }) }
        func meanSquare(_ errP: [Double], _ errY: [Double], _ r: [Row]) -> Double {
            var s = 0.0, w = 0.0
            for k in r.indices { s += r[k].weight * (errP[k] * errP[k] + errY[k] * errY[k]); w += r[k].weight }
            return s / w / 2
        }

        // Noise level: fixed point of "cross-validated residual variance of the fit it implies".
        let floor2 = radians(options.noiseFloorDegrees) * radians(options.noiseFloorDegrees)
        var s2 = radians(options.initialNoiseDegrees) * radians(options.initialNoiseDegrees)
        var acc = Accumulator(ad, rows: aRows, groupOf: ag, nGroups: nGroups)
        for _ in 0..<4 {
            let pen = penalties(s2)
            let cv = acc.crossValidate(penP: pen.p, penY: pen.y)
            s2 = max(meanSquare(cv.errP, cv.errY, aRows), floor2)
        }

        // Robust re-weighting of whole groups (blinks, a glance away from the dot, a bad face fit).
        if options.huberThreshold > 0 {
            let c = options.huberThreshold * s2.squareRoot()
            var weighted = aRows
            for _ in 0..<3 {
                let pen = penalties(s2)
                let sol = solve(ad, rows: weighted, include: { _ in true }, penP: pen.p, penY: pen.y)
                for k in 0..<nGroups {
                    var pp = 0.0, py = 0.0
                    for j in 0..<m { pp += sol.betaP[j] * ax[k][j]; py += sol.betaY[j] * ax[k][j] }
                    let r = simd_length(Vec2(pp - arp[k], (py - ary[k]) * acp[k])) / 2.0.squareRoot()
                    weighted[k].weight = aRows[k].weight * (r <= c ? 1 : c / r)
                }
            }
            aRows = weighted
            acc = Accumulator(ad, rows: aRows, groupOf: ag, nGroups: nGroups)
        }

        let pen = penalties(s2)
        // Held-out errors per frame: each frame is predicted by the fit without its group.
        let folds = acc.foldSolutions(penP: pen.p, penY: pen.y)
        var cvP = [Double](repeating: 0, count: rows.count), cvY = cvP
        for i in rows.indices {
            let s = folds[g[i]]
            var pp = 0.0, py = 0.0
            for j in 0..<m { pp += s.betaP[j] * d.x[i][j]; py += s.betaY[j] * d.x[i][j] }
            cvP[i] = pp - d.rp[i]; cvY[i] = (py - d.ry[i]) * d.cosPitch[i]
        }
        let cvAcc = accuracy(errP: cvP, errY: cvY, rows: rows)
        let cvRMS = degrees(weightedRMS(cvP, cvY, rows))
        let noise = degrees(s2.squareRoot())
        scores.append(CandidateScore(featureSet: fs, eligible: true, ridgePitch: noise, ridgeYaw: noise, cvRMSDegrees: cvRMS))

        // Garbage guard: do the eyes explain the labels better than the labels' own mean does?
        let wAll = aw.reduce(0, +)
        let lTotal = (0..<nGroups).reduce(Vec2.zero) { $0 + aw[$1] * Vec2(alp[$1], aly[$1]) }
        var constP = [Double](repeating: 0, count: rows.count), constY = constP
        for i in rows.indices {
            let k = g[i], rest = (lTotal - aw[k] * Vec2(alp[k], aly[k])) / max(wAll - aw[k], 1e-12), l = rows[i].label
            constP[i] = rest.x - l.pitch
            constY[i] = (rest.y - l.yaw) * cos(l.pitch)
        }
        let constAcc = accuracy(errP: constP, errY: constY, rows: rows).mean
        if nGroups >= options.minGroupsForPlausibility && cvAcc.mean > options.maxCVToConstantRatio * constAcc {
            return MapFit(map: passthrough, scores: scores, cvRMS: uncalRMS, cvAccuracy: uncalAcc.mean,
                          uncalibratedAccuracy: uncalAcc.mean, targetCV: uncalAcc.perTarget, rejected: true)
        }

        var sol = solve(ad, rows: aRows, include: { _ in true }, penP: pen.p, penY: pen.y)
        for (j, mu) in meanP { sol.betaP[j] += mu }
        for (j, mu) in meanY { sol.betaY[j] += mu }
        return MapFit(map: makeMap(d, sol), scores: scores, cvRMS: cvRMS, cvAccuracy: cvAcc.mean,
                      uncalibratedAccuracy: uncalAcc.mean, targetCV: cvAcc.perTarget)
    }

    static func weightedRMS(_ ep: [Double], _ ey: [Double], _ rows: [Row]) -> Double {
        var s = 0.0, w = 0.0
        for i in rows.indices { s += rows[i].weight * (ep[i] * ep[i] + ey[i] * ey[i]); w += rows[i].weight }
        return (s / w).squareRoot()
    }

    /// Angular error (degrees) of each target's weighted mean signed error, and their mean.
    static func accuracy(errP: [Double], errY: [Double], rows: [Row]) -> (mean: Double, perTarget: [Int: Double]) {
        var sums: [Int: (Vec2, Double)] = [:]
        for i in rows.indices {
            let t = rows[i].target
            let cur = sums[t] ?? (.zero, 0)
            sums[t] = (cur.0 + rows[i].weight * Vec2(errP[i], errY[i]), cur.1 + rows[i].weight)
        }
        var per: [Int: Double] = [:]
        for (t, v) in sums { per[t] = degrees(simd_length(v.0 / v.1)) }
        return (RobustStats.mean(Array(per.values)), per)
    }

    struct Solution { var betaP: [Double]; var betaY: [Double] }

    static func solve(_ d: Design, rows: [Row], include: (Int) -> Bool, ridgeP: Double, ridgeY: Double, interceptRidge: Double) -> Solution {
        let m = d.featureSet.featureCount + 1
        return solve(d, rows: rows, include: include, penP: [interceptRidge] + [Double](repeating: ridgeP, count: m - 1),
                     penY: [interceptRidge] + [Double](repeating: ridgeY, count: m - 1))
    }

    static func solve(_ d: Design, rows: [Row], include: (Int) -> Bool, penP: [Double], penY: [Double]) -> Solution {
        let m = d.featureSet.featureCount + 1
        var a = [Double](repeating: 0, count: m * m), bp = [Double](repeating: 0, count: m), by = bp
        for i in rows.indices where include(i) {
            let x = d.x[i], w = rows[i].weight
            for r in 0..<m {
                bp[r] += w * x[r] * d.rp[i]
                by[r] += w * x[r] * d.ry[i]
                for c in 0..<m { a[r * m + c] += w * x[r] * x[c] }
            }
        }
        return solveNormal(a: a, bp: bp, by: by, m: m, penP: penP, penY: penY)
    }

    static func solveNormal(a: [Double], bp: [Double], by: [Double], m: Int, ridgeP: Double, ridgeY: Double, interceptRidge: Double) -> Solution {
        solveNormal(a: a, bp: bp, by: by, m: m, penP: [interceptRidge] + [Double](repeating: ridgeP, count: m - 1),
                    penY: [interceptRidge] + [Double](repeating: ridgeY, count: m - 1))
    }

    /// Per-coefficient penalties (index 0 = intercept).
    static func solveNormal(a: [Double], bp: [Double], by: [Double], m: Int, penP: [Double], penY: [Double]) -> Solution {
        let zero = [Double](repeating: 0, count: m)
        let sp = SmallLinearAlgebra.ridgeSolve(a, n: m, penalty: penP, rhs: [bp])?[0] ?? zero
        let sy = SmallLinearAlgebra.ridgeSolve(a, n: m, penalty: penY, rhs: [by])?[0] ?? zero
        return Solution(betaP: sp, betaY: sy)
    }

    static func makeMap(_ d: Design, _ s: Solution) -> GazeMap {
        GazeMap(featureSet: d.featureSet, mean: d.mean, scale: d.scale,
                weightsPitch: Array(s.betaP.dropFirst()), weightsYaw: Array(s.betaY.dropFirst()),
                interceptPitch: s.betaP[0], interceptYaw: s.betaY[0])
    }

    /// Per-group normal-equation contributions, so each leave-one-group-out fold is "total minus group".
    struct Accumulator {
        let d: Design
        let rows: [Row]
        let groupOf: [Int]
        let m: Int
        var aG: [[Double]]
        var bpG: [[Double]]
        var byG: [[Double]]
        var aT: [Double]
        var bpT: [Double]
        var byT: [Double]

        init(_ d: Design, rows: [Row], groupOf: [Int], nGroups: Int) {
            self.d = d; self.rows = rows; self.groupOf = groupOf
            m = d.featureSet.featureCount + 1
            aG = Array(repeating: [Double](repeating: 0, count: m * m), count: nGroups)
            bpG = Array(repeating: [Double](repeating: 0, count: m), count: nGroups)
            byG = bpG
            for i in rows.indices {
                let x = d.x[i], w = rows[i].weight, gi = groupOf[i]
                for r in 0..<m {
                    bpG[gi][r] += w * x[r] * d.rp[i]
                    byG[gi][r] += w * x[r] * d.ry[i]
                    for c in 0..<m { aG[gi][r * m + c] += w * x[r] * x[c] }
                }
            }
            aT = [Double](repeating: 0, count: m * m); bpT = [Double](repeating: 0, count: m); byT = bpT
            for gi in 0..<nGroups {
                for k in 0..<(m * m) { aT[k] += aG[gi][k] }
                for k in 0..<m { bpT[k] += bpG[gi][k]; byT[k] += byG[gi][k] }
            }
        }

        /// Out-of-fold errors (pitch, yaw·cos(pitch)) for every row.
        func crossValidate(ridgeP: Double, ridgeY: Double, interceptRidge: Double) -> (errP: [Double], errY: [Double]) {
            crossValidate(penP: [interceptRidge] + [Double](repeating: ridgeP, count: m - 1),
                          penY: [interceptRidge] + [Double](repeating: ridgeY, count: m - 1))
        }

        /// The fit without each group, in group order.
        func foldSolutions(penP: [Double], penY: [Double]) -> [Solution] {
            aG.indices.map { gi in
                let a = zip(aT, aG[gi]).map { $0 - $1 }
                let bp = zip(bpT, bpG[gi]).map { $0 - $1 }
                let by = zip(byT, byG[gi]).map { $0 - $1 }
                return GazeCalibrator.solveNormal(a: a, bp: bp, by: by, m: m, penP: penP, penY: penY)
            }
        }

        func crossValidate(penP: [Double], penY: [Double]) -> (errP: [Double], errY: [Double]) {
            var errP = [Double](repeating: 0, count: rows.count), errY = errP
            let solutions = foldSolutions(penP: penP, penY: penY)
            for i in rows.indices {
                let s = solutions[groupOf[i]], x = d.x[i]
                var pp = 0.0, py = 0.0
                for k in 0..<m { pp += s.betaP[k] * x[k]; py += s.betaY[k] * x[k] }
                errP[i] = pp - d.rp[i]
                errY[i] = (py - d.ry[i]) * d.cosPitch[i]
            }
            return (errP, errY)
        }
    }
}
