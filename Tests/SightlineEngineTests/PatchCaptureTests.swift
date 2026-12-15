import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing
@testable import SightlineEngine
import SightlineCore
import SightlineKit
import SightlineVision

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// BenchData is not in the repository; tests that need it are reported as skipped without it.
let benchPersonPresent = FileManager.default.fileExists(
    atPath: root.appendingPathComponent("BenchData/MPIIFaceGaze/p01/samples.jsonl").path)

private func benchImage(_ index: Int) -> CGImage? {
    let dir = root.appendingPathComponent("BenchData/MPIIFaceGaze/p01")
    guard let text = try? String(contentsOf: dir.appendingPathComponent("samples.jsonl"), encoding: .utf8) else { return nil }
    let lines = text.split(separator: "\n")
    guard index < lines.count,
          let object = try? JSONSerialization.jsonObject(with: Data(lines[index].utf8)) as? [String: Any],
          let path = object["image"] as? String,
          let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

/// The patch the pipeline keeps and the angle convention needed to replay it; with SIGHTLINE_PATCH_TIMING set, also the
/// wall time of `EngineCore.process` while calibrating with the option off and on.
@Test(.enabled(if: benchPersonPresent, "BenchData/MPIIFaceGaze/p01 not present"))
func patchCaptureTiming() throws {
    let image = try #require(benchImage(0))
    let buffer = try #require(makePixelBuffer(from: image))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-patch-timing-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let models = try #require(ModelLocator.defaultDirectory() ?? Optional(root.appendingPathComponent("Models")))
    let store = ProfileStore(directory: directory)
    let screen = ScreenGeometry(sizeMM: Vec2(300, 190), sizePoints: Vec2(1512, 982), cameraMM: Vec2(150, -5))
    let core = try EngineCore(screen: screen, modelDirectory: models, store: store, log: DiagnosticsLog(directory: directory))
    var time = 10.0
    /// (median, mean) ms per `process` call.
    func run(frames: Int) -> (Double, Double) {
        core.beginCalibration()
        core.setCalibrationTarget(CalibrationTarget(id: 0, point: CGPoint(x: 700, y: 400), kind: .fit), at: time)
        for _ in 0..<20 { time += 1.0 / 30; _ = core.process(pixelBuffer: buffer, timestamp: time) }
        var ms: [Double] = []
        for _ in 0..<frames {
            time += 1.0 / 30
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = core.process(pixelBuffer: buffer, timestamp: time)
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        core.cancelCalibration()
        return (ms.sorted()[ms.count / 2], ms.reduce(0, +) / Double(ms.count))
    }
    // Engine timing only on request (meaningful in a release build: `swift test -c release`).
    var settings = core.settings
    for _ in 0..<(ProcessInfo.processInfo.environment["SIGHTLINE_PATCH_TIMING"] == nil ? 0 : 3) {
        settings.keepCalibrationPatches = false
        core.setSettings(settings)
        let off = run(frames: 200)
        settings.keepCalibrationPatches = true
        core.setSettings(settings)
        let on = run(frames: 200)
        print(String(format: "patch timing: capture off median %.2f mean %.2f ms/frame; on median %.2f mean %.2f ms/frame",
                     off.0, off.1, on.0, on.1))
    }
    core.patchWriter.flush()

    // The copy itself, as the pipeline times it.
    let pipeline = try FacePipeline(modelDirectory: models)
    pipeline.capturePatch = true
    let intrinsics = CameraIntrinsics(width: Double(image.width), height: Double(image.height), horizontalFOVDegrees: 68)
    let network = try GazeNetwork(modelDirectory: models)
    var copyMS: [Double] = [], convention: [Double] = [], rounding: [Double] = []
    for i in 0..<20 {
        let obs = try #require(pipeline.process(pixelBuffer: buffer, timestamp: Double(i) / 30, intrinsics: intrinsics))
        copyMS.append(try #require(pipeline.lastTimings["patch"]))
        let patch = try #require(pipeline.lastPatch)
        #expect(patch.rgb.count == 224 * 224 * 3)
        // Angle convention: the live output through the stored (row-serialised) rotation gives networkGaze exactly.
        let rn = try #require(GazePatch.rotation(rows: patch.normalizationRows))
        let stored = try #require(obs.networkGaze)
        let back = GazePatch.denormalize(pitch: patch.networkOutput.x, yaw: patch.networkOutput.y, normalizingRotation: rn)
        convention.append(max(abs(back.pitch - stored.pitch), abs(back.yaw - stored.yaw)) * 180 / .pi)
        // Pixels: the 8-bit patch vs the unrounded samples the network saw.
        let again = try #require(network.run(rgb: patch.rgb))
        rounding.append(GazePatch.denormalize(pitch: again.pitch, yaw: again.yaw, normalizingRotation: rn).angle(to: stored) * 180 / .pi)
    }
    print(String(format: "patch timing: patch copy on the capture thread median %.3f ms", copyMS.sorted()[10]))
    print(String(format: "patch convention: max %.2e°; 8-bit rounding of the patch moves the output by %.4f° (same frame each time)",
                 convention.max() ?? .nan, rounding.max() ?? .nan))
    #expect((convention.max() ?? .infinity) < 1e-9)
}

/// The patch capture path end to end without a camera: benchmark photos replayed through the engine with the option
/// on (calibration, refinement, failed and cancelled runs), checking files, session references, pruning, the
/// round trip of the stored network angles, and that sessions without the new fields still decode.
@Test(.enabled(if: benchPersonPresent, "BenchData/MPIIFaceGaze/p01 not present"))
func calibrationKeepsGazePatches() throws {
    let person = root.appendingPathComponent("BenchData/MPIIFaceGaze/p01")
    let text = try String(contentsOf: person.appendingPathComponent("samples.jsonl"), encoding: .utf8)
    struct Sample: Decodable { var image: String; var gazeScreenPx: [Double]; var fx: Double }
    let samples = text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Sample.self, from: Data($0.utf8)) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-patches-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ProfileStore(directory: directory)
    var profile = EngineProfile()
    profile.cameraFOV = CameraFOV(horizontalDegrees: 2 * atan(640 / samples[0].fx) * 180 / .pi, source: .measured)
    profile.settings.keepCalibrationPatches = true
    store.save(profile)
    let models = try #require(ModelLocator.defaultDirectory() ?? Optional(root.appendingPathComponent("Models")))
    let screen = ScreenGeometry(sizeMM: Vec2(400, 250), sizePoints: Vec2(1280, 800), cameraMM: Vec2(200, -10))
    let core = try EngineCore(screen: screen, modelDirectory: models, store: store, log: DiagnosticsLog(directory: directory))
    if ProcessInfo.processInfo.environment["SIGHTLINE_PATCH_FORMAT"] == "png" { core.patchWriter = PatchWriter(format: .png) }
    let fm = FileManager.default
    core.setLid(angle: 111, isMoving: false, timestamp: 1)

    var time = 100.0
    func replay(_ sample: Sample, id: Int, kind: CalibrationTarget.Kind, frames: Int = 30) throws {
        let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: sample.image) as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let buffer = try #require(makePixelBuffer(from: image))
        // Spread the bench's screen pixels over this screen.
        let point = CGPoint(x: sample.gazeScreenPx[0] * 1280 / 1920, y: sample.gazeScreenPx[1] * 800 / 1200)
        core.setCalibrationTarget(CalibrationTarget(id: id, point: point, kind: kind), at: time)
        for _ in 0..<frames { time += 1.0 / 30; _ = core.process(pixelBuffer: buffer, timestamp: time) }
        core.setCalibrationTarget(nil, at: time)
    }
    func names(_ filter: (String) -> Bool) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: core.sessionDirectory.path)) ?? []).filter(filter).sorted()
    }
    func sessionFiles() -> [String] { names { $0.hasPrefix("calibration-") && $0.hasSuffix(".json") } }
    func patchDirectories() -> [String] { names { $0.hasSuffix(CalibrationSession.patchDirectorySuffix) } }
    func newest() throws -> CalibrationSession {
        let name = try #require(sessionFiles().last)
        return try CalibrationSession.load(core.sessionDirectory.appendingPathComponent(name))
    }
    /// Every frame has a patch file that exists.
    func checkPatches(_ session: CalibrationSession) throws -> URL {
        let dir = core.sessionDirectory.appendingPathComponent(try #require(session.patchDirectory))
        #expect(session.frames.allSatisfy { $0.patchFile != nil && $0.gazeNormalization?.count == 9 })
        #expect(session.frames.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0.patchFile ?? "-").path) })
        return dir
    }

    // Calibration with patches.
    core.beginCalibration()
    for (i, s) in stride(from: 0, to: 160, by: 10).map({ samples[$0] }).enumerated() { try replay(s, id: i, kind: .fit) }
    for (i, s) in stride(from: 5, to: 85, by: 10).map({ samples[$0] }).enumerated() { try replay(s, id: 100 + i, kind: .validation) }
    let summary = try core.finishCalibration()
    core.patchWriter.flush()
    let calibration = try newest()
    let patchDir = try checkPatches(calibration)
    let firstDirectory = try #require(calibration.patchDirectory)
    #expect(calibration.frames.allSatisfy { $0.lidAngle == 111 })
    #expect(try fm.contentsOfDirectory(atPath: patchDir.path).count == calibration.frames.count)
    let bytes = try fm.contentsOfDirectory(at: patchDir, includingPropertiesForKeys: [.fileSizeKey])
        .compactMap { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.reduce(0, +)
    print(String(format: "patch capture: %d frames, %.1f KB per patch, %.1f MB for the session (%@)", calibration.frames.count,
                 Double(bytes) / Double(calibration.frames.count) / 1024, Double(bytes) / 1e6, core.patchWriter.format.fileExtension))
    print("patch capture calibration: \(summary.accuracyDegrees)°")

    // Round trip: the stored network angles come back from the saved patches.
    let network = try GazeNetwork(modelDirectory: models)
    var diffs: [Double] = []
    for f in calibration.frames {
        let rgb = try #require(GazePatch.decodeRGB(Data(contentsOf: patchDir.appendingPathComponent(f.patchFile!))))
        let out = try #require(network.run(rgb: rgb))
        let rn = try #require(GazePatch.rotation(rows: f.gazeNormalization ?? []))
        let again = GazePatch.denormalize(pitch: out.pitch, yaw: out.yaw, normalizingRotation: rn)
        let stored = try #require(f.observation.networkGaze)
        diffs.append(again.angle(to: stored) * 180 / .pi)
    }
    let maxDiff = diffs.max() ?? .nan, meanDiff = diffs.reduce(0, +) / Double(diffs.count)
    print(String(format: "patch round trip: max %.4f° mean %.4f° over %d frames", maxDiff, meanDiff, diffs.count))
    // What is left is the network's response to rounding its bilinear samples to 8 bits (and JPEG's loss); the
    // angle convention itself is checked exactly in `patchCaptureTiming`.
    if case .png = core.patchWriter.format { #expect(meanDiff < 0.05 && maxDiff < 0.25) } else { #expect(meanDiff < 0.5) }

    // Refinement: each refit's file references the same directory; the superseded file goes, its patches stay.
    try core.beginRefinement()
    for (i, s) in [samples[2], samples[87]].enumerated() {
        try replay(s, id: i, kind: .fit)
        _ = try core.refit()
    }
    core.patchWriter.flush()
    let refined = try newest()
    #expect(sessionFiles().count == 2)
    #expect(refined.patchDirectory == firstDirectory)
    #expect(refined.frames.count > calibration.frames.count)
    _ = try checkPatches(refined)
    #expect(fm.fileExists(atPath: core.sessionDirectory.appendingPathComponent(sessionFiles()[0]).path))
    _ = try checkPatches(CalibrationSession.load(core.sessionDirectory.appendingPathComponent(sessionFiles()[0])))
    core.endRefinement()
    if let keep = ProcessInfo.processInfo.environment["SIGHTLINE_KEEP_PATCH_SESSION"] {
        let out = URL(fileURLWithPath: keep)
        try? fm.removeItem(at: out)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        for name in sessionFiles() + patchDirectories() {
            try fm.copyItem(at: core.sessionDirectory.appendingPathComponent(name), to: out.appendingPathComponent(name))
        }
    }

    // A cancelled run's directory is referenced by nothing and goes.
    core.beginCalibration()
    try replay(samples[10], id: 0, kind: .fit, frames: 10)
    core.cancelCalibration()
    core.patchWriter.flush()
    #expect(patchDirectories() == [firstDirectory])

    // Three more runs (failed fits still save their session): only the newest three runs keep patches, every
    // session file stays.
    for run in 0..<3 {
        Thread.sleep(forTimeInterval: 1.05)  // session file names have one-second resolution
        core.beginCalibration()
        try replay(samples[20 + run], id: 0, kind: .fit, frames: 12)
        #expect(throws: CalibrationError.self) { _ = try core.finishCalibration() }
    }
    core.patchWriter.flush()
    #expect(sessionFiles().count == 5)
    let directories = patchDirectories()
    #expect(directories.count == 3 && !directories.contains(firstDirectory))
    #expect(try newest().patchDirectory == directories.last)

    // Sessions written before these fields existed still decode.
    let data = try Data(contentsOf: core.sessionDirectory.appendingPathComponent(sessionFiles()[0]))
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object["patchDirectory"] = nil
    object["frames"] = (object["frames"] as? [[String: Any]])?.map { frame in
        var frame = frame
        for key in ["patchFile", "gazeNormalization", "lidAngle"] { frame[key] = nil }
        return frame
    }
    let old = try CalibrationSession.decode(JSONSerialization.data(withJSONObject: object))
    #expect(old.patchDirectory == nil && old.frames.allSatisfy { $0.patchFile == nil && $0.lidAngle == nil })
    #expect(old.frames.count == calibration.frames.count)
}
