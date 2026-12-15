import AVFoundation
import Foundation
import simd
import Testing
@testable import SightlineCore
@testable import SightlineEngine
import SightlineKit
import SightlineSensors
import SightlineVision

// Engine behaviour that needs no camera and no benchmark data: the models are loaded, but no frame is processed.

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// A temporary Application Support / Logs pair with an engine core on top.
final class TemporaryEngine {
    let directory: URL
    let store: ProfileStore
    let log: DiagnosticsLog
    let core: EngineCore
    static let screen = ScreenGeometry(sizeMM: Vec2(300, 190), sizePoints: Vec2(1512, 982), cameraMM: Vec2(150, -5))

    init(directory existing: URL? = nil, readOnly: Bool = false, logMaxBytes: Int = 1_000_000) throws {
        directory = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("sightline-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = ProfileStore(directory: directory, readOnly: readOnly)
        log = DiagnosticsLog(directory: directory.appendingPathComponent("Logs"), maxBytes: logMaxBytes, rotates: !readOnly)
        let models = try #require(ModelLocator.defaultDirectory() ?? Optional(root.appendingPathComponent("Models")))
        core = try EngineCore(screen: Self.screen, modelDirectory: models, store: store, log: log)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    /// The log's text once every pending write has landed.
    func logText() -> String {
        log.flush()
        return (try? String(contentsOf: log.url, encoding: .utf8)) ?? ""
    }
}

/// A model that differs from `.uncalibrated`, so tests can tell whether a fit was applied.
let fittedModel = GazeModel(primary: .passthrough(.geometric), fallback: .passthrough(.network))

func fakeRunResult(_ model: GazeModel = fittedModel, accuracy: Double = 1.25) -> CalibrationRunResult {
    CalibrationRunResult(model: model, accuracyDegrees: accuracy, accuracyMM: 12, precisionDegrees: 0.2, fitTargetCount: 9,
                         sampleCount: 120, validation: [], distanceMM: 520, detail: "fake fit", fit: nil, measuredModel: model)
}

/// How long a test waits for a background fit to start or finish before calling it a deadlock.
let blockedFitGuardSeconds = 600.0

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

@Suite(.serialized) struct CalibrationCancelTests {
    /// Runs `finishCalibration` on a background thread with a fit that blocks until released, calling `whileFitting`
    /// once the fit has started.
    private func finishWithBlockedFit(_ core: EngineCore, result: CalibrationRunResult,
                                      whileFitting: () -> Void) -> Result<CalibrationSummary, Error>? {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        core.fitRun = { _, _, _ in
            entered.signal()
            release.wait()
            return result
        }
        let outcome = Box<Result<CalibrationSummary, Error>>()
        // A thread of its own, not a GCD global queue: on a 3-core CI runner busy with the replay tests the
        // workqueue did not start a queued block for over a minute. The waits are deadlock guards, not timings.
        Thread.detachNewThread {
            outcome.value = Result { try core.finishCalibration() }
            done.signal()
        }
        guard entered.wait(timeout: .now() + blockedFitGuardSeconds) == .success else { release.signal(); return nil }
        whileFitting()
        release.signal()
        guard done.wait(timeout: .now() + blockedFitGuardSeconds) == .success else { return nil }
        return outcome.value
    }

    @Test func finishedCalibrationAppliesAndSaves() throws {
        let env = try TemporaryEngine()
        defer { env.remove() }
        env.core.beginCalibration()
        let outcome = try #require(finishWithBlockedFit(env.core, result: fakeRunResult()) {})
        let summary = try outcome.get()
        #expect(env.core.summary == summary)
        #expect(FileManager.default.fileExists(atPath: env.store.url.path))
        #expect(env.store.load().profile?.model == fittedModel)
    }

    /// Esc while "fitting": the fit finishing afterwards must not apply, must not save, and the previous model stays.
    @Test func cancelDuringFittingDiscardsTheFit() throws {
        let env = try TemporaryEngine()
        defer { env.remove() }

        // An existing calibration (model A) on disk.
        let previousModel = GazeModel(primary: .passthrough(.network), fallback: .passthrough(.network))
        env.core.beginCalibration()
        let first = try #require(finishWithBlockedFit(env.core, result: fakeRunResult(previousModel, accuracy: 2)) {})
        let previousSummary = try first.get()
        let savedBefore = try Data(contentsOf: env.store.url)

        // A new calibration, cancelled while its fit runs.
        env.core.beginCalibration()
        let outcome = try #require(finishWithBlockedFit(env.core, result: fakeRunResult(fittedModel, accuracy: 0.5)) {
            env.core.cancelCalibration()
        })
        #expect(throws: CancellationError.self) { _ = try outcome.get() }
        #expect(env.core.summary == previousSummary)
        #expect(try Data(contentsOf: env.store.url) == savedBefore)
        #expect(env.store.load().profile?.model == previousModel)
        // Saving for another reason later still writes the previous model, not the cancelled fit.
        env.core.save()
        #expect(env.store.load().profile?.model == previousModel)
    }

