import Foundation
import simd

/// Kind of a calibration dot. Mirrors `CalibrationTarget.Kind` (SightlineKit), which this module cannot see.
public enum CalibrationDotKind: String, Codable, Sendable, CaseIterable {
    case fit, headSweep, validation
}

/// One frame accepted for a calibration dot.
public struct CalibrationRunSample: Sendable {
    public var observation: FaceObservation
    /// Dot position when the frame was captured, display points.
    public var targetPoint: Vec2
    public var targetID: Int
    public var kind: CalibrationDotKind
    /// The user taught this target in refinement: the fitted model gets a local correction that lands on it.
    public var taught: Bool

    public init(observation: FaceObservation, targetPoint: Vec2, targetID: Int, kind: CalibrationDotKind, taught: Bool = false) {
        self.observation = observation; self.targetPoint = targetPoint; self.targetID = targetID; self.kind = kind
        self.taught = taught
    }
}

/// Measured result for one validation dot, display points.
public struct CalibrationRunTarget: Codable, Sendable, Equatable {
    public var targetID: Int
    public var target: Vec2
    public var prediction: Vec2
    public var errorDegrees: Double
    public var errorMM: Double
}

public struct CalibrationRunResult: Sendable {
    /// The model to use from now on.
    public var model: GazeModel
    public var accuracyDegrees: Double
    public var accuracyMM: Double
    public var precisionDegrees: Double
    public var fitTargetCount: Int
    public var sampleCount: Int
    public var validation: [CalibrationRunTarget]
    /// Median viewing distance over all samples, mm.
    public var distanceMM: Double
    /// One-line description of the fit for the log.
    public var detail: String
    /// The fit on the fit dots alone; nil for a verify-only run.
    public var fit: CalibrationFit?
    /// The model that was measured on the validation dots (before the final refit on every dot).
    public var measuredModel: GazeModel
}

public enum CalibrationRunError: Error, Equatable {
    case notEnoughData
    /// The fit failed its plausibility check; `detail` is the log line.
    case rejected(detail: String)
}

public enum CalibrationRun {
    /// Fits the personal model from the frames gathered during a calibration and measures it on the validation dots.
    /// Pure: no engine state. `currentModel` is kept (and re-measured) when no fit dots were shown.
    public static func run(samples collected: [CalibrationRunSample], currentModel: GazeModel,
                           screen: ScreenGeometry, options: CalibrationOptions = .init()) throws -> CalibrationRunResult {
        func samples(_ keep: (CalibrationRunSample) -> Bool) -> [CalibrationSample] {
            collected.filter(keep).map {
                CalibrationSample(observation: $0.observation, targetMM: screen.mm(fromPoints: $0.targetPoint), targetID: $0.targetID)
            }
        }
        let fitSamples = samples { $0.kind != .validation }
        let validationSamples = samples { $0.kind == .validation }
        let fitTargets = Set(fitSamples.map(\.targetID))
        let enoughPerTarget = Dictionary(grouping: fitSamples, by: \.targetID).values.filter { $0.count >= 8 }.count

        var model = currentModel
        var crossValidated: Double?
        var detail = "verify only"
        var fitResult: CalibrationFit?
        if !fitTargets.isEmpty {
            guard enoughPerTarget >= 5 else { throw CalibrationRunError.notEnoughData }
            let fit = GazeCalibrator.fit(samples: fitSamples, screen: screen, options: options)
            fitResult = fit
            let scores = fit.candidates.filter(\.eligible).map { "\($0.featureSet.rawValue) \(String(format: "%.2f", $0.cvRMSDegrees))" }
            detail = "candidate \(fit.candidate), cv \(fit.cvErrorDegrees.map { String(format: "%.2f", $0) } ?? "-")°, uncalibrated \(String(format: "%.2f", fit.uncalibratedErrorDegrees))°, used \(fit.samplesUsed), dropped \(fit.samplesDropped), candidates [\(scores.joined(separator: ", "))]"
            guard !fit.isRejected else { throw CalibrationRunError.rejected(detail: detail) }
            model = withLocalCorrection(fit.model, samples: collected.filter { $0.kind != .validation }, screen: screen, options: options)
            crossValidated = fit.cvErrorDegrees
        } else if validationSamples.isEmpty {
            throw CalibrationRunError.notEnoughData
        }

        var measuredModel = model
        var accuracyDegrees: Double, accuracyMM: Double, precision: Double
        var results: [CalibrationRunTarget] = []
        if validationSamples.isEmpty {
            // No held-out dots: report the cross-validated error of the fit instead.
            let evaluation = GazeCalibrator.evaluate(model: model, samples: fitSamples, screen: screen)
            accuracyDegrees = crossValidated ?? evaluation.meanErrorDegrees
            accuracyMM = evaluation.meanErrorDegrees > 0 ? evaluation.meanErrorMM * accuracyDegrees / evaluation.meanErrorDegrees : evaluation.meanErrorMM
            precision = evaluation.precisionDegrees
        } else {
            var evaluation = GazeCalibrator.evaluate(model: model, samples: validationSamples, screen: screen)
            if !fitTargets.isEmpty {
                let baseline = GazeCalibrator.evaluate(model: .uncalibrated, samples: validationSamples, screen: screen)
                detail += ", validation \(String(format: "%.2f", evaluation.meanErrorDegrees))° vs uncalibrated \(String(format: "%.2f", baseline.meanErrorDegrees))°"
                if baseline.meanErrorDegrees < evaluation.meanErrorDegrees {
                    // The fit made things worse on held-out dots: keep the safer model.
                    model = .uncalibrated
                    measuredModel = model
                    evaluation = baseline
                    detail += " (kept uncalibrated)"
                } else {
                    // The held-out error is measured; now let the final model learn from every dot.
                    let refit = GazeCalibrator.fit(samples: fitSamples + validationSamples, screen: screen, options: options)
                    if !refit.isRejected { model = withLocalCorrection(refit.model, samples: collected, screen: screen, options: options) }
                }
            }
            accuracyDegrees = evaluation.meanErrorDegrees
            accuracyMM = evaluation.meanErrorMM
            precision = evaluation.precisionDegrees
            results = evaluation.targets.compactMap { target in
                guard let predicted = target.meanPredictedMM, let errorMM = target.errorMM else { return nil }
                return CalibrationRunTarget(targetID: target.targetID, target: screen.points(fromMM: target.targetMM),
                                            prediction: screen.points(fromMM: predicted),
                                            errorDegrees: target.errorDegrees, errorMM: errorMM)
            }
        }
        guard accuracyDegrees.isFinite else { throw CalibrationRunError.notEnoughData }

        let distances = collected.map(\.observation.headPosition.z).sorted()
        return CalibrationRunResult(model: model, accuracyDegrees: accuracyDegrees, accuracyMM: accuracyMM,
                                    precisionDegrees: precision, fitTargetCount: fitTargets.count, sampleCount: collected.count,
                                    validation: results, distanceMM: distances.isEmpty ? 0 : distances[distances.count / 2],
                                    detail: detail, fit: fitResult, measuredModel: measuredModel)
    }
}

