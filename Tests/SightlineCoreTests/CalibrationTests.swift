import Foundation
import Testing
import simd
@testable import SightlineCore

private func fmt(_ x: Double?) -> String { x.map { String(format: "%.2f", $0) } ?? "–" }

private struct Scenario {
    var name: String
    var posture: Posture
}

private let base = Posture()
private let scenarios: [Scenario] = [
    Scenario(name: "same posture", posture: base),
    Scenario(name: "head turned 12° right, 6° up", posture: Posture(eye: base.eye, headYaw: radians(12), headPitch: base.headPitch + radians(6))),
    Scenario(name: "head turned 10° left, 5° down", posture: Posture(eye: base.eye, headYaw: radians(-10), headPitch: base.headPitch - radians(5))),
    Scenario(name: "80 mm closer", posture: Posture(eye: base.eye - Vec3(0, 0, 80))),
    Scenario(name: "80 mm sideways", posture: Posture(eye: base.eye + Vec3(80, 0, 0), headYaw: radians(-6))),
]

@Test func calibrationReachesNoiseFloorAndGeneralises() {
    var calibratedAll: [Double] = []
    for seed in UInt64(1)...5 {
        var prng = SimRNG(seed: seed * 977)
        let person = seed == 1 ? SimPerson() : SimPerson.random(&prng)
        var scene = SimScene(person: person, seed: seed)
        var samples = scene.fixations(scene.calibrationTargets, posture: base)
        samples += scene.headSweep(scene.pt(0.5, 0.5), id: 100, posture: base)
        let fit = GazeCalibrator.fit(samples: samples, screen: scene.screen)
        print("seed \(seed): chose \(fit.candidate) (fallback \(fit.fallbackCandidate)), CV accuracy \(fmt(fit.cvErrorDegrees))°, CV RMS \(fmt(fit.cvRMSDegrees))°, uncalibrated \(fmt(fit.uncalibratedErrorDegrees))°, kept \(fit.samplesUsed), dropped \(fit.samplesDropped)")
        print("  candidates: " + fit.candidates.map { "\($0.featureSet.rawValue)=\($0.eligible ? fmt($0.cvRMSDegrees) : "n/a")" }.joined(separator: " "))
        #expect(fit.residuals.first { $0.targetID == 100 }?.isHeadSweep == true)
        #expect(fit.samplesDropped >= 30) // 36 transit frames + 6 blink frames are corrupted; the last transit frame may be within tolerance

        for sc in scenarios {
            var vscene = SimScene(person: person, seed: seed + 1000)
            let val = vscene.fixations(vscene.validationTargets, firstID: 200, posture: sc.posture, transit: 0, blinkEvery: 0)
            let cal = GazeCalibrator.evaluate(model: fit.model, samples: val, screen: scene.screen)
            let unc = GazeCalibrator.evaluate(model: .uncalibrated, samples: val, screen: scene.screen)
            print(String(format: "  %-30@ calibrated %.2f° (%.1f mm, max %.2f°, precision %.2f°)  uncalibrated %.2f° (%.1f mm)",
                         sc.name as NSString, cal.meanErrorDegrees, cal.meanErrorMM, cal.maxErrorDegrees, cal.precisionDegrees,
                         unc.meanErrorDegrees, unc.meanErrorMM))
            #expect(cal.meanErrorDegrees < 1.3, "\(sc.name)")
            #expect(cal.meanErrorDegrees < 0.45 * unc.meanErrorDegrees, "\(sc.name)")
            calibratedAll.append(cal.meanErrorDegrees)
        }
    }
    print(String(format: "mean calibrated validation error over 5 people × %d scenarios: %.2f°", scenarios.count, RobustStats.mean(calibratedAll)))
}

@Test func noiseFloorReference() {
    // An oracle that knows the person's exact network error model: what is left is pure measurement noise.
    let person = SimPerson()
    var scene = SimScene(person: person, seed: 7)
    let val = scene.fixations(scene.validationTargets, firstID: 200, posture: base, transit: 0, blinkEvery: 0)
    var errs: [Double] = []
    for id in Set(val.map(\.targetID)) {
        let group = val.filter { $0.targetID == id }
        var d = Vec2.zero
        for s in group {
            let o = s.observation, n = o.networkGaze!
            let h = o.headYawPitchRoll
            let yawTrue = (n.yaw - person.biasYaw - person.headLeakYaw * h.x) / person.gainYaw
            let pitchTrue = (n.pitch - person.biasPitch - person.crossTalk * yawTrue - person.headLeakPitch * h.y) / person.gainPitch
            let l = scene.screen.angles(from: o.headPosition, toScreenMM: s.targetMM)
            d += Vec2(pitchTrue - l.pitch, (yawTrue - l.yaw) * cos(l.pitch))
        }
        errs.append(degrees(simd_length(d / Double(group.count))))
    }
    print(String(format: "noise floor (oracle model, 30 frames per target): %.2f°", RobustStats.mean(errs)))
    #expect(RobustStats.mean(errs) < 0.6)
}