    @Test func cancelDuringFirstFitLeavesNoProfile() throws {
        let env = try TemporaryEngine()
        defer { env.remove() }
        env.core.beginCalibration()
        let outcome = try #require(finishWithBlockedFit(env.core, result: fakeRunResult()) { env.core.cancelCalibration() })
        #expect(throws: CancellationError.self) { _ = try outcome.get() }
        #expect(env.core.summary == nil)
        #expect(!FileManager.default.fileExists(atPath: env.store.url.path))
    }
}

// MARK: - Profile persistence

@Suite(.serialized) struct ProfileStoreTests {
    private func directory() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-profile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func corruptCopies(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasPrefix("profile.corrupt-") }.sorted()
    }

    /// A complete profile as JSON, with a calibrated model, for editing in tests.
    private func savedProfileJSON() throws -> [String: Any] {
        var profile = EngineProfile()
        profile.model = fittedModel
        profile.summary = CalibrationSummary(date: Date(timeIntervalSince1970: 1_800_000_000), accuracyDegrees: 1.5, accuracyMM: 14,
                                             precisionDegrees: 0.2, fitTargetCount: 9, sampleCount: 100, validation: [],
                                             lidAngle: 110, distanceMM: 520)
        profile.cameraFOV = CameraFOV(horizontalDegrees: 61.5, source: .measured)
        profile.settings.smoothing = 0.8
        let data = try JSONEncoder().encode(profile)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func write(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    @Test(arguments: ["empty", "truncated", "garbage", "array"])
    func unreadableFileIsMovedAsideNotOverwritten(kind: String) throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(directory: dir)
        let full = try JSONSerialization.data(withJSONObject: try savedProfileJSON())
        let bytes: Data = switch kind {
        case "empty": Data()
        case "truncated": full.prefix(full.count / 2)
        case "garbage": Data("not json at all".utf8)
        default: Data("[1, 2, 3]".utf8)
        }
        try bytes.write(to: store.url)

        let result = store.load()
        #expect(result.profile == nil)
        guard case .unreadable(let backup?) = result.issue else { Issue.record("expected unreadable with backup, got \(String(describing: result.issue))"); return }
        #expect(result.logMessage?.contains("could not be read") == true)
        // Moved aside byte for byte, and the original path is free for a fresh profile.
        #expect(try Data(contentsOf: dir.appendingPathComponent(backup)) == bytes)
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        #expect(store.save(EngineProfile()).error == nil)
        #expect(try Data(contentsOf: dir.appendingPathComponent(backup)) == bytes)
    }

    @Test func missingKeysKeepDefaultsAndTheCalibration() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(directory: dir)
        var object = try savedProfileJSON()
        object["settings"] = nil
        object["cameraFOV"] = nil
        object["refiner"] = nil
        var model = try #require(object["model"] as? [String: Any])
        model["fallback"] = nil
        object["model"] = model
        object["someFutureKey"] = ["x": 1]
        try write(object, to: store.url)

        let result = store.load()
        let profile = try #require(result.profile)
        #expect(result.issue == nil)
        #expect(profile.model.primary == fittedModel.primary)
        #expect(profile.model.fallback == GazeModel.uncalibrated.fallback)
        #expect(profile.summary?.accuracyDegrees == 1.5)
        #expect(profile.settings == EngineSettings())
        #expect(profile.cameraFOV == EngineProfile().cameraFOV)
        #expect(corruptCopies(in: dir).isEmpty)
    }

    @Test func missingModelWithSummaryIsReported() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(directory: dir)
        var object = try savedProfileJSON()
        object["model"] = nil
        try write(object, to: store.url)
        let result = store.load()
        let profile = try #require(result.profile)
        #expect(profile.model == .uncalibrated && profile.summary == nil)
        #expect(profile.settings.smoothing == 0.8)
        guard case .partiallyRead(let fields, let backup?) = result.issue else { Issue.record("expected partiallyRead"); return }
        #expect(fields == ["model"])
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(backup).path))
    }

    @Test func brokenFieldIsResetAndTheOriginalCopied() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(directory: dir)
        var object = try savedProfileJSON()
        object["model"] = ["primary": "nonsense"]
        try write(object, to: store.url)
        let original = try Data(contentsOf: store.url)

        let result = store.load()
        let profile = try #require(result.profile)
        // The model is gone, so the summary that described it goes too; other parts survive.
        #expect(profile.model == .uncalibrated && profile.summary == nil)
        #expect(profile.cameraFOV.horizontalDegrees == 61.5 && profile.settings.smoothing == 0.8)
        guard case .partiallyRead(let fields, let backup?) = result.issue else { Issue.record("expected partiallyRead"); return }
        #expect(fields == ["model"])
        #expect(try Data(contentsOf: dir.appendingPathComponent(backup)) == original)
        #expect(result.logMessage?.contains("model") == true)
    }

    /// Copies set aside in the same millisecond get "-2"-style suffixes; pruning must still keep the newest three. The
    /// clock is injected, so collisions happen every run (they used to depend on timing, and "-2" sorted before ".").
    @Test func atMostThreeCorruptCopiesAreKept() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // Two copies in one millisecond, then three in the next, then one more (10 in one ms checks numeric order).
        let times = [0.0, 0, 0.001, 0.001, 0.001, 0.002] + Array(repeating: 0.003, count: 10)
        final class Clock: @unchecked Sendable { var times: [Double] = []; var i = 0 }
        let clock = Clock()
        clock.times = times
        let store = ProfileStore(directory: dir) { defer { clock.i += 1 }; return base.addingTimeInterval(clock.times[clock.i]) }
        var backups: [String] = []
        for i in 0..<6 {
            try Data("broken \(i)".utf8).write(to: store.url)
            guard case .unreadable(let backup?) = store.load().issue else { Issue.record("expected unreadable"); return }
            backups.append(backup)
            #expect(corruptCopies(in: dir).count == min(i + 1, ProfileStore.keptCorruptCopies))
        }
        #expect(Set(corruptCopies(in: dir)) == Set(backups.suffix(ProfileStore.keptCorruptCopies)))
        // The newest copy's contents survive.
        #expect(try String(contentsOf: dir.appendingPathComponent(backups[5]), encoding: .utf8) == "broken 5")
        for i in 6..<16 {
            try Data("broken \(i)".utf8).write(to: store.url)
            guard case .unreadable(let backup?) = store.load().issue else { Issue.record("expected unreadable"); return }
            backups.append(backup)
        }
        #expect(Set(corruptCopies(in: dir)) == Set(backups.suffix(ProfileStore.keptCorruptCopies)))
    }

    @Test func corruptCopyNamesOrderByTimeThenSequence() {
        let names = ["profile.corrupt-20260101-120000-000.json", "profile.corrupt-20260101-120000-000-2.json",
                     "profile.corrupt-20260101-120000-000-010.json", "profile.corrupt-20260101-120000-001-001.json",
                     "profile.corrupt-20260101-120000-001-009.json", "profile.corrupt-junk.json"]
        let sorted = names.sorted { ProfileStore.corruptCopyOrder($0) < ProfileStore.corruptCopyOrder($1) }
        #expect(sorted == ["profile.corrupt-junk.json", "profile.corrupt-20260101-120000-000.json",
                           "profile.corrupt-20260101-120000-000-2.json", "profile.corrupt-20260101-120000-000-010.json",
                           "profile.corrupt-20260101-120000-001-001.json", "profile.corrupt-20260101-120000-001-009.json"])
    }

    @Test func fileThatCannotBeMovedAsideIsNeverOverwritten() throws {
        let dir = try directory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = ProfileStore(directory: dir)
        try Data("{ truncated".utf8).write(to: store.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let result = store.load()
        guard case .keptInPlace(let file, let folder, let recovery, false)? = result.issue else { Issue.record("expected keptInPlace, got \(String(describing: result.issue))"); return }
        #expect(file == "profile.json" && recovery == "profile.recovered.json" && folder == abbreviatingHomeDirectory(dir.path))
        #expect(result.logMessage?.contains("could not be moved aside") == true)
        // While the folder stays read-only nothing can be saved, and the file stays as it is.
        let failed = store.save(EngineProfile())
        #expect(failed.error != nil && failed.failures == 1)
        #expect(try String(contentsOf: store.url, encoding: .utf8) == "{ truncated")
        // With the folder writable again, the next save sets the file aside first, then writes a fresh profile.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let save = store.save(EngineProfile())
        #expect(save.error == nil)
        guard case .unreadable(let backup?)? = save.resolved else { Issue.record("expected the file set aside"); return }
        #expect(try String(contentsOf: dir.appendingPathComponent(backup), encoding: .utf8) == "{ truncated")
        #expect(store.load().profile != nil)
    }

    /// The full cycle for a profile that can neither be read nor moved aside: calibrating saves to the recovery file,
    /// the next launch uses it, and the original's bytes are never touched. Once the original can be dealt with, the
    /// normal file takes over and the recovery file goes.
    @Test(arguments: ["immutable", "noReadPermission"])
    func stuckProfileStillKeepsANewCalibration(kind: String) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-stuck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let main = dir.appendingPathComponent("profile.json")
        let original = Data("{ \"model\": truncated".utf8)
        try original.write(to: main)
        func lock() throws {
            if kind == "immutable" { try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: main.path) }
            else { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: main.path) }
        }
        func unlock() {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: main.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: main.path)
        }
        func originalBytes() throws -> Data {
            if kind == "noReadPermission" { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: main.path) }
            defer { if kind == "noReadPermission" { try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: main.path) } }
            return try Data(contentsOf: main)
        }
        try lock()
        defer { unlock(); try? FileManager.default.removeItem(at: dir) }

        let first = try TemporaryEngine(directory: dir)
        let expectedIssue = ProfileIssue.keptInPlace(fileName: "profile.json", folder: abbreviatingHomeDirectory(dir.path),
                                                     recoveryFileName: "profile.recovered.json", recoveryLoaded: false)
        #expect(first.core.profileIssue == expectedIssue)
        #expect(first.core.summary == nil)
        first.core.beginCalibration()
        first.core.fitRun = { _, _, _ in fakeRunResult() }
        let summary = try first.core.finishCalibration()
        first.core.save()
        #expect(first.core.profileIssue == expectedIssue)  // saved (to the recovery file): no "not saved" warning
        #expect(FileManager.default.fileExists(atPath: first.store.recoveryURL.path))
        #expect(try originalBytes() == original)
        #expect(corruptCopies(in: dir).isEmpty)

        // Relaunch: the calibration is there, the original still untouched.
        let second = try TemporaryEngine(directory: dir)
        #expect(second.core.summary == summary)
        #expect(second.store.load().profile?.model == fittedModel)
        #expect(second.core.profileIssue == .keptInPlace(fileName: "profile.json", folder: abbreviatingHomeDirectory(dir.path),
                                                          recoveryFileName: "profile.recovered.json", recoveryLoaded: true))
        #expect(try originalBytes() == original)

        // The user frees the file and relaunches: it is set aside, the calibration moves back to profile.json.
        unlock()
        let third = try TemporaryEngine(directory: dir)
        #expect(third.core.summary == summary)
        guard case .unreadable(let backup?)? = third.core.profileIssue else { Issue.record("expected set aside, got \(String(describing: third.core.profileIssue))"); return }
        #expect(try Data(contentsOf: dir.appendingPathComponent(backup)) == original)
        third.core.save()
        #expect(!FileManager.default.fileExists(atPath: third.store.recoveryURL.path))
        #expect(ProfileStore(directory: dir).load().profile?.model == fittedModel)
    }

    @Test func saveFailuresAreLoggedAndSurfaced() throws {
        let env = try TemporaryEngine()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: env.directory.path)
            env.remove()
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: env.directory.path)
        env.core.save()
        #expect(env.core.profileIssue == nil)  // one failure may be a hiccup
        env.core.save()
        guard case .notSaved(let reason) = env.core.profileIssue else { Issue.record("expected notSaved"); return }
        #expect(!reason.isEmpty)
        #expect(env.logText().contains("profile not saved (2 in a row)"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: env.directory.path)
        env.core.save()
        #expect(env.core.profileIssue == nil)
        #expect(env.store.load().profile != nil)
        #expect(env.logText().contains("profile saved again"))
    }

    @Test func engineReportsAnUnreadableProfileAndKeepsIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{\"model\": {\"primary\"".utf8).write(to: dir.appendingPathComponent("profile.json"))
        let env = try TemporaryEngine(directory: dir)
        defer { env.remove() }
        guard case .unreadable(let backup?) = env.core.profileIssue else { Issue.record("expected unreadable"); return }
        #expect(env.logText().contains("profile could not be read"))
        // Later saves write a new profile; the unreadable one stays where it was moved.
        env.core.save()
        #expect(env.store.load().profile != nil)
        #expect(try String(contentsOf: dir.appendingPathComponent(backup), encoding: .utf8) == "{\"model\": {\"primary\"")
        #expect(env.core.profileIssue == .unreadable(backupFileName: backup))
    }

    /// The real profile on this Mac (copied, never touched) still loads completely.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: ProfileStore().url.path), "no profile on this Mac"))
    func existingUserProfileLoadsCleanly() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(directory: dir)
        try FileManager.default.copyItem(at: ProfileStore().url, to: store.url)
        let result = store.load()
        #expect(result.profile != nil)
        #expect(result.issue == nil)
    }
}

