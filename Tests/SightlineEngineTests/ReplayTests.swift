import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing
import simd
@testable import SightlineEngine
import SightlineCore
import SightlineKit
import SightlineVision

// End-to-end check of the engine without a camera: photos of one benchmark participant are replayed
// as if each were a short burst of camera frames while a calibration dot sat at the photo's true
// gaze target. Exercises vision -> collection -> fit -> validation -> persistence -> live output.

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private struct Sample: Decodable {
    var image: String
    var gazeScreenPx: [Double]
    var fx: Double
}

private struct Calibration: Decodable {
    struct Screen: Decodable { var widthPx: Double, heightPx: Double, widthMM: Double, heightMM: Double }
    struct Pose: Decodable { var tvec: [Double]; var R: [[Double]] }
    var screen: Screen
    var monitorPose: Pose
}

private func loadImage(_ path: String) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

private func benchScreen(_ calibration: Calibration) -> ScreenGeometry {
    let r = calibration.monitorPose.R, t = calibration.monitorPose.tvec
    return ScreenGeometry(
        sizeMM: Vec2(calibration.screen.widthMM, calibration.screen.heightMM),
        sizePoints: Vec2(calibration.screen.widthPx, calibration.screen.heightPx), cameraMM: .zero,
        pose: ScreenPose(rotation: simd_double3x3(rows: [Vec3(r[0][0], r[0][1], r[0][2]), Vec3(r[1][0], r[1][1], r[1][2]), Vec3(r[2][0], r[2][1], r[2][2])]),
                         translation: Vec3(t[0], t[1], t[2])))
}