@Test func fewTargetsAndGarbageDegradeGracefully() {
    let person = SimPerson()
    var scene = SimScene(person: person, seed: 11)
    var vscene = SimScene(person: person, seed: 12)
    let val = vscene.fixations(vscene.validationTargets, firstID: 200, posture: base, transit: 0, blinkEvery: 0)
    let unc = GazeCalibrator.evaluate(model: .uncalibrated, samples: val, screen: scene.screen).meanErrorDegrees
    print(String(format: "uncalibrated validation error %.2f°", unc))

    let all = scene.calibrationTargets
    for subset in [[4], [0, 8], [0, 4, 8]] {
        let s = scene.fixations(subset.map { all[$0] }, posture: base)
        let fit = GazeCalibrator.fit(samples: s, screen: scene.screen)
        let e = GazeCalibrator.evaluate(model: fit.model, samples: val, screen: scene.screen).meanErrorDegrees
        print(String(format: "%d target(s): chose %@, validation %.2f°", subset.count, fit.candidate, e))
        #expect(e < unc * 1.1 + 0.2)
    }

    // Garbage: the user was not looking at the dots (random gaze), plus wild network outputs.
    var garbage = scene.fixations(all.map { _ in scene.pt(scene.rng.uniform(0, 1), scene.rng.uniform(0, 1)) }, posture: base)
    for i in garbage.indices { garbage[i].targetMM = all[garbage[i].targetID] }
    let gfit = GazeCalibrator.fit(samples: garbage, screen: scene.screen)
    let ge = GazeCalibrator.evaluate(model: gfit.model, samples: val, screen: scene.screen).meanErrorDegrees
    print(String(format: "garbage labels: chose %@ (rejected: %@), CV RMS %@°, validation %.2f°", gfit.candidate, "\(gfit.isRejected)", fmt(gfit.cvRMSDegrees), ge))
    #expect(ge < unc * 1.3 + 0.3)

    // Half of the targets good, half garbage noise on top of the network: still no worse than uncalibrated.
    var noisy = scene.fixations(all, posture: base)
    for i in noisy.indices where noisy[i].targetID % 2 == 0 {
        let n = noisy[i].observation.networkGaze!
        noisy[i].observation.networkGaze = GazeAngles(pitch: n.pitch + radians(scene.rng.gauss(4)), yaw: n.yaw + radians(scene.rng.gauss(4)))
    }
    let nfit = GazeCalibrator.fit(samples: noisy, screen: scene.screen)
    let ne = GazeCalibrator.evaluate(model: nfit.model, samples: val, screen: scene.screen).meanErrorDegrees
    print(String(format: "very noisy samples (4° extra on half the targets): chose %@, validation %.2f°", nfit.candidate, ne))
    #expect(ne < unc)
}

@Test func shrinkageScalesCapacityWithTargets() {
    // One prior-regularised map replaced the old ladder of candidate feature sets (on real data the CV choice between
    // them was noise). What the ladder protected must still hold: few targets must not produce a wild many-parameter
    // fit, and accuracy must improve as targets (and a head sweep) are added.
    let person = SimPerson()
    var scene = SimScene(person: person, seed: 21)
    var vscene = SimScene(person: person, seed: 22)
    let val = vscene.fixations(vscene.validationTargets, firstID: 200, posture: base, transit: 0, blinkEvery: 0)
    let unc = GazeCalibrator.evaluate(model: .uncalibrated, samples: val, screen: scene.screen).meanErrorDegrees
    let all = scene.calibrationTargets
    var errors: [Double] = []
    for subset in [[0, 8], [0, 4, 8], [0, 2, 6, 8, 4]] {
        let fit = GazeCalibrator.fit(samples: scene.fixations(subset.map { all[$0] }, posture: base), screen: scene.screen)
        let e = GazeCalibrator.evaluate(model: fit.model, samples: val, screen: scene.screen)
        print(String(format: "%d targets -> %@, validation %.2f° (max %.2f°), uncalibrated %.2f°", subset.count, fit.candidate, e.meanErrorDegrees, e.maxErrorDegrees, unc))
        #expect(e.meanErrorDegrees < 0.6 * unc && e.maxErrorDegrees < unc + 1)
        errors.append(e.meanErrorDegrees)
    }
    var samples = scene.fixations(all, posture: base)
    samples += scene.headSweep(scene.pt(0.5, 0.5), id: 100, posture: base)
    let fit = GazeCalibrator.fit(samples: samples, screen: scene.screen)
    let full = GazeCalibrator.evaluate(model: fit.model, samples: val, screen: scene.screen).meanErrorDegrees
    print(String(format: "13 targets + sweep -> %@, validation %.2f°", fit.candidate, full))
    #expect(full < 0.5 && full <= errors.min()!)
}

