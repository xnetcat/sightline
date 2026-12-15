import Testing
import simd
@testable import SightlineCore

@Test func gazeAnglesRoundTrip() {
    let a = GazeAngles(pitch: 0.2, yaw: -0.35)
    let b = GazeAngles(vector: a.vector * 3)
    #expect(abs(a.pitch - b.pitch) < 1e-12 && abs(a.yaw - b.yaw) < 1e-12)
    #expect(GazeAngles(pitch: 0, yaw: 0).vector == Vec3(0, 0, -1))
}

@Test func screenIntersectionMatchesTarget() {
    let g = ScreenGeometry.macBookPro14
    let eye = Vec3(20, 60, 550)
    let target = Vec2(250, 150)
    let hit = g.intersect(origin: eye, direction: g.angles(from: eye, toScreenMM: target).vector)!
    #expect(simd_distance(hit, target) < 1e-9)
    // Screen +x is camera -x: a target right of the camera has negative camera x.
    #expect(g.cameraPoint(fromScreenMM: Vec2(250, 3)).x < 0)
    // Looking at a point to the user's right gives positive yaw; a point below the camera gives negative pitch.
    #expect(g.angles(from: Vec3(0, 0, 500), toScreenMM: Vec2(250, 3)).yaw > 0)
    #expect(g.angles(from: Vec3(0, 0, 500), toScreenMM: Vec2(150.9, 150)).pitch < 0)
}

@Test func generalScreenPoseAgreesWithMacBookLayout() {
    let simple = ScreenGeometry.macBookPro14
    var posed = simple
    // The MacBook layout written as an explicit pose: screen x is camera -x, the normal faces the user.
    posed.pose = ScreenPose(rotation: simd_double3x3(Vec3(-1, 0, 0), Vec3(0, 1, 0), Vec3(0, 0, -1)),
                            translation: Vec3(simple.cameraMM.x, -simple.cameraMM.y, 0))
    let eye = Vec3(-30, 40, 520)
    for target in [Vec2(10, 10), Vec2(290, 180), Vec2(150, 90)] {
        #expect(simd_distance(simple.cameraPoint(fromScreenMM: target), posed.cameraPoint(fromScreenMM: target)) < 1e-9)
        let direction = simple.angles(from: eye, toScreenMM: target).vector
        #expect(simd_distance(simple.intersect(origin: eye, direction: direction)!, posed.intersect(origin: eye, direction: direction)!) < 1e-9)
    }
}