// MARK: - Growth limits

@Test func engineLogRotatesDuringLongRuns() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = DiagnosticsLog(directory: dir, maxBytes: 2_000)
    for i in 0..<400 { log.write("line \(i) with some padding to fill the log faster") }
    log.flush()
    let size = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1 }
    #expect(size(log.url) > 0 && size(log.url) <= 2_000)
    #expect(size(log.rotatedURL) > 0 && size(log.rotatedURL) <= 2_000)
    #expect(try String(contentsOf: log.url, encoding: .utf8).contains("line 399 "))
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    #expect(Set(names) == ["engine.log", "engine.1.log"])
    // A new process starting on an oversized log rotates it before writing.
    try Data(count: 5_000).write(to: log.url)
    let next = DiagnosticsLog(directory: dir, maxBytes: 2_000)
    next.write("fresh")
    next.flush()
    #expect(size(next.url) < 100)
    #expect(size(next.rotatedURL) == 5_000)
}

@Test func lidSweepFilesArePrunedToTheNewestTen() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-sweeps-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let names = (0..<14).map { String(format: "lid-sweep-20261201-1200%02d.csv", $0) }
    for name in names { try Data("x".utf8).write(to: dir.appendingPathComponent(name)) }
    try Data("keep".utf8).write(to: dir.appendingPathComponent("engine.log"))
    EngineCore.pruneLidSweeps(in: dir, keep: EngineCore.keptLidSweeps)
    let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    #expect(Set(left) == Set(names.suffix(10) + ["engine.log"]))
}

