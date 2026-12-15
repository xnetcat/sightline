// Lid-sweep replay: runs the field-of-view solver on the raw samples the app saves after every sweep
// (~/Library/Logs/Sightline/lid-sweep-<yyyyMMdd-HHmmss>.csv) and prints the solution or why it was refused.

import Foundation
import SightlineCore

func runSweepReplay(path: String) {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        print("cannot read \(path)")
        return
    }
    guard let (solver, width, height) = LidFOVSolver.load(csv: text) else {
        print("no lid-sweep samples in \(path)")
        return
    }
    let analysis = solver.analyse(imageHeight: height, cy: height / 2, imageWidth: width)
    func fmt(_ x: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", x) }
    print("\(path): \(Int(width))x\(Int(height)), \(solver.samples.count) frames, \(analysis.usableSampleCount) usable, span \(fmt(analysis.angleSpanDegrees, 1))°, passes \(analysis.passCount), hinge→camera \(fmt(solver.hingeToCameraMM, 1)) mm")
    if let e = analysis.estimate {
        print("  f \(fmt(e.focalLengthPx, 1)) px, horizontal FOV \(fmt(e.horizontalFOVDegrees))° ± \(fmt(e.horizontalFOVUncertaintyDegrees))°")
        print("  σf \(fmt(100 * e.relativeUncertainty))% (formal \(fmt(100 * e.formalUncertainty))%, jackknife \(e.jackknifeUncertainty.map { fmt(100 * $0) + "%" } ?? "-")), lag \(fmt(e.lagSeconds, 3)) s")
        print("  residual \(fmt(e.residualPx)) px (\(fmt(e.residualMM)) mm), iris \(fmt(100 * e.irisResidual, 1))%, outliers \(fmt(100 * e.outlierFraction, 1))%, eye distance \(fmt(e.eyeDistanceMM, 0)) mm, drift \(fmt(e.headDriftMMPerSecond)) mm/s")
    }
    if let failure = analysis.failure {
        print("  refused: \(failure.rawValue)")
    } else {
        print("  accepted")
    }
}