extension CalibrationRun {
    /// `model` (its global maps) with a local correction anchored at the taught targets among `samples`, plus weak
    /// anchors at every other non-validation target when `options.weakAnchorNoise` is set. No anchors: no correction.
    public static func withLocalCorrection(_ model: GazeModel, samples: [CalibrationRunSample], screen: ScreenGeometry,
                                           options: CalibrationOptions) -> GazeModel {
        var result = model
        result.local = nil
        let taught = Set(samples.filter(\.taught).map(\.targetID))
        let weak = options.weakAnchorNoise
        let used = samples.filter { $0.taught || (weak != nil && $0.kind != .validation) }
        guard !used.isEmpty else { return result }
        let anchors = LocalCorrection.anchors(model: result, samples: used, screen: screen,
                                              noise: { taught.contains($0) ? options.taughtAnchorNoise : weak ?? options.taughtAnchorNoise })
        result.local = LocalCorrection(anchors: anchors, widthRadians: options.anchorWidthDegrees * .pi / 180,
                                       headWidthRadians: options.anchorHeadWidthDegrees.map { $0 * .pi / 180 })
        return result
    }
}

extension GazeCalibrator {
    /// Diagnostics only: fits one feature set as given, skipping the choice between candidates (the maths of each
    /// map is `fit`'s). A network-prior set becomes the primary map over the usual geometric fallback; a geometric set
    /// becomes both maps. Nil when the data cannot support that many features.
    public static func fit(samples: [CalibrationSample], screen: ScreenGeometry, featureSet fs: GazeFeatureSet,
                           options: CalibrationOptions = .init()) -> GazeModel? {
        let prepared = prepare(samples: samples, screen: screen, options: options)
        let rows = prepared.rows
        let netRows = rows.filter { $0.obs.networkGaze != nil }
        let fallback = fitMap(rows: rows, candidates: GazeFeatureSet.geometricCandidates, targets: prepared.targets, options: options).map
        switch fs {
        case .uncalibrated:
            return GazeModel(primary: .passthrough(.network), fallback: fallback)
        case .geometricUncalibrated:
            return GazeModel(primary: .passthrough(.geometric), fallback: .passthrough(.geometric))
        case .personal, .personalCameraRay:
            var o = options
            o.personalFeatureSet = fs
            return GazeModel(primary: fitPersonal(rows: netRows, options: o).map, fallback: fallback)
        default:
            let network = fs.prior == .network
            guard let map = forcedMap(fs, rows: network ? netRows : rows, options: options) else { return nil }
            return GazeModel(primary: map, fallback: network ? fallback : map)
        }
    }

    /// `fitMap`'s ridge search and solve for a single feature set.
    static func forcedMap(_ fs: GazeFeatureSet, rows: [Row], options: CalibrationOptions) -> GazeMap? {
        guard !rows.isEmpty else { return nil }
        let groups = Array(Set(rows.map(\.group))).sorted()
        let groupIndex = Dictionary(uniqueKeysWithValues: groups.enumerated().map { ($1, $0) })
        let g = rows.map { groupIndex[$0.group]! }
        let nGroups = groups.count
        guard nGroups >= fs.featureCount + 2 else { return nil }
        let d = design(fs, rows: rows)
        let acc = Accumulator(d, rows: rows, groupOf: g, nGroups: nGroups)
        var bestP = (Double.infinity, 0.0), bestY = (Double.infinity, 0.0)
        for lam in fs.featureCount == 0 ? [options.ridgeGrid[0]] : options.ridgeGrid {
            let cv = acc.crossValidate(ridgeP: lam, ridgeY: lam, interceptRidge: options.interceptRidge)
            let sp = cv.errP.indices.reduce(0.0) { $0 + rows[$1].weight * cv.errP[$1] * cv.errP[$1] }
            let sy = cv.errY.indices.reduce(0.0) { $0 + rows[$1].weight * cv.errY[$1] * cv.errY[$1] }
            if sp < bestP.0 { bestP = (sp, lam) }
            if sy < bestY.0 { bestY = (sy, lam) }
        }
        let sol = solve(d, rows: rows, include: { _ in true }, ridgeP: bestP.1, ridgeY: bestY.1, interceptRidge: options.interceptRidge)
        return makeMap(d, sol)
    }
}