// MARK: - Camera choice

@Test func onlyTheBuiltInCameraIsAccepted() {
    let builtIn = CameraCandidate(uniqueID: "lid", deviceType: AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue,
                                  isContinuityCamera: false, isConnected: true)
    let usb = CameraCandidate(uniqueID: "usb", deviceType: AVCaptureDevice.DeviceType.external.rawValue, isContinuityCamera: false, isConnected: true)
    let iPhone = CameraCandidate(uniqueID: "phone", deviceType: AVCaptureDevice.DeviceType.continuityCamera.rawValue,
                                 isContinuityCamera: true, isConnected: true)
    // An iPhone that reports a wide-angle type is still a Continuity Camera.
    let iPhoneWide = CameraCandidate(uniqueID: "phone2", deviceType: AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue,
                                     isContinuityCamera: true, isConnected: true)
    var gone = builtIn
    gone.isConnected = false
    #expect(CameraCandidate.chooseBuiltIn(from: [usb, iPhone, builtIn]) == "lid")
    #expect(CameraCandidate.chooseBuiltIn(from: [usb, iPhone, iPhoneWide]) == nil)
    #expect(CameraCandidate.chooseBuiltIn(from: [gone, usb]) == nil)
    #expect(CameraCandidate.chooseBuiltIn(from: []) == nil)
}

