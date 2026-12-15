import Foundation
import Testing
import simd
@testable import SightlineCore

private func simulatedSession() -> CalibrationSession {
    var scene = SimScene(person: SimPerson(), seed: 7)
    let posture = Posture()
    let fit = scene.fixations(scene.calibrationTargets, posture: posture)
    let validation = scene.fixations(scene.validationTargets, firstID: 100, posture: posture, t0: 50)
    let screen = scene.screen
    var targets: [CalibrationSession.Target] = []
    var frames: [CalibrationSession.Frame] = []
    for (samples, kind) in [(fit, CalibrationDotKind.fit), (validation, .validation)] {
        for (i, s) in samples.enumerated() {
            let point = screen.points(fromMM: s.targetMM)
            if !targets.contains(where: { $0.id == s.targetID }) {
                targets.append(.init(id: s.targetID, point: point, kind: kind, order: targets.count))
            }
            var obs = s.observation
            obs.landmarks = [SIMD2<Float>(1, 2)]
            // Pretend fusion turned the head 2° further right than the camera saw.
            let vision = obs.headRotation
            obs.headRotation = simd_quatd(angle: 2 * .pi / 180, axis: Vec3(0, 1, 0)) * vision
            let dropped = i % 7 == 3
            frames.append(.init(targetID: s.targetID, targetPoint: point, observation: obs, visionHeadRotation: vision,
                                rawAngles: GazeAngles(pitch: 0.1, yaw: -0.2), headSpeed: Double(i % 30), headStill: i % 5 != 0,
                                kept: !dropped, dropReason: dropped ? "gazeUnsteady" : nil))
        }
    }
    return CalibrationSession(date: Date(timeIntervalSince1970: 1_800_000_000), screen: screen, cameraFOVDegrees: 68,
                              cameraFOVSource: "assumed", lidAngle: 112.5,
                              headphoneFusion: .init(enabled: true, active: true, aligned: true), previousModel: .uncalibrated,
                              targets: targets, frames: frames, outcome: .init(accuracyDegrees: 1.5, detail: "x"))
}

@Test func calibrationSessionRoundTrips() throws {
    let session = simulatedSession()
    #expect(session.frames.allSatisfy { $0.observation.landmarks.isEmpty })
    let decoded = try CalibrationSession.decode(session.encoded())
    #expect(decoded.version == CalibrationSession.currentVersion)
    #expect(decoded.date == session.date)
    #expect(decoded.screen == session.screen)
    #expect(decoded.lidAngle == 112.5 && decoded.cameraFOVSource == "assumed")
    #expect(decoded.headphoneFusion == session.headphoneFusion)
    #expect(decoded.targets == session.targets)
    #expect(decoded.outcome == session.outcome)
    #expect(decoded.frames.count == session.frames.count)
    for (a, b) in zip(decoded.frames, session.frames) {
        #expect(a.targetID == b.targetID && a.targetPoint == b.targetPoint && a.kept == b.kept && a.dropReason == b.dropReason)
        #expect(a.visionHeadRotation == b.visionHeadRotation && a.headSpeed == b.headSpeed && a.headStill == b.headStill)
        #expect(a.observation.headRotation.vector == b.observation.headRotation.vector)
        #expect(a.observation.networkGaze == b.observation.networkGaze && a.observation.irisLeft == b.observation.irisLeft)
    }

    // The offline fit gives the same numbers on the decoded file, and the vision-only variant uses other rotations.
    let original = try session.replay(), replayed = try decoded.replay()
    #expect(original.accuracyDegrees == replayed.accuracyDegrees)
    #expect(original.validation == replayed.validation)
    #expect(original.fitTargetCount == 13 && original.validation.count == 9)
    #expect(decoded.samples().count == session.frames.filter(\.kept).count)
    #expect(decoded.samples(visionOnly: true).first?.observation.headRotation.vector == decoded.frames.first { $0.kept }?.visionHeadRotation)
}