@Test(.enabled(if: benchPersonPresent, "BenchData/MPIIFaceGaze/p01 not present"))
func engineCalibratesFromReplayedPhotos() throws {
    let person = root.appendingPathComponent("BenchData/MPIIFaceGaze/p01")
    let calibrationData = try Data(contentsOf: person.appendingPathComponent("calibration.json"))
    let text = try String(contentsOf: person.appendingPathComponent("samples.jsonl"), encoding: .utf8)
    let calibration = try JSONDecoder().decode(Calibration.self, from: calibrationData)
    let samples = text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Sample.self, from: Data($0.utf8)) }
    #expect(samples.count >= 100)

    let screen = benchScreen(calibration)

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-replay-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ProfileStore(directory: directory)
    var profile = EngineProfile()
    // The dataset camera's real field of view, as a lid sweep would have measured it.
    profile.cameraFOV = CameraFOV(horizontalDegrees: 2 * atan(640 / samples[0].fx) * 180 / .pi, source: .measured)
    store.save(profile)

    let models = try #require(ModelLocator.defaultDirectory() ?? Optional(root.appendingPathComponent("Models")))
    var core = try EngineCore(screen: screen, modelDirectory: models, store: store, log: DiagnosticsLog(directory: directory))

    var time = 100.0
    func replay(_ sample: Sample, id: Int, kind: CalibrationTarget.Kind?, frames: Int = 30) throws -> EngineSnapshot {
        let image = try #require(loadImage(sample.image))
        let buffer = try #require(makePixelBuffer(from: image))
        if let kind {
            core.setCalibrationTarget(CalibrationTarget(id: id, point: CGPoint(x: sample.gazeScreenPx[0], y: sample.gazeScreenPx[1]), kind: kind), at: time)
        }
        var last = EngineSnapshot()
        for _ in 0..<frames {
            time += 1.0 / 30
            last = core.process(pixelBuffer: buffer, timestamp: time)
        }
        if kind != nil { core.setCalibrationTarget(nil, at: time) }
        return last
    }

    // Before calibration: tracking works and reports a gaze point.
    let first = try replay(samples[0], id: 0, kind: nil)
    #expect(first.status == .tracking)
    #expect(first.gaze != nil)
    #expect(first.calibration == nil)
    #expect((first.distanceMM ?? 0) > 300 && (first.distanceMM ?? 0) < 900)

    // 16 calibration photos and 8 held-out ones, spread over the recording.
    core.beginCalibration()
    let fitSamples = stride(from: 0, to: 160, by: 10).map { samples[$0] }
    let validationSamples = stride(from: 5, to: 85, by: 10).map { samples[$0] }
    for (i, sample) in fitSamples.enumerated() {
        _ = try replay(sample, id: i, kind: .fit)
        #expect(core.calibrationProgress(for: i) == 1)
    }
    for (i, sample) in validationSamples.enumerated() {
        _ = try replay(sample, id: 100 + i, kind: .validation)
    }
    let summary = try core.finishCalibration()
    print("replay calibration: \(summary.accuracyDegrees)° / \(summary.accuracyMM) mm, precision \(summary.precisionDegrees)°")
    #expect(summary.fitTargetCount == fitSamples.count)
    #expect(summary.validation.count == validationSamples.count)
    #expect(summary.accuracyDegrees.isFinite && summary.accuracyDegrees < 8)
    #expect(summary.distanceMM > 300)

    // The raw session was saved and the offline fit reproduces the engine's result from it.
    let sessionFiles = try FileManager.default.contentsOfDirectory(at: core.sessionDirectory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("calibration-") }
    #expect(sessionFiles.count == 1)
    let sessionURL = try #require(sessionFiles.first)
    let session = try CalibrationSession.load(sessionURL)
    #expect(session.targets.count == fitSamples.count + validationSamples.count)
    #expect(session.frames.filter(\.kept).count == summary.sampleCount)
    #expect(session.frames.allSatisfy { $0.observation.landmarks.isEmpty })
    #expect(session.outcome?.accuracyDegrees == summary.accuracyDegrees)
    let offline = try session.replay()
    #expect(offline.accuracyDegrees == summary.accuracyDegrees)
    #expect(offline.accuracyMM == summary.accuracyMM)
    #expect(offline.validation.count == summary.validation.count)
    if let keep = ProcessInfo.processInfo.environment["SIGHTLINE_KEEP_SESSION"] {
        try? FileManager.default.removeItem(atPath: keep)
        try FileManager.default.copyItem(at: sessionURL, to: URL(fileURLWithPath: keep))
    }

    // The profile was persisted and a fresh engine picks it up.
    let reloaded = try #require(store.load().profile)
    #expect(reloaded.summary == summary)
    let after = try replay(samples[3], id: 0, kind: nil)
    #expect(after.calibration == summary)
    #expect(after.gaze != nil)

    // Pruning: fill sessions/ to the limit with (unreadable) files that sort after the calibration's own file, so the
    // next writes would push it out by age. It is the session the live model came from, so it must stay.
    let stem = sessionURL.deletingPathExtension().lastPathComponent
    func fillerNames() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: core.sessionDirectory.path)) ?? []).filter { $0.hasPrefix(stem + "x") })
    }
    for i in 0..<(EngineCore.keptSessions - 1) {
        try Data("{}".utf8).write(to: core.sessionDirectory.appendingPathComponent(String(format: "%@x%02d.json", stem, i)))
    }

    // Verify-only session: validation dots alone re-measure accuracy without refitting.
    core.beginCalibration()
    for (i, sample) in validationSamples.enumerated() { _ = try replay(sample, id: 200 + i, kind: .validation) }
    let check = try core.finishCalibration()
    #expect(check.fitTargetCount == 0)
    #expect(check.validation.count == validationSamples.count)

    // Too little data is an error, not a silent bad model.
    core.beginCalibration()
    _ = try replay(samples[0], id: 0, kind: .fit)
    #expect(throws: CalibrationError.self) { _ = try core.finishCalibration() }
    // The accuracy check and the rejected run went over the limit (one file is kept beyond it: the live model's
    // session, the oldest); a filler went instead of it.
    #expect(FileManager.default.fileExists(atPath: sessionURL.path))
    #expect(fillerNames().count == EngineCore.keptSessions - 2)

    // Interactive refinement on top of the calibration (the verify-only run kept its model): points from photos
    // not used above, added one at a time with ids that collide with the calibration's, refitted after each.
    #expect(core.summary == check)
    #expect(core.canRefineCalibration)
    func newestSession() throws -> CalibrationSession {
        let url = try #require(try FileManager.default.contentsOfDirectory(at: core.sessionDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("calibration-") }.max { $0.lastPathComponent < $1.lastPathComponent })
        return try CalibrationSession.load(url)
    }
    try core.beginRefinement()
    let fillersBeforeRefinement = fillerNames()
    let extra = [samples[2], samples[87], samples[133]]
    var results: [RefinementResult] = []
    for (i, sample) in extra.enumerated() {
        let live = try replay(sample, id: i, kind: .fit)
        #expect(live.gaze != nil)   // live tracking continues while points are collected
        #expect(core.calibrationProgress(for: i) == 1)
        let result = try core.refit()
        // The same fit without the local correction at the taught points: what the anchors cost the held-out dots.
        var untaught = try newestSession()
        untaught.refinedTargetIDs = nil
        let global = try untaught.replay().accuracyDegrees
        print(String(format: "replay refine point %d: error %.2f° -> %.2f°, accuracy %.2f° (without local correction %.2f°)", i + 1,
                     result.lastPointErrorBeforeDegrees ?? -1, result.lastPointErrorAfterDegrees ?? -1, result.summary.accuracyDegrees, global))
        #expect(result.addedPointCount == i + 1)
        #expect(result.lastPointErrorBeforeDegrees != nil && result.lastPointErrorAfterDegrees != nil)
        // The taught point lands on its target; held-out validation moves by no more than noise.
        #expect((result.lastPointErrorAfterDegrees ?? .infinity) < 0.3)
        #expect(result.summary.accuracyDegrees < global + 0.15)
        #expect(result.summary.fitTargetCount == fitSamples.count + i + 1)
        #expect(result.summary.validation.count == validationSamples.count)
        results.append(result)
    }
    let refined = try #require(results.last)
    #expect(core.summary == refined.summary)
    // Each refit replaced the previous one's file (written first, the superseded file not counted), so the three refits together pushed
    // out exactly one older session (for the one new file), not one per refit.
    // (The original calibration may go now: the live model is the refined one, whose file holds all its frames.)
    #expect(fillersBeforeRefinement.subtracting(fillerNames()).count == 1)
    let refinedProfile = try #require(store.load().profile)
    #expect(refinedProfile.summary == refined.summary)

    let refinedSession = try newestSession()
    #expect(refinedSession.targets.count == session.targets.count + extra.count)
    #expect(Set(refinedSession.targets.map(\.id)).count == refinedSession.targets.count)
    #expect(refinedSession.frames.count > session.frames.count)
    #expect(refinedSession.refinedTargetIDs?.count == extra.count)
    #expect(refinedSession.resultModel == refinedProfile.model)
    #expect(refinedSession.frames.filter(\.kept).count == refined.summary.sampleCount)
    #expect(try refinedSession.replay().accuracyDegrees == refined.summary.accuracyDegrees)
    core.endRefinement()

    // A fresh engine on the same store continues from the saved session.
    core = try EngineCore(screen: screen, modelDirectory: models, store: store, log: DiagnosticsLog(directory: directory))
    var ready = core.canRefineCalibration
    for _ in 0..<200 where !ready {
        Thread.sleep(forTimeInterval: 0.05)
        ready = core.canRefineCalibration
    }
    #expect(ready)
    try core.beginRefinement()
    let more = [samples[41], samples[112]]
    var moreResults: [RefinementResult] = []
    for (i, sample) in more.enumerated() {
        _ = try replay(sample, id: i, kind: .fit)
        let result = try core.refit()
        print(String(format: "replay refine after restart, point %d: error %.2f° -> %.2f°, accuracy %.2f°", i + 1,
                     result.lastPointErrorBeforeDegrees ?? -1, result.lastPointErrorAfterDegrees ?? -1, result.summary.accuracyDegrees))
        #expect((result.lastPointErrorAfterDegrees ?? .infinity) < 0.3)
        #expect(result.summary.fitTargetCount == fitSamples.count + extra.count + i + 1)
        moreResults.append(result)
    }
    #expect(try newestSession().targets.count == session.targets.count + extra.count + more.count)

    // Undo removes the newest point: the model is the one fitted before it was added, and so on back to the start.
    let undone = try core.undoLastRefinementPoint()
    #expect(undone.addedPointCount == 1)
    #expect(undone.summary.accuracyDegrees == moreResults[0].summary.accuracyDegrees)
    #expect(try newestSession().targets.count == session.targets.count + extra.count + 1)
    let undoneAll = try core.undoLastRefinementPoint()
    #expect(undoneAll.addedPointCount == 0)
    #expect(core.summary == refined.summary)
    #expect(store.load().profile?.model == refinedProfile.model)
    #expect(try newestSession().targets.count == session.targets.count + extra.count)
    #expect(try core.undoLastRefinementPoint().addedPointCount == 0)

    // A refit that throws keeps the previous model live, drops the offending point and leaves the refinement open.
    core.fitRun = { _, _, _ in throw CalibrationRunError.rejected(detail: "test") }
    _ = try replay(samples[64], id: 7, kind: .fit)
    #expect(throws: CalibrationError.self) { _ = try core.refit() }
    #expect(core.summary == refined.summary)
    #expect(store.load().profile?.model == refinedProfile.model)
    #expect(try replay(samples[64], id: 0, kind: nil).gaze != nil)
    core.fitRun = { try CalibrationRun.run(samples: $0, currentModel: $1, screen: $2) }
    _ = try replay(samples[64], id: 7, kind: .fit)
    let recovered = try core.refit()
    #expect(recovered.addedPointCount == 1)

    // Clearing the calibration closes the refinement and leaves nothing to refine.
    core.resetCalibration()
    #expect(!core.canRefineCalibration)
    #expect(throws: RefinementError.self) { _ = try core.refit() }
    #expect(throws: RefinementError.self) { try core.beginRefinement() }
}