@Test func cameraLossMapsToAnExplicitState() {
    #expect(TrackingEngine.cameraIssue(for: .noCamera) == .noBuiltInCamera)
    #expect(TrackingEngine.cameraIssue(for: .disconnected) == .disconnected)
    #expect(TrackingEngine.cameraIssue(for: .interrupted) == .interrupted)
    #expect(TrackingEngine.cameraIssue(for: .runtime("boom")) == .failed("boom"))
    #expect(TrackingEngine.cameraIssue(for: .notAuthorized) == nil)
}

// MARK: - Display changes

@Test func calibrationFollowsADisplayModeChange() throws {
    let env = try TemporaryEngine()
    defer { env.remove() }
    env.core.beginCalibration()
    let outcome = Result { () throws -> CalibrationSummary in
        env.core.fitRun = { _, _, _ in fakeRunResult() }
        return try env.core.finishCalibration()
    }
    let summary = try outcome.get()
    // "More space": same panel, more points. The model (angles) and summary stay; the point mapping follows.
    var scaled = TemporaryEngine.screen
    scaled.sizePoints = Vec2(1800, 1169)
    env.core.setScreen(scaled)
    #expect(env.core.screen == scaled)
    #expect(env.core.summary == summary)
    let mm = Vec2(150, 95)
    #expect(simd_distance(env.core.screen.points(fromMM: mm), Vec2(900, 584.5)) < 1)

    // A calibration collected across the change is not applied.
    env.core.beginCalibration()
    env.core.setScreen(TemporaryEngine.screen)
    #expect(throws: CalibrationError.self) { _ = try env.core.finishCalibration() }
    #expect(env.core.summary == summary)
}