@Test func calibrationSessionFilesArePruned() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-sessions-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    var session = simulatedSession()
    session.frames = Array(session.frames.prefix(3))
    var last: URL?
    for i in 0..<23 {
        session.date = Date(timeIntervalSince1970: 1_800_000_000 + Double(i))
        last = try session.write(to: directory, keep: 20)
    }
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    #expect(names.count == 20)
    #expect(names.last == last?.lastPathComponent)
    #expect(names.allSatisfy { $0.hasPrefix("calibration-") && $0.hasSuffix(".json") })
    #expect(try CalibrationSession.load(last!).frames.count == 3)
}

@Test func sessionPruningKeepsTheLiveModelsSession() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-prune-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let live = GazeModel(primary: .passthrough(.geometric), fallback: .passthrough(.network))
    var base = simulatedSession()
    base.date = Date(timeIntervalSince1970: 1_800_000_000)
    base.resultModel = live
    let baseURL = try base.write(to: dir, keep: 3, protectingModel: live)
    var named: URL?
    for i in 1...5 {
        var s = simulatedSession()
        s.date = Date(timeIntervalSince1970: 1_800_000_000 + Double(i) * 60)
        if i == 1 { named = try s.write(to: dir, keep: 3, protectingModel: live) } else {
            try s.write(to: dir, keep: 3, protecting: [named!.lastPathComponent], protectingModel: live)
        }
    }
    let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    // The live model's session and the named one survive however old; the newest 3 others are kept.
    #expect(left.contains(baseURL.lastPathComponent))
    #expect(left.contains(named!.lastPathComponent))
    #expect(left.count == 5)
    // Without protection the usual keep-newest rule applies.
    var newest = simulatedSession()
    newest.date = Date(timeIntervalSince1970: 1_800_000_000 + 600)
    try newest.write(to: dir, keep: 3)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 3)
}

/// A session that supersedes another: the old file goes only after the new one is written, and does not count against
/// the limit; a write that fails keeps it.
@Test func supersedingSessionReplacesItsFileSafely() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-replace-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    var session = simulatedSession()
    session.frames = Array(session.frames.prefix(2))
    func at(_ i: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + i * 60) }
    for i in 0..<3 { session.date = at(Double(i)); try session.write(to: dir, keep: 3) }
    session.date = at(10)
    let first = try session.write(to: dir, keep: 3)  // the folder is full: the oldest goes
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 3)
    // Replacing: the superseded file is not counted, so nothing else goes.
    session.date = at(11)
    let second = try session.write(to: dir, keep: 3, replacing: first.lastPathComponent)
    var left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    #expect(left.count == 3 && !left.contains(first.lastPathComponent) && left.contains(second.lastPathComponent))
    // Same second as the superseded file: the new file is the one on disk, not deleted with the old name.
    let same = try session.write(to: dir, keep: 3, replacing: second.lastPathComponent)
    #expect(same == second && FileManager.default.fileExists(atPath: same.path))
    // A failed write (the name is taken by a folder) keeps the file it was meant to replace.
    session.date = at(12)
    let blocker = dir.appendingPathComponent(CalibrationSession.fileName(for: at(12)))
    try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: blocker.appendingPathComponent("x"))
    #expect(throws: (any Error).self) { try session.write(to: dir, keep: 3, replacing: second.lastPathComponent) }
    left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    #expect(left.contains(second.lastPathComponent))
}

@Test func sessionDescribedOnAnotherDisplayModeKeepsMillimetres() {
    let session = simulatedSession()
    var other = session.screen
    other.sizePoints = other.sizePoints * 1.25
    let moved = session.described(on: other)
    #expect(moved.screen == other)
    for (a, b) in zip(session.targets, moved.targets) {
        #expect(simd_distance(session.screen.mm(fromPoints: a.point), other.mm(fromPoints: b.point)) < 1e-9)
    }
    for (a, b) in zip(session.frames, moved.frames) {
        #expect(simd_distance(session.screen.mm(fromPoints: a.targetPoint), other.mm(fromPoints: b.targetPoint)) < 1e-9)
    }
    #expect(session.described(on: session.screen).targets == session.targets)
}
