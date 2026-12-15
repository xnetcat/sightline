import Foundation
import Testing
import simd
@testable import SightlineCore

private let screen = ScreenGeometry.macBookPro14
private let eye = Vec3(0, -150, 600)

private func deg(_ a: GazeAngles) -> Vec2 { Vec2(a.pitch, a.yaw) * 180 / .pi }
private func angles(_ pitchDeg: Double, _ yawDeg: Double) -> GazeAngles { GazeAngles(pitch: radians(pitchDeg), yaw: radians(yawDeg)) }

/// A frame looking at `pointMM` whose network gaze misses it by `bias` (degrees, pitch/yaw).
private func frame(at pointMM: Vec2, bias: Vec2, id: Int, taught: Bool = true) -> CalibrationRunSample {
    let truth = screen.angles(from: eye, toScreenMM: pointMM)
    let obs = FaceObservation(timestamp: 0, imageSize: Vec2(1280, 720), faceBox: SIMD4(0.4, 0.4, 0.2, 0.2), landmarks: [],
                              headRotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), headPosition: eye,
                              eyeLeft: eye + Vec3(30, 0, 0), eyeRight: eye - Vec3(30, 0, 0), irisLeft: .zero, irisRight: .zero,
                              opennessLeft: 0.3, opennessRight: 0.3,
                              networkGaze: GazeAngles(pitch: truth.pitch + radians(bias.x), yaw: truth.yaw + radians(bias.y)),
                              irisDiameterPx: 20, confidence: 1, meanLuma: 0.5)
    return CalibrationRunSample(observation: obs, targetPoint: screen.points(fromMM: pointMM), targetID: id, kind: .fit, taught: taught)
}

private func error(_ model: GazeModel, _ s: CalibrationRunSample) -> Double {
    degrees(model.predictAngles(s.observation).angle(to: screen.angles(from: eye, toScreenMM: screen.mm(fromPoints: s.targetPoint))))
}

@Test func localCorrectionLandsOnTaughtSpotAndFades() {
    let spot = screen.sizeMM / 2
    let taught = (0..<20).map { _ in frame(at: spot, bias: Vec2(1.5, -2.5), id: 7) }
    let model = CalibrationRun.withLocalCorrection(.uncalibrated, samples: taught, screen: screen, options: .init())
    #expect(model.local?.anchors.count == 1)
    #expect(error(.uncalibrated, taught[0]) > 2.5)
    #expect(error(model, taught[0]) < 0.3)

    // Unbiased frames away from the spot: what moves them is the correction, which fades with distance from the
    // anchor and is gone well outside it.
    let mmPerDeg = 600 * tan(radians(1))
    var last = Double.infinity
    for offset in [0.5, 1.0, 1.5, 2.5] {
        let s = frame(at: spot + Vec2(offset * mmPerDeg, 0), bias: .zero, id: 8, taught: false)
        let e = error(model, s)
        #expect(e < last)
        last = e
    }
    let far = frame(at: spot + Vec2(6 * mmPerDeg, 0), bias: .zero, id: 9, taught: false)
    #expect(error(model, far) < 0.01)

    // No taught frames: no correction, and the global maps are untouched.
    let plain = CalibrationRun.withLocalCorrection(model, samples: taught.map { var s = $0; s.taught = false; return s }, screen: screen, options: .init())
    #expect(plain.local == nil && plain.primary == model.primary)
}

@Test func localCorrectionConflictingAnchorsBlend() {
    let width = radians(2)
    let r = radians(1.0)
    // Same spot, opposite residuals: the noise-weighted mean (zero), nowhere larger than either residual.
    let same = LocalCorrection(anchors: [GazeAnchor(predicted: angles(0, 0), residual: GazeAngles(pitch: r, yaw: 0), noise: 0.04),
                                         GazeAnchor(predicted: angles(0, 0), residual: GazeAngles(pitch: -r, yaw: 0), noise: 0.04)],
                               widthRadians: width)
    #expect(abs(deg(same.correction(at: angles(0, 0))).x) < 1e-6)
    // Close together (0.3°) and conflicting: bounded everywhere by the largest residual, each anchor pulled its way.
    let close = LocalCorrection(anchors: [GazeAnchor(predicted: angles(0, 0), residual: GazeAngles(pitch: r, yaw: 0), noise: 0.04),
                                          GazeAnchor(predicted: angles(0.3, 0), residual: GazeAngles(pitch: -r, yaw: 0), noise: 0.04)],
                                widthRadians: width)
    for p in stride(from: -6.0, through: 6.0, by: 0.1) {
        let c = deg(close.correction(at: angles(p, 0)))
        #expect(c.x.isFinite && abs(c.x) <= 1.0 + 1e-9 && abs(c.y) < 1e-9)
    }
    #expect(deg(close.correction(at: angles(0, 0))).x > 0)
    #expect(deg(close.correction(at: angles(0.3, 0))).x < 0)
    // Well apart: each lands on its own residual.
    let apart = LocalCorrection(anchors: [GazeAnchor(predicted: angles(0, 0), residual: GazeAngles(pitch: r, yaw: 0), noise: 0.04),
                                          GazeAnchor(predicted: angles(0, 8), residual: GazeAngles(pitch: -r, yaw: 0), noise: 0.04)],
                                widthRadians: width)
    #expect(abs(deg(apart.correction(at: angles(0, 0))).x - 1) < 0.05)
    #expect(abs(deg(apart.correction(at: angles(0, 8))).x + 1) < 0.05)
}

@Test func gazeModelWithoutLocalCorrectionDecodes() throws {
    let spot = screen.sizeMM / 2
    let model = CalibrationRun.withLocalCorrection(.uncalibrated, samples: [frame(at: spot, bias: Vec2(1, 1), id: 1)], screen: screen, options: .init())
    let data = try JSONEncoder().encode(model)
    #expect(try JSONDecoder().decode(GazeModel.self, from: data) == model)
    // A profile written before the field existed.
    var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["local"] != nil)
    object["local"] = nil
    let old = try JSONDecoder().decode(GazeModel.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old.local == nil && old == GazeModel(primary: model.primary, fallback: model.fallback))
    #expect(!String(decoding: try JSONEncoder().encode(GazeModel.uncalibrated), as: UTF8.self).contains("local"))
}