// MARK: - Fixtures on disk

/// A calibration session with kept fit frames whose result is `model`, as the engine writes it.
func fitSession(date: Date, model: GazeModel = fittedModel, accuracy: Double = 1.5) -> CalibrationSession {
    let screen = TemporaryEngine.screen
    let eye = Vec3(0, 50, 550)
    let obs = FaceObservation(timestamp: 0, imageSize: Vec2(1280, 720), faceBox: SIMD4(0.4, 0.4, 0.2, 0.2), landmarks: [],
                              headRotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), headPosition: eye,
                              eyeLeft: eye + Vec3(30, 0, 0), eyeRight: eye - Vec3(30, 0, 0), irisLeft: .zero, irisRight: .zero,
                              opennessLeft: 0.3, opennessRight: 0.3, networkGaze: GazeAngles(pitch: 0, yaw: 0),
                              irisDiameterPx: 20, confidence: 1, meanLuma: 0.5)
    let targets = (0..<3).map { CalibrationSession.Target(id: $0, point: Vec2(200 + 500 * Double($0), 400), kind: .fit, order: $0) }
    let frames = targets.flatMap { t in
        (0..<4).map { _ in
            CalibrationSession.Frame(targetID: t.id, targetPoint: t.point, observation: obs, visionHeadRotation: obs.headRotation,
                                     rawAngles: GazeAngles(pitch: 0, yaw: 0), headSpeed: 0, headStill: true, kept: true, dropReason: nil)
        }
    }
    var session = CalibrationSession(date: date, screen: screen, cameraFOVDegrees: 68, cameraFOVSource: "assumed", lidAngle: nil,
                                     headphoneFusion: .init(enabled: false, active: false, aligned: false), previousModel: .uncalibrated,
                                     targets: targets, frames: frames, outcome: .init(accuracyDegrees: accuracy, accuracyMM: 14, precisionDegrees: 0.2))
    session.resultModel = model
    return session
}

/// A calibrated profile (fitted model, matching summary) and the session behind it in `directory`.
func writeCalibratedProfile(in directory: URL, settings: EngineSettings = EngineSettings()) throws -> URL {
    var profile = EngineProfile()
    profile.model = fittedModel
    profile.summary = CalibrationSummary(date: Date(timeIntervalSince1970: 1_767_268_800), accuracyDegrees: 1.5, accuracyMM: 14,
                                         precisionDegrees: 0.2, fitTargetCount: 3, sampleCount: 12, validation: [], lidAngle: nil, distanceMM: 550)
    profile.settings = settings
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    #expect(ProfileStore(directory: directory).save(profile).error == nil)
    return try fitSession(date: Date(timeIntervalSince1970: 1_767_268_800))
        .write(to: directory.appendingPathComponent("sessions"))
}

/// Every file and folder under `directory` with its bytes, modification date and permissions.
func directoryState(_ directory: URL, excluding: Set<String> = []) -> [String: String] {
    var state: [String: String] = [:]
    let fm = FileManager.default
    let base = directory.resolvingSymlinksInPath().path
    guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [:] }
    var paths = [directory]
    for case let url as URL in walker { paths.append(url) }
    for url in paths {
        let path = url.resolvingSymlinksInPath().path
        let relative = path == base ? "." : String(path.dropFirst(base.count + 1))
        guard !excluding.contains(relative), let attributes = try? fm.attributesOfItem(atPath: url.path) else { continue }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        let permissions = attributes[.posixPermissions] as? Int ?? -1
        let isDirectory = attributes[.type] as? FileAttributeType == .typeDirectory
        let contents = isDirectory ? "dir" : ((try? Data(contentsOf: url))?.base64EncodedString() ?? "unreadable")
        state[relative] = "\(modified) \(permissions) \(contents)"
    }
    return state
}

// MARK: - Read-only engines (the self-test)

@Suite(.serialized) struct ReadOnlyEngineTests {
    /// A data folder with everything the engine might write, prune or move: a calibrated profile (patches on), its
    /// session, an orphan patch folder, more lid-sweep files than are kept, and a log over its size limit.
    private func populatedDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-ro-\(UUID().uuidString)")
        var settings = EngineSettings()
        settings.keepCalibrationPatches = true
        _ = try writeCalibratedProfile(in: dir, settings: settings)
        let orphan = dir.appendingPathComponent("sessions/calibration-20250101-000000-000.patches")
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        try Data("jpeg".utf8).write(to: orphan.appendingPathComponent("c-000000.jpg"))
        let logs = dir.appendingPathComponent("Logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        for i in 0..<12 { try Data("x".utf8).write(to: logs.appendingPathComponent(String(format: "lid-sweep-20251201-1200%02d.csv", i))) }
        try Data(repeating: 0x41, count: 600).write(to: logs.appendingPathComponent("engine.log"))
        return dir
    }