@Test(.enabled(if: benchPersonPresent, "BenchData/MPIIFaceGaze/p01 not present"))
func engineReportsHeadphoneDiagnostics() throws {
    let person = root.appendingPathComponent("BenchData/MPIIFaceGaze/p01")
    let calibrationData = try Data(contentsOf: person.appendingPathComponent("calibration.json"))
    let text = try String(contentsOf: person.appendingPathComponent("samples.jsonl"), encoding: .utf8)
    let line = try #require(text.split(separator: "\n").first)
    let sample = try JSONDecoder().decode(Sample.self, from: Data(line.utf8))
    let screen = benchScreen(try JSONDecoder().decode(Calibration.self, from: calibrationData))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-headphones-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let models = try #require(ModelLocator.defaultDirectory() ?? Optional(root.appendingPathComponent("Models")))
    let core = try EngineCore(screen: screen, modelDirectory: models, store: ProfileStore(directory: directory), log: DiagnosticsLog(directory: directory))
    let faceImage = try #require(loadImage(sample.image))
    let face = try #require(makePixelBuffer(from: faceImage))
    let blankContext = try #require(CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let blankImage = try #require(blankContext.makeImage())
    let blank = try #require(makePixelBuffer(from: blankImage))

    // Frames at 30 Hz with gyro samples at 50 Hz turning at 0.5 rad/s (the photo itself does not move).
    var time = 50.0, imuTime = 50.0
    func run(_ buffer: CVPixelBuffer, frames: Int) -> EngineSnapshot {
        var last = EngineSnapshot()
        for _ in 0..<frames {
            time += 1.0 / 30
            while imuTime + 0.02 <= time {
                imuTime += 0.02
                core.addIMU(rotationRate: Vec3(0, 0.5, 0), timestamp: imuTime)
            }
            last = core.process(pixelBuffer: buffer, timestamp: time)
        }
        return last
    }
    #expect(run(face, frames: 5).headphoneDiagnostics == nil)   // motion API not reported yet (unsupported)
    core.setHeadphoneState(.connected(fused: false))
    let tracking = run(face, frames: 45)
    let d = try #require(tracking.headphoneDiagnostics)
    print(String(format: "replay headphones: %.0f Hz, last sample %.3f s ago, gyro %.1f°/s, camera %.1f°/s, aligned %@",
                 d.sampleRateHz, d.secondsSinceLastSample ?? -1, d.gyroSpeedDegPerSec, d.cameraSpeedDegPerSec, d.aligned ? "yes" : "no"))
    #expect(tracking.status == .tracking)
    #expect(abs(d.sampleRateHz - 50) <= 2)
    #expect((d.secondsSinceLastSample ?? 1) < 0.05)
    #expect(abs(d.gyroSpeedDegPerSec - 0.5 * 180 / .pi) < 1)
    #expect(d.cameraSpeedDegPerSec < 5)
    #expect(!d.aligned && d.lagMs == nil)

    // No face: still reported, so the panel works while the user looks away.
    let searching = run(blank, frames: 20)
    #expect(searching.status == .searching)
    let s = try #require(searching.headphoneDiagnostics)
    #expect(abs(s.sampleRateHz - 50) <= 2)
    #expect(abs(s.gyroSpeedDegPerSec - 0.5 * 180 / .pi) < 1)
    #expect(s.cameraSpeedDegPerSec == 0)

    // Samples stop: the rate falls to zero and the age grows.
    for _ in 0..<45 { time += 1.0 / 30; _ = core.process(pixelBuffer: blank, timestamp: time) }
    let silent = try #require(core.process(pixelBuffer: blank, timestamp: time + 0.01).headphoneDiagnostics)
    #expect(silent.sampleRateHz == 0)
    #expect((silent.secondsSinceLastSample ?? 0) > 1)

    // Not applicable when the setting is off or the motion API is missing.
    var settings = core.settings
    settings.useHeadphoneMotion = false
    core.setSettings(settings)
    #expect(run(face, frames: 2).headphoneDiagnostics == nil)
    settings.useHeadphoneMotion = true
    core.setSettings(settings)
    core.setHeadphoneState(.unsupported)
    #expect(run(face, frames: 2).headphoneDiagnostics == nil)
}