@Test func modelIsCodableAndFallsBackWithoutNetwork() throws {
    var scene = SimScene(person: SimPerson(), seed: 31)
    var samples = scene.fixations(scene.calibrationTargets, posture: base)
    samples += scene.headSweep(scene.pt(0.5, 0.5), id: 100, posture: base)
    let fit = GazeCalibrator.fit(samples: samples, screen: scene.screen)
    let data = try JSONEncoder().encode(fit.model)
    let back = try JSONDecoder().decode(GazeModel.self, from: data)
    #expect(back == fit.model)

    var vscene = SimScene(person: SimPerson(), seed: 32)
    var val = vscene.fixations(vscene.validationTargets, firstID: 200, posture: base, transit: 0, blinkEvery: 0)
    for i in val.indices { val[i].observation.networkGaze = nil }
    let cal = GazeCalibrator.evaluate(model: fit.model, samples: val, screen: scene.screen)
    let unc = GazeCalibrator.evaluate(model: .uncalibrated, samples: val, screen: scene.screen)
    print(String(format: "no network output: calibrated fallback (%@) %.2f°, uncalibrated geometric %.2f°", fit.fallbackCandidate, cal.meanErrorDegrees, unc.meanErrorDegrees))
    #expect(cal.meanErrorDegrees < unc.meanErrorDegrees)
}

@Test func calibrationWithUnmodelledDistortionAndSweepAblation() {
    var person = SimPerson()
    person.distortion = radians(1.0)
    var scene = SimScene(person: person, seed: 41)
    let fixations = scene.fixations(scene.calibrationTargets, posture: base)
    let sweep = scene.headSweep(scene.pt(0.5, 0.5), id: 100, posture: base)
    let withSweep = GazeCalibrator.fit(samples: fixations + sweep, screen: scene.screen)
    let noSweep = GazeCalibrator.fit(samples: fixations, screen: scene.screen)
    print("1° nonlinear distortion: with sweep chose \(withSweep.candidate), without sweep chose \(noSweep.candidate)")
    for sc in scenarios {
        var vscene = SimScene(person: person, seed: 42)
        let val = vscene.fixations(vscene.validationTargets, firstID: 200, posture: sc.posture, transit: 0, blinkEvery: 0)
        let a = GazeCalibrator.evaluate(model: withSweep.model, samples: val, screen: scene.screen).meanErrorDegrees
        let b = GazeCalibrator.evaluate(model: noSweep.model, samples: val, screen: scene.screen).meanErrorDegrees
        let u = GazeCalibrator.evaluate(model: .uncalibrated, samples: val, screen: scene.screen).meanErrorDegrees
        print(String(format: "  %-30@ with sweep %.2f°, fixations only %.2f°, uncalibrated %.2f°", sc.name as NSString, a, b, u))
        #expect(a < 1.0 && a < 0.4 * u, "\(sc.name)")
        if sc.name.hasPrefix("head turned") { #expect(a < 0.5 * b, "the sweep should teach head-pose invariance") }
    }
}

/// A network that under-reports the gaze change caused by the eye moving relative to the camera (as real data shows,
/// ~23 % in pitch) drifts when the user sits lower and further back than at calibration. The eye-to-camera term with
/// its population prior mean carries the calibration over; at the calibration posture nothing changes.
@Test func calibrationHoldsAtANewPosture() {
    var person = SimPerson()
    person.cameraRayLeakPitch = 0.25
    var scene = SimScene(person: person, seed: 11)
    let calibration = Posture(eye: Vec3(0, 10, 570))
    let later = Posture(eye: Vec3(0, 75, 700))
    let fit = scene.fixations(scene.calibrationTargets, posture: calibration)
    let atLater = scene.fixations(scene.validationTargets, firstID: 100, posture: later)
    let atCalibration = scene.fixations(scene.validationTargets, firstID: 200, posture: calibration)
    var old = CalibrationOptions()
    old.personalFeatureSet = .personal
    let newModel = GazeCalibrator.fit(samples: fit, screen: scene.screen).model
    let oldModel = GazeCalibrator.fit(samples: fit, screen: scene.screen, options: old).model
    #expect(newModel.featureSet == .personalCameraRay)
    #expect(oldModel.featureSet == .personal)
    func error(_ m: GazeModel, _ s: [CalibrationSample]) -> Double {
        GazeCalibrator.evaluate(model: m, samples: s, screen: scene.screen).meanErrorDegrees
    }
    let (newLater, oldLater) = (error(newModel, atLater), error(oldModel, atLater))
    let (newSame, oldSame) = (error(newModel, atCalibration), error(oldModel, atCalibration))
    print(String(format: "new posture: %.2f° (was %.2f°); calibration posture: %.2f° (was %.2f°)", newLater, oldLater, newSame, oldSame))
    #expect(newLater < 0.75 * oldLater)
    #expect(newSame < oldSame + 0.1)
}