    /// Everything that saves, writes sessions or patches, prunes or writes lid-sweep files, with no camera.
    private func exercise(_ env: TemporaryEngine) throws {
        env.core.fitRun = { _, _, _ in fakeRunResult(accuracy: 0.9) }
        env.core.now = { Date(timeIntervalSince1970: 1_767_300_000) }
        // Refinement of the saved calibration: the refit writes a session file in a read-write engine.
        try env.core.beginRefinement()
        _ = try env.core.refit()
        env.core.endRefinement()
        var settings = env.core.settings
        settings.smoothing = 0.9
        env.core.setSettings(settings)
        env.core.save()
        env.core.beginCalibration()
        _ = try env.core.finishCalibration()
        env.core.beginCalibration()
        env.core.cancelCalibration()
        env.core.beginLidSweep()
        _ = env.core.finishLidSweep(imageSize: CGSize(width: 1920, height: 1080))
        env.core.resetCalibration()
        env.core.patchWriter.flush()
        _ = env.logText()
    }

    @Test func readOnlyEngineChangesNothingOnDisk() throws {
        let dir = try populatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("Logs/engine.log")
        let logBefore = try Data(contentsOf: log)
        let before = directoryState(dir, excluding: ["Logs/engine.log"])

        let env = try TemporaryEngine(directory: dir, readOnly: true, logMaxBytes: 100)
        #expect(env.core.summary?.accuracyDegrees == 1.5)  // the saved calibration is loaded
        try exercise(env)
        // A further engine on the same folder (a second self-test) sees the same state.
        let again = try TemporaryEngine(directory: dir, readOnly: true, logMaxBytes: 100)
        #expect(again.core.summary?.accuracyDegrees == 1.5)
        again.core.save()
        again.log.flush()

        #expect(directoryState(dir, excluding: ["Logs/engine.log"]) == before)
        // The log was only appended to (never rotated, although over its limit).
        let logAfter = try Data(contentsOf: log)
        #expect(logAfter.prefix(logBefore.count) == logBefore && logAfter.count > logBefore.count)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("Logs/engine.1.log").path))
    }

    /// The same exercise in a read-write engine does change the folder, so the test above checks real write paths.
    @Test func readWriteEngineDoesWriteWhereReadOnlyDoesNot() throws {
        let dir = try populatedDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = directoryState(dir, excluding: ["Logs/engine.log"])
        let env = try TemporaryEngine(directory: dir, logMaxBytes: 100)
        try exercise(env)
        let after = directoryState(dir, excluding: ["Logs/engine.log"])
        #expect(after != before)
        #expect(after["profile.json"] != before["profile.json"])
        #expect(after.keys.contains { $0.hasPrefix("sessions/calibration-") && $0.hasSuffix(".json") && before[$0] == nil })
        #expect(!after.keys.contains("sessions/calibration-20250101-000000-000.patches"))
        #expect(after.keys.filter { $0.hasPrefix("Logs/lid-sweep-") }.count == EngineCore.keptLidSweeps)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Logs/engine.1.log").path))
    }

