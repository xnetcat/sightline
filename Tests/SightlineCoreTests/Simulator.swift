import Foundation
import simd
@testable import SightlineCore

/// Deterministic SplitMix64.
struct SimRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform(_ a: Double, _ b: Double) -> Double { Double.random(in: a...b, using: &self) }
    mutating func gauss(_ sigma: Double = 1) -> Double {
        let u1 = max(1e-12, Double.random(in: 0..<1, using: &self)), u2 = Double.random(in: 0..<1, using: &self)
        return sigma * (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
    mutating func gauss3(_ sigma: Double) -> Vec3 { Vec3(gauss(sigma), gauss(sigma), gauss(sigma)) }
}

/// Head rotation (head → camera) from yaw/pitch/roll in the FaceObservation convention.
func headQuat(yaw: Double, pitch: Double, roll: Double = 0) -> simd_quatd {
    simd_quatd(angle: yaw, axis: Vec3(0, 1, 0)) * simd_quatd(angle: -pitch, axis: Vec3(1, 0, 0)) * simd_quatd(angle: roll, axis: Vec3(0, 0, 1))
}

/// Per-person imperfections of the vision pipeline.
struct SimPerson {
    var biasPitch = radians(2.5)
    var biasYaw = radians(-2.0)
    var gainPitch = 0.87
    var gainYaw = 1.12
    var crossTalk = 0.06          // yaw leaking into network pitch
    var headLeakYaw = 0.12        // network yaw error per radian of head yaw
    var headLeakPitch = -0.10
    var netNoise = radians(1.0)   // per axis
    var irisGain = Vec2(0.36, 0.42) // (vertical, horizontal) iris offset per sin(eye angle)
    var irisOffset = Vec2(0.01, 0.03)
    var irisNoise = 0.008
    var headPoseNoise = radians(0.8)
    var headPosNoise = Vec3(1.5, 1.5, 5)
    /// Amplitude (radians) of a smooth nonlinear network error that no candidate feature set represents exactly.
    var distortion = 0.0
    /// Fraction of the gaze change caused by the eye moving relative to the camera that the network fails to report
    /// (pitch): network pitch −= this × pitch of the eye-to-camera direction.
    var cameraRayLeakPitch = 0.0

    static func random(_ rng: inout SimRNG) -> SimPerson {
        var p = SimPerson()
        p.biasPitch = radians(rng.uniform(-3, 3)); p.biasYaw = radians(rng.uniform(-3, 3))
        p.gainPitch = 1 + rng.uniform(-0.15, 0.15); p.gainYaw = 1 + rng.uniform(-0.15, 0.15)
        p.crossTalk = rng.uniform(-0.08, 0.08)
        p.headLeakYaw = rng.uniform(-0.15, 0.15); p.headLeakPitch = rng.uniform(-0.15, 0.15)
        p.irisOffset = Vec2(rng.uniform(-0.03, 0.03), rng.uniform(-0.03, 0.03))
        return p
    }
}

struct SimScene {
    var screen = ScreenGeometry.macBookPro14
    var person: SimPerson
    var rng: SimRNG
    var focalPx = 1000.0

    init(person: SimPerson, seed: UInt64) { self.person = person; rng = SimRNG(seed: seed) }

    /// True gaze angles from eye position E to a screen point.
    func trueAngles(eye: Vec3, target: Vec2) -> GazeAngles { screen.angles(from: eye, toScreenMM: target) }

    mutating func observe(t: Double, eye e: Vec3, head q: simd_quatd, lookAt target: Vec2, blink: Bool = false) -> FaceObservation {
        let g = trueAngles(eye: e, target: target)
        let inHead = GazeAngles(vector: q.inverse.act(g.vector))
        let p = person
        let zAxis = q.act(Vec3(0, 0, 1)), xAxis = q.act(Vec3(1, 0, 0))
        let hYaw = atan2(zAxis.x, zAxis.z), hPitch = asin(zAxis.y)
        _ = xAxis
        var iris = Vec2(-p.irisGain.y * sin(inHead.yaw), -p.irisGain.x * sin(inHead.pitch)) + p.irisOffset
        let irisL = iris + Vec2(rng.gauss(p.irisNoise), rng.gauss(p.irisNoise)) + Vec2(0.01, 0)
        let irisR = iris + Vec2(rng.gauss(p.irisNoise), rng.gauss(p.irisNoise)) - Vec2(0.01, 0)
        iris = (irisL + irisR) / 2
        var net = GazeAngles(pitch: p.gainPitch * g.pitch + p.biasPitch + p.crossTalk * g.yaw + p.headLeakPitch * hPitch + rng.gauss(p.netNoise),
                             yaw: p.gainYaw * g.yaw + p.biasYaw + p.headLeakYaw * hYaw + rng.gauss(p.netNoise))
        net.yaw += p.distortion * sin(4 * g.yaw + 0.5 * g.pitch)
        net.pitch -= p.cameraRayLeakPitch * GazeAngles(vector: -e).pitch
        net.pitch += p.distortion * sin(4 * g.pitch + 1 + 2 * g.yaw)
        if blink { net = GazeAngles(pitch: net.pitch - radians(rng.uniform(5, 15)), yaw: net.yaw + radians(rng.gauss(5))) }
        let qObs = simd_normalize(q * simd_quatd(rotationVector: rng.gauss3(p.headPoseNoise)))
        let posObs = e + Vec3(rng.gauss(p.headPosNoise.x), rng.gauss(p.headPosNoise.y), rng.gauss(p.headPosNoise.z))
        let half = q.act(Vec3(32, 0, 0))
        let open = blink ? 0.05 : 0.3
        return FaceObservation(timestamp: t, imageSize: Vec2(1920, 1080), faceBox: SIMD4(0.4, 0.3, 0.2, 0.3), landmarks: [],
                               headRotation: qObs, headPosition: posObs, eyeLeft: e + half, eyeRight: e - half,
                               irisLeft: blink ? irisL + Vec2(0, 0.2) : irisL, irisRight: blink ? irisR + Vec2(0, 0.2) : irisR,
                               opennessLeft: open, opennessRight: open, networkGaze: net,
                               irisDiameterPx: focalPx * 11.7 / e.z, confidence: 0.95, meanLuma: 0.5)
    }
}

/// Where and how the user sits during a recording.
struct Posture {
    var eye = Vec3(0, 30, 580)
    var headYaw = 0.0
    var headPitch = radians(-6)
    /// Fraction of the gaze direction (relative to straight at the camera) that the head follows.
    var follow = 0.25
}

extension SimScene {
    func pt(_ fx: Double, _ fy: Double) -> Vec2 { Vec2(fx * screen.sizeMM.x, fy * screen.sizeMM.y) }

    var calibrationTargets: [Vec2] {
        [pt(0.1, 0.1), pt(0.5, 0.1), pt(0.9, 0.1), pt(0.1, 0.5), pt(0.5, 0.5), pt(0.9, 0.5), pt(0.1, 0.9), pt(0.5, 0.9), pt(0.9, 0.9),
         pt(0.3, 0.3), pt(0.7, 0.3), pt(0.3, 0.7), pt(0.7, 0.7)]
    }

    var validationTargets: [Vec2] {
        [pt(0.2, 0.2), pt(0.5, 0.25), pt(0.8, 0.2), pt(0.25, 0.5), pt(0.75, 0.5), pt(0.2, 0.8), pt(0.5, 0.75), pt(0.8, 0.8), pt(0.4, 0.6)]
    }

    /// Fixations: each target `frames` frames at 30 Hz; the first `transit` frames the eye is still on its way,
    /// and an optional blink in the middle.
    mutating func fixations(_ targets: [Vec2], firstID: Int = 0, posture: Posture, frames: Int = 30, transit: Int = 3,
                            blinkEvery: Int = 4, t0: Double = 0) -> [CalibrationSample] {
        var out: [CalibrationSample] = []
        var t = t0
        var previous = targets.first!
        for (k, target) in targets.enumerated() {
            let wobble = Vec2(rng.gauss(radians(0.7)), rng.gauss(radians(0.7)))
            for f in 0..<frames {
                let look = f < transit ? previous + (target - previous) * Double(f + 1) / Double(transit + 1) : target
                let g = trueAngles(eye: posture.eye, target: look)
                let q = headQuat(yaw: posture.headYaw + posture.follow * g.yaw + wobble.y,
                                 pitch: posture.headPitch + posture.follow * (g.pitch + radians(15)) + wobble.x)
                let blink = blinkEvery > 0 && k % blinkEvery == 1 && (f == 14 || f == 15)
                let obs = observe(t: t, eye: posture.eye + Vec3(rng.gauss(1), rng.gauss(1), rng.gauss(1)), head: q, lookAt: look, blink: blink)
                out.append(CalibrationSample(observation: obs, targetMM: target, targetID: firstID + k))
                t += 1.0 / 30
            }
            previous = target
        }
        return out
    }

    /// The user keeps looking at `target` while turning and nodding the head.
    mutating func headSweep(_ target: Vec2, id: Int, posture: Posture, frames: Int = 180, yawAmp: Double = radians(18),
                            pitchAmp: Double = radians(10), t0: Double = 100) -> [CalibrationSample] {
        (0..<frames).map { f in
            let t = Double(f) / 30
            let q = headQuat(yaw: posture.headYaw + yawAmp * sin(2 * .pi * 0.35 * t),
                             pitch: posture.headPitch + pitchAmp * sin(2 * .pi * 0.23 * t + 0.7),
                             roll: radians(3) * sin(2 * .pi * 0.3 * t))
            // The head (eye) translates a little as it rotates.
            let e = posture.eye + Vec3(30 * sin(2 * .pi * 0.35 * t), 15 * sin(2 * .pi * 0.23 * t + 0.7), 0)
            return CalibrationSample(observation: observe(t: t0 + t, eye: e, head: q, lookAt: target), targetMM: target, targetID: id)
        }
    }
}