    /// Unreadable and partly readable profiles are reported but not moved or copied aside.
    @Test(arguments: ["garbage", "partial"])
    func readOnlyEngineLeavesAnUnreadableProfileAlone(kind: String) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-ro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = kind == "garbage" ? Data("{ \"model\": tru".utf8) : Data("{\"model\": {\"primary\": \"nonsense\"}, \"cameraFOV\": {\"horizontalDegrees\": 61.5, \"source\": \"measured\"}}".utf8)
        try bytes.write(to: dir.appendingPathComponent("profile.json"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Logs"), withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent("Logs/engine.log"))
        let before = directoryState(dir, excluding: ["Logs/engine.log"])

        let env = try TemporaryEngine(directory: dir, readOnly: true)
        if kind == "garbage" { #expect(env.core.profileIssue == .unreadable(backupFileName: nil)) }
        else { #expect(env.core.profileIssue == .partiallyRead(fields: ["model"], backupFileName: nil)) }
        try? exercise(env)  // the refinement has no saved calibration to start from here
        env.core.beginCalibration()
        _ = try env.core.finishCalibration()
        env.core.save()
        env.core.patchWriter.flush()
        env.log.flush()
        #expect(directoryState(dir, excluding: ["Logs/engine.log"]) == before)
    }
}

// MARK: - Calibration files across runs

@Suite(.serialized) struct CalibrationFileTests {
    /// Cancel run A while it fits, start run B (patches on): A's fit returning must not delete B's patch folder,
    /// which no session file refers to yet.
    @Test func cancelledFitKeepsTheNewRunsPatches() throws {
        let env = try TemporaryEngine()
        defer { env.remove() }
        var settings = env.core.settings
        settings.keepCalibrationPatches = true
        env.core.setSettings(settings)
        env.core.beginCalibration()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        env.core.fitRun = { _, _, _ in entered.signal(); release.wait(); return fakeRunResult() }
        final class Outcome: @unchecked Sendable { var error: Error? }
        let outcome = Outcome()
        Thread.detachNewThread {
            do { _ = try env.core.finishCalibration() } catch { outcome.error = error }
            done.signal()
        }
        #expect(entered.wait(timeout: .now() + blockedFitGuardSeconds) == .success)
        env.core.cancelCalibration()
        env.core.beginCalibration()
        let directory = try #require(env.core.activePatchDirectory)
        let folder = env.core.sessionDirectory.appendingPathComponent(directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("jpeg".utf8).write(to: folder.appendingPathComponent("c-000000.jpg"))
        release.signal()
        #expect(done.wait(timeout: .now() + blockedFitGuardSeconds) == .success)
        #expect(outcome.error is CancellationError)
        env.core.patchWriter.flush()
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("c-000000.jpg").path))
        // Once B is cancelled too, its folder (referenced by nothing) goes.
        env.core.cancelCalibration()
        env.core.patchWriter.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// A refit whose session file cannot be written keeps the previous refit's file (and the base calibration's);
    /// the next successful refit then replaces it.
    @Test func failedRefitWriteKeepsThePreviousFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-refit-\(UUID().uuidString)")
        let baseFile = try writeCalibratedProfile(in: dir)
        let env = try TemporaryEngine(directory: dir)
        defer { env.remove() }
        let sessions = env.core.sessionDirectory
        let at: @Sendable (TimeInterval) -> Date = { Date(timeIntervalSince1970: 1_767_400_000 + $0) }
        env.core.now = { at(0) }
        try env.core.beginRefinement()
        _ = try env.core.refit()
        let first = sessions.appendingPathComponent(CalibrationSession.fileName(for: at(0)))
        #expect(FileManager.default.fileExists(atPath: first.path))

        // The next file's name is taken by a folder, so writing it fails (as on a full disk).
        let blocked = sessions.appendingPathComponent(CalibrationSession.fileName(for: at(60)))
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blocked.appendingPathComponent("keep"))
        env.core.now = { at(60) }
        _ = try env.core.refit()
        #expect(env.logText().contains("calibration session not saved"))
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: baseFile.path))

        try FileManager.default.removeItem(at: blocked)
        env.core.now = { at(120) }
        _ = try env.core.refit()
        #expect(FileManager.default.fileExists(atPath: sessions.appendingPathComponent(CalibrationSession.fileName(for: at(120))).path))
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: baseFile.path))
    }

    /// With the folder at its limit, three refits push out exactly one older session (for the one new file).
    @Test func refitsReplaceTheirFileWithoutExtraEvictions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-refit-\(UUID().uuidString)")
        let baseFile = try writeCalibratedProfile(in: dir)
        let sessions = baseFile.deletingLastPathComponent()
        let fillers = (0..<(EngineCore.keptSessions - 1)).map { String(format: "calibration-20250101-1200%02d.json", $0) }
        for name in fillers { try Data("{}".utf8).write(to: sessions.appendingPathComponent(name)) }
        let env = try TemporaryEngine(directory: dir)
        defer { env.remove() }
        try env.core.beginRefinement()
        for i in 0..<3 {
            env.core.now = { Date(timeIntervalSince1970: 1_767_400_000 + 60 * Double(i)) }
            _ = try env.core.refit()
        }
        let left = Set((try FileManager.default.contentsOfDirectory(atPath: sessions.path)).filter { $0.hasSuffix(".json") })
        #expect(left.count == EngineCore.keptSessions)
        #expect(left.contains(baseFile.lastPathComponent))
        #expect(left.contains(CalibrationSession.fileName(for: Date(timeIntervalSince1970: 1_767_400_120))))
        #expect(Set(fillers).subtracting(left) == [fillers[0]])
    }
}
