import CoreVideo
import Foundation
import SightlineCore
import SightlineKit
import SightlineVision
import simd

/// Everything the engine persists between launches.
struct EngineProfile: Codable {
    var model: GazeModel = .uncalibrated
    var summary: CalibrationSummary?
    var refiner: OnlineRefiner?
    var cameraFOV = CameraFOV(horizontalDegrees: EngineCore.assumedFOVDegrees, source: .assumed)
    var settings = EngineSettings()
    /// Fields that were present in the file but could not be decoded, with the reason (not saved).
    var unreadableFields: [(field: String, reason: String)] = []

    private enum CodingKeys: String, CodingKey { case model, summary, refiner, cameraFOV, settings }

    init() {}

    /// Missing keys keep their defaults, so a file from an older or newer version keeps its calibration. A field that
    /// is present but cannot be decoded is reset and listed in `unreadableFields`; a broken model also drops the
    /// summary and click corrections that belong to it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var failures: [(String, String)] = []
        func field<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? {
            do { return try c.decodeIfPresent(T.self, forKey: key) } catch {
                failures.append((key.stringValue, ProfileStore.describe(error)))
                return nil
            }
        }
        let defaults = EngineProfile()
        let model = field(GazeModel.self, .model)
        let modelBroken = failures.contains { $0.0 == CodingKeys.model.stringValue }
        self.model = model ?? defaults.model
        summary = field(CalibrationSummary.self, .summary)
        refiner = field(OnlineRefiner.self, .refiner)
        cameraFOV = field(CameraFOV.self, .cameraFOV) ?? defaults.cameraFOV
        settings = field(EngineSettings.self, .settings) ?? defaults.settings
        if modelBroken || model == nil {
            // A summary without its model would claim a calibration that is not there.
            if !modelBroken, summary != nil { failures.append((CodingKeys.model.stringValue, "missing")) }
            summary = nil
            refiner = nil
        }
        unreadableFields = failures
    }
}

/// The per-frame processing chain and all state it touches. Camera frames arrive on the capture
/// queue, IMU samples on the motion queue, lid readings on the sensor queue and API calls on the
/// main thread, so the mutable state lives behind one lock. The vision pipeline is the only slow
/// part and runs outside the lock (it is only ever used from the capture queue).
final class EngineCore: @unchecked Sendable {
    /// Horizontal field of view assumed for the 16:9 camera stream until a lid sweep measures it.
    static let assumedFOVDegrees = 68.0

    /// Geometry of the built-in display; follows display-mode changes (see `setScreen`).
    var screen: ScreenGeometry { locked { currentScreen } }
    private let pipeline: FacePipeline
    private let store: ProfileStore
    private let log: DiagnosticsLog
    private let lock = NSLock()
    /// False for a read-only store: then nothing is written or deleted on disk (profile, sessions, patches, lid-sweep
    /// files); only the log is appended to.
    private let persists: Bool

    // Guarded by `lock`.
    private var currentScreen: ScreenGeometry
    /// The display geometry when the calibration being collected started.
    private var calibrationScreen: ScreenGeometry?
    private var profile: EngineProfile
    private var fusion = HeadPoseFusion()
    private var filter: GazeFilter
    private var refiner: OnlineRefiner
    private var collector = CalibrationCollector()
    private var calibrating = false
    private var lidSolver: LidFOVSolver?
    private var lidSweepFaceVisible = false
    private var lidSweepHeadTurning = false
    private var lidSweepTurnRejected = 0
    private var lidSweepID = 0
    private var lidSweepCache: (id: Int, count: Int, analysis: LidFOVSolver.Analysis)?
    private var lidAngle: Double?
    private var lidMovingUntil: TimeInterval = -.infinity
    private var headphoneState: HeadphoneState = .unsupported
    private var headphoneDeviceConnected = false
    private var lastIMUTime: TimeInterval = -.infinity
    private var imuSamplesSinceReport = 0
    private var lastFrameTime: TimeInterval?
    private var fps = 0.0
    private var framesWithoutFace = 0
    private var lastRaw: (observation: FaceObservation, angles: GazeAngles)?
    private var lastGaze: GazeSample?
    private var frameCount = 0
    private var timingSums: [String: Double] = [:]
    private var lastTimingReport: TimeInterval = 0
    private var loadIssue: ProfileIssue?
    private var saveIssue: ProfileIssue?

    init(screen: ScreenGeometry, modelDirectory: URL, store: ProfileStore, log: DiagnosticsLog) throws {
        currentScreen = screen
        self.store = store
        self.log = log
        persists = !store.isReadOnly
        var options = FacePipeline.Options()
        options.keepLandmarks = true
        pipeline = try FacePipeline(modelDirectory: modelDirectory, options: options)
        let loaded = store.load()
        profile = loaded.profile ?? EngineProfile()
        loadIssue = loaded.issue
        if let message = loaded.logMessage { log.write(message) }
        var configuration = GazeFilter.Configuration()
        configuration.smoothing = Self.filterSmoothing(profile.settings.smoothing)
        filter = GazeFilter(screen: screen, configuration: configuration)
        refiner = profile.refiner ?? OnlineRefiner(screenSizeMM: screen.sizeMM)
        refiner.screenSizeMM = screen.sizeMM
        log.write("engine ready: screen \(screen.sizeMM.x)x\(screen.sizeMM.y) mm, camera at \(screen.cameraMM), FOV \(profile.cameraFOV.horizontalDegrees)° (\(profile.cameraFOV.source.rawValue)), calibrated: \(profile.summary != nil)")
    }

    /// The UI's 0…1 slider covers the useful part of the filter's range.
    private static func filterSmoothing(_ value: Double) -> Double { 0.25 + 0.6 * max(0, min(1, value)) }

    // MARK: State access

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var settings: EngineSettings { locked { profile.settings } }
    var summary: CalibrationSummary? { locked { profile.summary } }
    var cameraFOV: CameraFOV { locked { profile.cameraFOV } }

    func setSettings(_ settings: EngineSettings) {
        locked {
            profile.settings = settings
            filter.configuration.smoothing = Self.filterSmoothing(settings.smoothing)
            if !settings.useHeadphoneMotion { fusion = HeadPoseFusion() }
        }
        save()
    }

    /// A problem reading the profile at launch (kept for the session) or saving it (cleared by the next good save).
    var profileIssue: ProfileIssue? { locked { profileIssueLocked } }
    private var profileIssueLocked: ProfileIssue? { saveIssue ?? loadIssue }

    /// Saving failed this many times in a row before the UI is told (one failure may be a passing hiccup).
    static let saveFailuresBeforeNotice = 2

    /// The built-in display changed mode (resolution or arrangement). The calibration is stored in angles and screen
    /// millimetres, so it stays valid; only the millimetre-to-point mapping follows the new mode. A calibration or
    /// refinement being collected mixes the two modes, so it is stopped (finishing it reports the change).
    func setScreen(_ screen: ScreenGeometry) {
        let changed = locked { () -> Bool in
            guard screen != currentScreen else { return false }
            currentScreen = screen
            var configuration = filter.configuration
            configuration.smoothing = Self.filterSmoothing(profile.settings.smoothing)
            filter = GazeFilter(screen: screen, configuration: configuration)
            refiner.screenSizeMM = screen.sizeMM
            closeRefinementLocked()
            return true
        }
        if changed {
            log.write("display changed: \(screen.sizeMM.x)x\(screen.sizeMM.y) mm, \(screen.sizePoints.x)x\(screen.sizePoints.y) pt, camera at \(screen.cameraMM)")
        }
    }

    func save() {
        let snapshot = locked { () -> EngineProfile in
            profile.refiner = refiner
            return profile
        }
        let (failures, error, resolved) = store.save(snapshot)
        if let resolved {
            locked { loadIssue = resolved }
            log.write("unreadable profile set aside at last; saving to it normally again")
        }
        if let error {
            let reason = ProfileStore.describe(error)
            log.write("profile not saved (\(failures) in a row): \(reason)")
            if failures >= Self.saveFailuresBeforeNotice { locked { saveIssue = .notSaved(reason: reason) } }
        } else {
            let recovered = locked { () -> Bool in
                defer { saveIssue = nil }
                return saveIssue != nil
            }
            if recovered { log.write("profile saved again") }
        }
    }

    // MARK: Sensors

    func addIMU(rotationRate: Vec3, timestamp: TimeInterval) {
        locked {
            guard profile.settings.useHeadphoneMotion else { return }
            fusion.addIMU(rotationRate: rotationRate, timestamp: timestamp)
            lastIMUTime = timestamp
            imuSamplesSinceReport += 1
            imuArrivals.append(timestamp)
            if let first = imuArrivals.first, first < timestamp - 1.5 { imuArrivals.removeAll { $0 < timestamp - 1.5 } }
        }
    }

    func setHeadphoneDeviceConnected(_ connected: Bool) {
        locked { headphoneDeviceConnected = connected }
    }

    func setHeadphoneState(_ state: HeadphoneState) {
        let previous: HeadphoneState = locked {
            defer { headphoneState = state }
            return headphoneState
        }
        if previous != state { log.write("headphones: \(previous) -> \(state)") }
    }

    func setLid(angle: Double, isMoving: Bool, timestamp: TimeInterval) {
        locked {
            let first = lidAngle == nil
            let changed = lidAngle.map { abs($0 - angle) >= 1 } ?? false
            lidAngle = angle
            if !first, changed || isMoving {
                // The camera is rotating with the lid: head pose seen by the camera changes without
                // the head moving, and the appearance of the face shifts slightly.
                fusion.noteCameraMoved()
                if timestamp > lidMovingUntil { refiner.contextChanged(at: timestamp) }
                lidMovingUntil = timestamp + 1.5
            }
        }
    }

    func resetTracking() {
        pipeline.reset()
        locked {
            fusion = HeadPoseFusion()
            filter.reset()
            lastFrameTime = nil
            fps = 0
            lastRaw = nil
            lastGaze = nil
        }
    }

    // MARK: Per-frame processing (capture queue)

    func process(pixelBuffer: CVPixelBuffer, timestamp: TimeInterval) -> EngineSnapshot {
        let width = Double(CVPixelBufferGetWidth(pixelBuffer)), height = Double(CVPixelBufferGetHeight(pixelBuffer))
        let (fov, capturePatch) = locked {
            (profile.cameraFOV.horizontalDegrees, calibrating && patchRun != nil && profile.settings.keepCalibrationPatches)
        }
        if capturePatch != pipeline.capturePatch { pipeline.capturePatch = capturePatch }
        let intrinsics = CameraIntrinsics(width: width, height: height, horizontalFOVDegrees: fov)
        let observation = pipeline.process(pixelBuffer: pixelBuffer, timestamp: timestamp, intrinsics: intrinsics)
        let timings = pipeline.lastTimings
        let patch = capturePatch ? pipeline.lastPatch : nil
        let patchNormalization = patch?.normalizationRows
        var patchJob: (url: URL, patch: GazePatch)?

        let snapshot = locked { () -> EngineSnapshot in
            frameCount += 1
            if let last = lastFrameTime, timestamp > last {
                let instant = 1 / (timestamp - last)
                fps = fps == 0 ? instant : fps + 0.1 * (instant - fps)
            }
            lastFrameTime = timestamp
            for (stage, ms) in timings { timingSums[stage, default: 0] += ms }
            if timestamp - lastTimingReport > 30 {
                if lastTimingReport > 0, frameCount > 0 {
                    let parts = timingSums.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.1f", $0.value / Double(frameCount)))" }
                    log.write("\(String(format: "%.1f", fps)) fps, \(Int(width))x\(Int(height)), ms/frame: \(parts.joined(separator: ", ")), fusion aligned: \(fusion.isAligned), IMU \(String(format: "%.0f", Double(imuSamplesSinceReport) / (timestamp - lastTimingReport))) Hz (\(fusion.imuResets) gap resets), filter noise \(String(format: "%.2f", filter.noiseDegrees))°")
                }
                lastTimingReport = timestamp
                imuSamplesSinceReport = 0
                frameCount = 0
                timingSums = [:]
            }

            var snapshot = EngineSnapshot()
            snapshot.fps = fps
            snapshot.lidAngle = lidAngle
            snapshot.calibration = profile.summary
            snapshot.profileIssue = profileIssueLocked
            snapshot.headphones = currentHeadphoneState(at: timestamp)

            guard var obs = observation else {
                framesWithoutFace += 1
                lidSweepFaceVisible = false
                if framesWithoutFace > 15 { filter.reset(); lastGaze = nil }
                snapshot.status = .searching
                snapshot.headphoneDiagnostics = currentHeadphoneDiagnostics(at: timestamp, faceVisible: false)
                snapshot.latencyMs = (ProcessInfo.processInfo.systemUptime - timestamp) * 1000
                return snapshot
            }
            framesWithoutFace = 0

            let visionRotation = obs.headRotation
            if profile.settings.useHeadphoneMotion {
                obs.headRotation = fusion.addVision(rotation: obs.headRotation, timestamp: timestamp)
            } else {
                _ = fusion.addVision(rotation: obs.headRotation, timestamp: timestamp)
            }

            refiner.advance(to: timestamp)
            let raw = profile.model.predictAngles(obs)
            let rawMM = currentScreen.intersect(origin: obs.headPosition, direction: raw.vector)
            let angles = refiner.apply(raw, at: rawMM)
            let pointMM = currentScreen.intersect(origin: obs.headPosition, direction: angles.vector)
            lastRaw = (obs, raw)

            let confidence = Self.confidence(for: obs)
            let gaze = filter.update(timestamp: timestamp, rawMM: pointMM, eyesClosed: obs.eyesClosed,
                                     confidence: confidence, viewingDistanceMM: obs.headPosition.z)
            lastGaze = gaze

            let headSpeed = fusion.angularSpeed * 180 / .pi
            snapshot.headphoneDiagnostics = currentHeadphoneDiagnostics(at: timestamp, faceVisible: true)
            if calibrating {
                // Vision-only head speed is noisier than the gyro's, so it gets a looser threshold.
                let headStill = fusion.hasIMU ? fusion.isHeadStill : headSpeed < 25
                var patchFile: String?
                if patchNormalization != nil, let run = patchRun {
                    patchFile = run.prefix + String(format: "%06d.", run.count) + patchWriter.format.fileExtension
                }
                let recorded = collector.offer(obs, visionRotation: visionRotation, angles: raw, headSpeed: headSpeed,
                                               headStill: headStill, lidAngle: lidAngle,
                                               patch: patchFile.map { ($0, patchNormalization ?? []) })
                if recorded, let patchFile, let patch, let run = patchRun {
                    patchRun?.count += 1
                    patchJob = (sessionDirectory.appendingPathComponent(run.directory).appendingPathComponent(patchFile), patch)
                }
            }
            if lidSolver != nil, let lidAngle {
                lidSweepFaceVisible = true
                // Only a clearly turning head (gyro, which sees the head and not the lid) is left out; small motions
                // while the user reaches for the screen are handled by the solver's robust fit. Rejected frames
                // still feed the lid-angle timeline.
                let turning = fusion.hasIMU && fusion.angularSpeed > Self.lidSweepHeadTurnRate
                lidSweepHeadTurning = turning
                if turning { lidSweepTurnRejected += 1 }
                let eyeRow = intrinsics.project(obs.headPosition).y
                lidSolver?.add(lidAngleDegrees: lidAngle, eyeImageY: eyeRow, irisDiameterPx: obs.irisDiameterPx,
                               timestamp: timestamp, usable: !obs.eyesClosed && !turning)
            }

            snapshot.status = obs.eyesClosed ? .eyesClosed : .tracking
            snapshot.gaze = gaze
            snapshot.faceBox = CGRect(x: obs.faceBox.x, y: obs.faceBox.y, width: obs.faceBox.z, height: obs.faceBox.w)
            snapshot.distanceMM = obs.headPosition.z
            snapshot.headYawPitchRoll = obs.headYawPitchRoll * (180 / .pi)
            snapshot.brightness = obs.meanLuma
            if obs.landmarks.count >= 478 {
                func normalised(_ i: Int) -> CGPoint {
                    CGPoint(x: Double(obs.landmarks[i].x) / width, y: Double(obs.landmarks[i].y) / height)
                }
                // MediaPipe iris centres: 473 = user's left eye, 468 = user's right eye.
                snapshot.irisCenters = [normalised(473), normalised(468)]
                if profile.settings.publishLandmarks {
                    snapshot.landmarks = obs.landmarks.indices.map(normalised)
                }
            }
            snapshot.warnings = warnings(for: obs, timestamp: timestamp)
            snapshot.latencyMs = (ProcessInfo.processInfo.systemUptime - timestamp) * 1000
            return snapshot
        }
        // Encoding and file I/O happen on the writer's queue.
        if let patchJob { patchWriter.write(patchJob.patch, to: patchJob.url) }
        return snapshot
    }

    private static func confidence(for obs: FaceObservation) -> Double {
        let ypr = obs.headYawPitchRoll * (180 / .pi)
        // Accuracy falls off as the head turns away and as the eyelids close.
        let turn = max(0, 1 - max(0, max(abs(ypr.x) - 20, abs(ypr.y) - 15)) / 25)
        let openness = min(1, max(0, ((obs.opennessLeft + obs.opennessRight) / 2 - 0.1) / 0.12))
        return max(0, min(1, obs.confidence * turn * (0.4 + 0.6 * openness)))
    }

    private func warnings(for obs: FaceObservation, timestamp: TimeInterval) -> Set<TrackingWarning> {
        var result: Set<TrackingWarning> = []
        if obs.meanLuma < 0.22 { result.insert(.lowLight) }
        if obs.headPosition.z < 380 { result.insert(.tooClose) }
        if obs.headPosition.z > 820 { result.insert(.tooFar) }
        let centerX = obs.faceBox.x + obs.faceBox.z / 2, centerY = obs.faceBox.y + obs.faceBox.w / 2
        if abs(centerX - 0.5) > 0.27 || abs(centerY - 0.5) > 0.3 { result.insert(.offCenter) }
        let ypr = obs.headYawPitchRoll * (180 / .pi)
        if abs(ypr.x) > 30 || abs(ypr.y) > 25 { result.insert(.headTurned) }
        if let calibrated = profile.summary?.lidAngle, let lidAngle, abs(calibrated - lidAngle) >= 5 { result.insert(.lidMoved) }
        return result
    }

    /// Arrival times of recent IMU samples (last ~1.5 s), for the live sample rate. Guarded by `lock`.
    private var imuArrivals: [TimeInterval] = []

    /// Live AirPods stream detail for the snapshot; nil when the setting is off or the motion API is missing.
    /// `faceVisible`: this frame went through the fusion, so the camera speed and the gyro window refer to it.
    private func currentHeadphoneDiagnostics(at timestamp: TimeInterval, faceVisible: Bool) -> HeadphoneDiagnostics? {
        guard profile.settings.useHeadphoneMotion, headphoneState != .unsupported else { return nil }
        let hasSample = lastIMUTime.isFinite
        let end = hasSample ? max(timestamp, lastIMUTime) : timestamp
        let rate = Double(imuArrivals.reduce(0) { $0 + ($1 > end - 1 ? 1 : 0) })
        // Gyro over the same ~0.2 s as the camera speed when a face was seen; otherwise up to the newest sample.
        let gyroEnd = faceVisible ? timestamp : (fusion.lastIMUVisionTime ?? timestamp)
        let gyro = fusion.gyroSpeed(endingAt: gyroEnd) ?? 0
        let camera = faceVisible ? (fusion.visionSpeed ?? 0) : 0
        var diagnostics = HeadphoneDiagnostics(sampleRateHz: rate, secondsSinceLastSample: hasSample ? max(0, timestamp - lastIMUTime) : nil,
                                               gyroSpeedDegPerSec: gyro * 180 / .pi, cameraSpeedDegPerSec: camera * 180 / .pi,
                                               aligned: fusion.isAligned, lagMs: fusion.isAligned ? -fusion.imuTimeOffset * 1000 : nil)
        diagnostics.deviceConnected = headphoneDeviceConnected
        return diagnostics
    }

    private func currentHeadphoneState(at timestamp: TimeInterval) -> HeadphoneState {
        guard profile.settings.useHeadphoneMotion else { return headphoneState == .unsupported ? .unsupported : .disconnected }
        if case .connected = headphoneState {
            guard timestamp - lastIMUTime < 1 else { return .disconnected }
            return .connected(fused: fusion.isAligned)
        }
        return headphoneState
    }

    // MARK: Calibration

    func beginCalibration() {
        let stamp = Self.patchStamp()
        locked {
            refinement = nil
            calibrationEpoch += 1
            calibrationScreen = currentScreen
            collector.reset()
            calibrating = true
            patchRun = profile.settings.keepCalibrationPatches && persists
                ? PatchRun(directory: "calibration-\(stamp)\(CalibrationSession.patchDirectorySuffix)", prefix: "c-") : nil
        }
    }

    func setCalibrationTarget(_ target: CalibrationTarget?, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        locked { collector.setTarget(target, at: time) }
    }

    func calibrationProgress(for id: Int) -> Double { locked { collector.progress(for: id) } }
    func headSweepGuidance(for id: Int) -> HeadSweepGuidance? { locked { collector.headSweepGuidance(for: id) } }

    func cancelCalibration() {
        let hadPatches = locked { () -> Bool in
            refinement = nil
            calibrating = false
            collector.reset()
            // A fit still running (Esc during "fitting") must not apply.
            calibrationEpoch += 1
            defer { patchRun = nil }
            return patchRun != nil
        }
        // Its patch directory is referenced by no session.
        if hadPatches { prunePatchDirectories() }
    }

    func resetCalibration() {
        locked {
            calibrationClearedLocked()
            profile.model = .uncalibrated
            profile.summary = nil
            refiner.reset()
            filter.reset()
        }
        log.write("calibration reset")
        save()
    }

    /// Fits and stores the personal model. Runs on a background thread. Throws `CancellationError` when the
    /// calibration was cancelled (or cleared) while fitting: nothing is applied or saved then.
    func finishCalibration() throws -> CalibrationSummary {
        let (collected, captured, fit, epoch, screenChanged) = locked { () -> ([CollectedSample], CalibrationSession, @Sendable ([CalibrationRunSample], GazeModel, ScreenGeometry) throws -> CalibrationRunResult, Int, Bool) in
            let screenChanged = calibrationScreen.map { $0 != currentScreen } ?? false
            calibrationScreen = nil
            calibrating = false
            refinement = nil
            var session = CalibrationSession(
                date: Date(), screen: currentScreen, cameraFOVDegrees: profile.cameraFOV.horizontalDegrees,
                cameraFOVSource: profile.cameraFOV.source.rawValue, lidAngle: lidAngle,
                headphoneFusion: .init(enabled: profile.settings.useHeadphoneMotion, active: fusion.hasIMU, aligned: fusion.isAligned),
                previousModel: profile.model, targets: collector.shownTargets, frames: collector.frames)
            if let run = patchRun, run.count > 0 {
                session.patchDirectory = run.directory
                // Referenced by no session file until this run's session is written: other runs' pruning keeps it.
                unsavedPatchDirectories[run.directory, default: 0] += 1
            }
            patchRun = nil
            return (collector.samples, session, fitRun, calibrationEpoch, screenChanged)
        }
        // Whatever happens below, the session (if any) has been written or dropped by then: patch directories no
        // session refers to go (this run's when it was discarded; never one being collected or still fitting).
        defer {
            if let directory = captured.patchDirectory {
                locked {
                    unsavedPatchDirectories[directory, default: 1] -= 1
                    if unsavedPatchDirectories[directory] == 0 { unsavedPatchDirectories[directory] = nil }
                }
            }
            prunePatchDirectories()
        }
        if screenChanged {
            log.write("calibration discarded: the display changed while it was collected")
            throw CalibrationError.poorQuality("The display changed during calibration, so the dots no longer match the screen. Please calibrate again.")
        }
        var session = captured
        let runSamples = collected.map {
            CalibrationRunSample(observation: $0.observation, targetPoint: $0.targetPoint, targetID: $0.targetID, kind: CalibrationDotKind($0.kind))
        }
        let result: CalibrationRunResult
        do {
            result = try fit(runSamples, session.previousModel, session.screen)
        } catch CalibrationRunError.rejected(let detail) {
            log.write("calibration rejected: \(detail)")
            session.outcome = .init(detail: detail, error: "rejected")
            writeSession(session)
            throw CalibrationError.poorQuality("The eye data did not line up with the dots. Check that your face is evenly lit and fully in view, then try again.")
        } catch {
            session.outcome = .init(error: "notEnoughData")
            writeSession(session)
            throw CalibrationError.notEnoughData
        }

        let summary = Self.summary(of: result, lidAngle: session.lidAngle)
        session.outcome = .init(accuracyDegrees: result.accuracyDegrees, accuracyMM: result.accuracyMM,
                                precisionDegrees: result.precisionDegrees, detail: result.detail)
        session.resultModel = result.model
        let produced = session
        let applied = locked { () -> Bool in
            guard calibrationEpoch == epoch else { return false }
            profile.model = result.model
            profile.summary = summary
            refiner.reset()
            filter.reset()
            collector.reset()
            calibrationEpoch += 1
            // A verify-only run keeps the model, so the session it came from stays the one to refine.
            if result.fitTargetCount > 0 { refinableSession = produced; refinableSessionFile = nil }
            return true
        }
        guard applied else {
            log.write("calibration cancelled while fitting; result discarded, previous model kept")
            // Its patch directory is referenced by no session and goes (see the defer above); a run started since is kept.
            throw CancellationError()
        }
        log.write("calibration: \(String(format: "%.2f", result.accuracyDegrees))° / \(String(format: "%.1f", result.accuracyMM)) mm, precision \(String(format: "%.2f", result.precisionDegrees))°, \(result.fitTargetCount) fit targets, \(result.sampleCount) frames; \(result.detail)")
        save()
        let written = writeSession(session)
        if result.fitTargetCount > 0, let written {
            locked { if refinableSession?.resultModel == produced.resultModel { refinableSessionFile = written } }
        }
        return summary
    }

    private static func summary(of result: CalibrationRunResult, lidAngle: Double?) -> CalibrationSummary {
        let results = result.validation.map {
            CalibrationTargetResult(target: CGPoint(x: $0.target.x, y: $0.target.y), prediction: CGPoint(x: $0.prediction.x, y: $0.prediction.y),
                                    errorDegrees: $0.errorDegrees, errorMM: $0.errorMM)
        }
        return CalibrationSummary(date: Date(), accuracyDegrees: result.accuracyDegrees, accuracyMM: result.accuracyMM,
                                  precisionDegrees: result.precisionDegrees, fitTargetCount: result.fitTargetCount,
                                  sampleCount: result.sampleCount, validation: results, lidAngle: lidAngle,
                                  distanceMM: result.distanceMM)
    }

    // MARK: Interactive refinement

    /// A refinement in progress. The points added on top of `base` are gathered by `collector` (with `calibrating`
    /// on, as in a calibration); their ids are the UI's, remapped from `firstAddedID` on when fitted and saved.
    private struct Refinement {
        var id: Int
        /// The session the model at the start came from (the original calibration, possibly already refined).
        var base: CalibrationSession
        var baseModel: GazeModel
        var baseSummary: CalibrationSummary
        var firstAddedID: Int
        /// The display geometry the refinement runs on (`base` is described on it).
        var screen: ScreenGeometry
        /// Where this refinement's gaze patches go: the base's patch directory, or a new one when it has none.
        var patchDirectory: String
    }

    // Guarded by `lock`.
    private var refinement: Refinement?
    private var refinementCounter = 0
    /// Bumped whenever the calibration is replaced or cleared, so a refit finishing afterwards is discarded.
    private var calibrationEpoch = 0
    /// The raw session the current model was fitted from, when known (valid while its `resultModel` is the live model):
    /// kept from this run's last fit or found in `sessions/`.
    private var refinableSession: CalibrationSession?
    /// The file `refinableSession` was saved to or found in, when known: pruning never deletes it.
    private var refinableSessionFile: URL?
    /// The calibration for which `sessions/` was searched (or is being searched), so polling stays cheap.
    private var refinableSearched: CalibrationSummary?
    /// The fit, replaceable by tests (set before use).
    var fitRun: @Sendable ([CalibrationRunSample], GazeModel, ScreenGeometry) throws -> CalibrationRunResult = {
        try CalibrationRun.run(samples: $0, currentModel: $1, screen: $2)
    }

    /// Closes a refinement and stops collection. Call under the lock.
    private func closeRefinementLocked() {
        guard refinement != nil else { return }
        refinement = nil
        calibrating = false
        collector.reset()
        patchRun = nil
    }

    /// The calibration is about to be cleared or replaced: nothing in flight may apply to it. Call under the lock.
    private func calibrationClearedLocked() {
        closeRefinementLocked()
        calibrationEpoch += 1
    }

    var canRefineCalibration: Bool {
        enum Answer { case known(Bool), search(CalibrationSummary, GazeModel) }
        let answer: Answer = locked {
            guard let summary = profile.summary else { return .known(false) }
            if refinement != nil || refinableSession?.resultModel == profile.model { return .known(true) }
            if refinableSearched == summary { return .known(false) }
            refinableSearched = summary
            return .search(summary, profile.model)
        }
        switch answer {
        case .known(let value): return value
        case .search(let summary, let model):
            // Reading session files can take a moment: search in the background and answer on a later poll.
            DispatchQueue.global(qos: .utility).async { [self] in _ = searchRefinableSession(summary: summary, model: model) }
            return false
        }
    }

    /// Finds the saved session behind the current model and keeps it in memory. Call outside the lock.
    private func searchRefinableSession(summary: CalibrationSummary, model: GazeModel) -> Bool {
        guard let found = Self.findRefinableSession(in: sessionDirectory, summary: summary, model: model) else { return false }
        return locked {
            guard profile.model == model else { return false }
            if refinableSession?.resultModel != model {
                refinableSession = found.session
                refinableSessionFile = found.url
            }
            return true
        }
    }

    /// The newest session in `directory` that produced `model` and has fit frames. Sessions written before the model
    /// was recorded match on accuracy and kept-frame count instead.
    private static func findRefinableSession(in directory: URL, summary: CalibrationSummary, model: GazeModel) -> (session: CalibrationSession, url: URL)? {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix("calibration-") && $0.hasSuffix(".json") }.sorted(by: >)
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard let header = try? CalibrationSession.Header.load(url), let outcome = header.outcome, outcome.error == nil else { continue }
            let legacy = header.resultModel == nil
            if legacy {
                guard let accuracy = outcome.accuracyDegrees, abs(accuracy - summary.accuracyDegrees) < 1e-9 else { continue }
            } else if header.resultModel != model {
                continue
            }
            guard var session = try? CalibrationSession.load(url), session.hasFitFrames else { continue }
            if legacy {
                guard session.frames.filter(\.kept).count == summary.sampleCount else { continue }
                session.resultModel = model
            }
            return (session, url)
        }
        return nil
    }

    func beginRefinement() throws {
        let pending = locked { () -> (CalibrationSummary, GazeModel)? in
            guard let summary = profile.summary, refinableSession?.resultModel != profile.model else { return nil }
            return (summary, profile.model)
        }
        if let (summary, model) = pending { _ = searchRefinableSession(summary: summary, model: model) }
        let stamp = Self.patchStamp()
        let started = try locked { () -> Refinement in
            guard let summary = profile.summary, let base = refinableSession, base.resultModel == profile.model else {
                throw RefinementError.nothingToRefine
            }
            let maxID = max(base.targets.map(\.id).max() ?? -1, base.frames.map(\.targetID).max() ?? -1)
            refinementCounter += 1
            let r = Refinement(id: refinementCounter, base: base.described(on: currentScreen), baseModel: profile.model, baseSummary: summary,
                               firstAddedID: maxID + 1, screen: currentScreen, patchDirectory: base.patchDirectory ?? "calibration-\(stamp)\(CalibrationSession.patchDirectorySuffix)")
            refinement = r
            collector.reset()
            calibrating = true
            patchRun = profile.settings.keepCalibrationPatches && persists ? PatchRun(directory: r.patchDirectory, prefix: "r\(stamp)-") : nil
            return r
        }
        locked { refinementSessionFile = nil }
        log.write("refinement started: \(started.base.targets.count) targets, \(started.base.frames.filter(\.kept).count) kept frames, accuracy \(String(format: "%.2f", started.baseSummary.accuracyDegrees))°")
    }

    func endRefinement() {
        let ended = locked { () -> Bool in
            defer { closeRefinementLocked() }
            return refinement != nil
        }
        if ended { log.write("refinement ended") }
    }

    func refit() throws -> RefinementResult { try refit(undo: false) }
    func undoLastRefinementPoint() throws -> RefinementResult { try refit(undo: true) }

    /// Fits base + added points (after dropping the newest one when `undo`) and applies the result. Runs on a
    /// background thread; the fit itself runs outside the lock so camera frames keep flowing.
    private func refit(undo: Bool) throws -> RefinementResult {
        let taken = try locked { () -> (r: Refinement, targets: [CalibrationSession.Target], frames: [CalibrationSession.Frame],
                                        model: GazeModel, summary: CalibrationSummary, epoch: Int, fit: @Sendable ([CalibrationRunSample], GazeModel, ScreenGeometry) throws -> CalibrationRunResult)? in
            guard let r = refinement, let summary = profile.summary else { throw RefinementError.nothingToRefine }
            if undo {
                guard let last = collector.shownTargets.last else { return nil }
                collector.removeTarget(last.id)
            }
            return (r, collector.shownTargets, collector.frames, profile.model, summary, calibrationEpoch, fitRun)
        }
        guard let taken else {
            // Nothing to undo.
            let summary = try locked { () -> CalibrationSummary in
                guard let summary = profile.summary else { throw RefinementError.nothingToRefine }
                return summary
            }
            return RefinementResult(summary: summary, addedPointCount: 0, lastPointErrorBeforeDegrees: nil, lastPointErrorAfterDegrees: nil)
        }
        let r = taken.r

        // Base + added points as one session, ids of the added ones moved past the base's.
        let remap = Dictionary(uniqueKeysWithValues: taken.targets.enumerated().map { ($0.element.id, r.firstAddedID + $0.offset) })
        var combined = r.base
        combined.date = now()
        combined.outcome = nil
        combined.resultModel = nil
        let added = taken.targets.map { t -> CalibrationSession.Target in
            var t = t
            t.id = remap[t.id]!
            t.order += r.base.targets.count
            return t
        }
        combined.targets += added
        combined.frames += taken.frames.compactMap { f in
            guard let id = remap[f.targetID] else { return nil }
            var f = f
            f.targetID = id
            return f
        }
        combined.refinedTargetIDs = (r.base.refinedTargetIDs ?? []) + added.map(\.id)
        if combined.patchDirectory == nil, combined.frames.contains(where: { $0.patchFile != nil }) {
            combined.patchDirectory = r.patchDirectory
        }

        // Error at the newest point that has kept frames, under a given model.
        let lastPoint = added.last(where: { t in combined.frames.contains { $0.targetID == t.id && $0.kept } })
        let lastFrames = lastPoint.map { t in combined.frames.filter { $0.targetID == t.id && $0.kept } } ?? []
        func error(_ model: GazeModel) -> Double? {
            guard !lastFrames.isEmpty else { return nil }
            let total = lastFrames.reduce(0.0) { sum, f in
                let actual = r.screen.angles(from: f.observation.headPosition, toScreenMM: r.screen.mm(fromPoints: f.targetPoint))
                return sum + model.predictAngles(f.observation).angle(to: actual)
            }
            return total / Double(lastFrames.count) * 180 / .pi
        }
        let before = error(taken.model)

        let model: GazeModel, summary: CalibrationSummary, detail: String
        if added.isEmpty {
            // Every added point undone: back to the calibration the refinement started from.
            model = r.baseModel
            summary = r.baseSummary
            detail = "no points added"
            combined = r.base
            combined.date = now()
        } else {
            let result: CalibrationRunResult
            do {
                result = try taken.fit(combined.samples(), combined.previousModel, r.screen)
            } catch {
                // The previous model stays live; the point that broke the fit goes (an undo already removed one).
                if !undo, let offending = taken.targets.last {
                    locked { if refinement?.id == r.id { collector.removeTarget(offending.id) } }
                }
                let reason: String
                if case CalibrationRunError.rejected(let d) = error { reason = "rejected: \(d)" } else { reason = "\(error)" }
                log.write("refinement fit failed (\(reason)); \(undo ? "undo" : "last point") removed, previous model kept")
                if case CalibrationRunError.rejected = error {
                    throw CalibrationError.poorQuality("That point did not fit with the rest of the calibration, so it was left out. Look straight at the dot and try again.")
                }
                throw CalibrationError.notEnoughData
            }
            model = result.model
            summary = Self.summary(of: result, lidAngle: r.base.lidAngle ?? r.baseSummary.lidAngle)
            detail = result.detail
            combined.outcome = .init(accuracyDegrees: result.accuracyDegrees, accuracyMM: result.accuracyMM,
                                     precisionDegrees: result.precisionDegrees, detail: result.detail)
            combined.resultModel = result.model
        }
        let after = error(model)

        let produced = combined
        let applied = locked { () -> Bool in
            guard calibrationEpoch == taken.epoch else { return false }
            profile.model = model
            profile.summary = summary
            // The click refiner's corrections were learned against the old model.
            refiner.reset()
            filter.reset()
            refinableSession = produced
            return true
        }
        guard applied else { throw RefinementError.nothingToRefine }
        save()
        // Each refit saves the whole session again. Replace this refinement's previous file instead of
        // adding one per point, or a long refinement would push every earlier calibration out of the
        // keep-newest-20 folder. The new file is written first and the superseded one deleted only once it is
        // there, so a failed write keeps it; the superseded file does not count against the limit either, so
        // writing the new one never evicts an older session to make room for a file that is about to go.
        let previous = locked { refinementSessionFile }
        let written = writeSession(produced, replacing: previous)
        locked {
            if let written {
                refinementSessionFile = written
                if refinableSession?.resultModel == produced.resultModel { refinableSessionFile = written }
            }
        }
        func f(_ x: Double?) -> String { x.map { String(format: "%.2f", $0) } ?? "-" }
        log.write("refinement \(undo ? "undo" : "refit"): \(added.count) points added (\(added.reduce(0) { n, t in n + produced.frames.filter { $0.targetID == t.id && $0.kept }.count }) kept frames), last point \(f(before))° -> \(f(after))°, validation accuracy \(f(summary.accuracyDegrees))° (was \(f(taken.summary.accuracyDegrees))°); \(detail)")
        return RefinementResult(summary: summary, addedPointCount: added.count,
                                lastPointErrorBeforeDegrees: before, lastPointErrorAfterDegrees: after)
    }


    /// Where raw calibration sessions are kept, next to the profile.
    var sessionDirectory: URL { store.url.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true) }

    /// Saves the raw calibration for offline analysis (`sightline-bench session`). Call outside the lock; a failure
    /// is logged and never fails the calibration.
    /// The file written by the latest refit of the refinement in progress (nil for a new refinement).
    private var refinementSessionFile: URL?

    /// Gaze patches of the calibration or refinement being collected, when kept. Guarded by `lock`.
    private struct PatchRun {
        /// Directory name inside `sessionDirectory`.
        var directory: String
        /// File-name prefix, unique per run (refinements add to their base's directory).
        var prefix: String
        var count = 0
    }
    private var patchRun: PatchRun?
    /// Patch directories of finished runs whose session file is not written yet (fit still running), with a count of
    /// such runs. Guarded by `lock`.
    private var unsavedPatchDirectories: [String: Int] = [:]
    /// Encodes and writes patches off the capture thread; replaceable by tests (set before use).
    var patchWriter = PatchWriter()
    /// Clock for the dates of refined sessions (and so their file names); replaceable by tests (set before use).
    var now: @Sendable () -> Date = { Date() }

    /// The patch directory of the calibration or refinement being collected, if patches are kept.
    var activePatchDirectory: String? { locked { patchRun?.directory } }

    /// Drops patch directories no session needs. The directories in use (the run being collected, and runs whose
    /// session is not written yet) are read on the writer's queue when the prune runs, so a run started after this
    /// call is protected too. Never in a read-only engine.
    private func prunePatchDirectories() {
        guard persists else { return }
        patchWriter.prune(sessionDirectory) { [weak self] in
            guard let self else { return [] }
            return self.locked { Set([self.patchRun?.directory].compactMap { $0 }).union(self.unsavedPatchDirectories.keys) }
        }
    }

    /// Sortable, millisecond-resolution time stamp for patch directory and file names.
    private static func patchStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter.string(from: Date())
    }

    /// Session files kept in `sessions/` (plus the one behind the live model, when older).
    static let keptSessions = 20
    /// `lid-sweep-*.csv` files kept next to the log.
    static let keptLidSweeps = 10

    /// Writes `session` to `sessions/`, keeping the newest `keptSessions`. `replacing`: a file this one supersedes; it
    /// is deleted only after the new file is written, and is not counted against the limit. Nothing is written in a
    /// read-only engine.
    @discardableResult
    private func writeSession(_ session: CalibrationSession, replacing: URL? = nil) -> URL? {
        guard persists, !session.frames.isEmpty else { return nil }
        // After the write (and any session files it pushes out), drop patch directories no session needs.
        defer { prunePatchDirectories() }
        // The session the live model was fitted from is what "Refine calibration" starts from: never prune it, however
        // many accuracy checks and rejected runs come after it.
        let (liveModel, liveFile) = locked { () -> (GazeModel, String?) in
            let known = refinableSession?.resultModel == profile.model ? refinableSessionFile?.lastPathComponent : nil
            return (profile.model, known)
        }
        do {
            let url = try session.write(to: sessionDirectory, keep: Self.keptSessions, protecting: Set([liveFile].compactMap { $0 }),
                                        protectingModel: liveModel == .uncalibrated ? nil : liveModel,
                                        replacing: replacing?.lastPathComponent)
            log.write("calibration session saved: \(url.path) (\(session.frames.count) frames, \(session.frames.filter(\.kept).count) kept)")
            return url
        } catch {
            log.write("calibration session not saved: \(error.localizedDescription)")
            return nil
        }
    }

    /// A click (or any other evidence) that the user is looking at `point` right now.
    func addRefinementPoint(_ point: Vec2) {
        let now = ProcessInfo.processInfo.systemUptime
        locked {
            guard profile.settings.clickRefinement, !calibrating, lidSolver == nil else { return }
            guard let lastRaw, now - lastRaw.observation.timestamp < 0.3, !lastRaw.observation.eyesClosed else { return }
            let mm = currentScreen.mm(fromPoints: point)
            let actual = currentScreen.angles(from: lastRaw.observation.headPosition, toScreenMM: mm)
            _ = refiner.addEvidence(predicted: lastRaw.angles, actual: actual, at: mm, timestamp: now)
        }
    }

    // MARK: Lid sweep (camera field of view)

    /// Gyro head speed above which lid-sweep frames are left out, rad/s (~30°/s: clearly turning, not just reaching).
    static let lidSweepHeadTurnRate = 0.5

    func beginLidSweep() {
        locked {
            lidSolver = LidFOVSolver(screen: currentScreen)
            lidSweepFaceVisible = false
            lidSweepHeadTurning = false
            lidSweepTurnRejected = 0
            lidSweepID += 1
            lidSweepCache = nil
        }
    }

    func cancelLidSweep(imageSize: CGSize) {
        let taken = locked { () -> (LidFOVSolver, Int)? in
            defer { lidSolver = nil }
            return lidSolver.map { ($0, lidSweepTurnRejected) }
        }
        guard let (solver, turnRejected) = taken, solver.samples.count >= 20 else { return }
        reportLidSweep("cancelled", solver: solver, analysis: Self.analyse(solver, imageSize), turnRejected: turnRejected, imageSize: imageSize)
    }

    private static func analyse(_ solver: LidFOVSolver, _ imageSize: CGSize) -> LidFOVSolver.Analysis? {
        guard imageSize.height > 0 else { return nil }
        return solver.analyse(imageHeight: imageSize.height, cy: imageSize.height / 2, imageWidth: imageSize.width)
    }

    func lidSweepStatus(imageSize: CGSize) -> LidSweepStatus? {
        // The fit runs outside the lock on a copy, and only when enough new frames arrived.
        let state = locked { () -> (solver: LidFOVSolver, id: Int, cached: LidFOVSolver.Analysis?, face: Bool, turning: Bool, lid: Double?)? in
            guard let solver = lidSolver else { return nil }
            let cached = lidSweepCache.flatMap { $0.id == lidSweepID && solver.samples.count - $0.count < 15 ? $0.analysis : nil }
            return (solver, lidSweepID, cached, lidSweepFaceVisible, lidSweepHeadTurning, lidAngle)
        }
        guard let state else { return nil }
        let solver = state.solver
        let analysis = state.cached ?? Self.analyse(solver, imageSize)
        if state.cached == nil, let analysis {
            locked { if lidSweepID == state.id { lidSweepCache = (state.id, solver.samples.count, analysis) } }
        }
        let sufficient = analysis?.solution != nil
        var issue: LidSweepIssue?
        if !sufficient {
            if !state.face { issue = .faceNotVisible }
            else if state.turning { issue = .headMoved }
            else {
                switch analysis?.failure {
                case .notEnoughSamples?, .needsMoreTilt?:
                    issue = solver.angleSpanDegrees < solver.minAngleSpanDegrees ? .needsMoreTilt : .needsMorePasses
                case .needsMorePasses?: issue = .needsMorePasses
                case .headMoved?: issue = .headMoved
                case .readingUnstable?, nil: issue = .readingUnstable
                }
            }
        }
        let estimate = analysis?.estimate.flatMap { solver.plausibleHorizontalFOV.contains($0.horizontalFOVDegrees) ? $0 : nil }
        return LidSweepStatus(lidAngle: state.lid, angleSpan: solver.angleSpanDegrees, requiredSpan: solver.minAngleSpanDegrees,
                              sampleCount: solver.usableSampleCount, faceVisible: state.face, headSteady: !state.turning,
                              isSufficient: sufficient, issue: issue, passCount: analysis?.passCount ?? 0,
                              requiredPasses: solver.minPasses, rejectedCount: solver.samples.count - solver.usableSampleCount,
                              estimateDegrees: estimate?.horizontalFOVDegrees,
                              estimateUncertaintyDegrees: estimate?.horizontalFOVUncertaintyDegrees)
    }

    func finishLidSweep(imageSize: CGSize) -> CameraFOV? {
        let taken = locked { () -> (LidFOVSolver, Int)? in
            defer { lidSolver = nil }
            return lidSolver.map { ($0, lidSweepTurnRejected) }
        }
        guard let (solver, turnRejected) = taken else { return nil }
        let analysis = Self.analyse(solver, imageSize)
        let previous = cameraFOV.horizontalDegrees
        reportLidSweep("finished", solver: solver, analysis: analysis, turnRejected: turnRejected, imageSize: imageSize,
                       previousFOV: previous)
        guard let solution = analysis?.solution else { return nil }
        let result: (CameraFOV, Bool) = locked {
            let previous = profile.cameraFOV.horizontalDegrees
            let fov = CameraFOV(horizontalDegrees: solution.horizontalFOVDegrees, source: .measured)
            profile.cameraFOV = fov
            // Distances scale with the focal length; a calibration made under a different value no longer fits.
            let invalidates = abs(solution.horizontalFOVDegrees - previous) / previous > 0.04 && profile.summary != nil
            if invalidates {
                calibrationClearedLocked()
                profile.model = .uncalibrated
                profile.summary = nil
                refiner.reset()
            }
            filter.reset()
            return (fov, invalidates)
        }
        pipeline.reset()
        save()
        return result.0
    }

    /// One log line per finished or cancelled sweep, plus the raw samples as CSV next to the log for replay
    /// (`sightline-bench` sweep replay).
    private func reportLidSweep(_ outcome: String, solver: LidFOVSolver, analysis: LidFOVSolver.Analysis?, turnRejected: Int,
                                imageSize: CGSize, previousFOV: Double? = nil) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = log.url.deletingLastPathComponent().appendingPathComponent("lid-sweep-\(formatter.string(from: Date())).csv")
        var saved = false
        if persists {
            saved = (try? solver.csv(imageWidth: imageSize.width, imageHeight: imageSize.height).write(to: url, atomically: true, encoding: .utf8)) != nil
            Self.pruneLidSweeps(in: url.deletingLastPathComponent(), keep: Self.keptLidSweeps)
        }
        func num(_ x: Double?, _ format: String) -> String { x.map { String(format: format, $0) } ?? "-" }
        let e = analysis?.estimate
        let rejected = solver.samples.count - solver.usableSampleCount
        var parts = [
            "result \(analysis == nil ? "no image size" : analysis?.failure?.rawValue ?? "accepted")",
            "span \(num(solver.angleSpanDegrees, "%.1f"))°",
            "\(solver.usableSampleCount) samples, \(rejected) rejected (\(turnRejected) head turning)",
            "passes \(analysis?.passCount ?? 0)",
            "lag \(num(e?.lagSeconds, "%.3f")) s",
            "f \(num(e?.focalLengthPx, "%.1f")) px",
            "FOV \(num(e?.horizontalFOVDegrees, "%.2f"))° ± \(num(e?.horizontalFOVUncertaintyDegrees, "%.2f"))°",
            "σf \(num(e.map { 100 * $0.relativeUncertainty }, "%.2f"))% (formal \(num(e.map { 100 * $0.formalUncertainty }, "%.2f"))%, jackknife \(num(e?.jackknifeUncertainty.map { 100 * $0 }, "%.2f"))%)",
            "residual \(num(e?.residualPx, "%.2f")) px / \(num(e?.residualMM, "%.2f")) mm, iris \(num(e.map { 100 * $0.irisResidual }, "%.1f"))%, outliers \(num(e.map { 100 * $0.outlierFraction }, "%.1f"))%",
            "eye distance \(num(e?.eyeDistanceMM, "%.0f")) mm, drift \(num(e?.headDriftMMPerSecond, "%.2f")) mm/s",
        ]
        if let previousFOV { parts.append("previous FOV \(num(previousFOV, "%.1f"))°") }
        parts.append(saved ? "samples \(url.path)" : persists ? "samples not saved" : "samples not saved (read-only session)")
        log.write("lid sweep \(outcome): " + parts.joined(separator: ", "))
    }
}

extension EngineCore {
    /// Deletes all but the newest `keep` `lid-sweep-*.csv` files (names sort by time).
    static func pruneLidSweeps(in directory: URL, keep: Int) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix("lid-sweep-") && $0.hasSuffix(".csv") }.sorted(by: >)
        for name in names.dropFirst(keep) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
    }
}

/// Reads and writes the profile JSON in Application Support. A file that cannot be read is never overwritten:
/// it is moved aside (or, when only part of it is unreadable, copied aside) first. When that fails, the file is left
/// exactly as it is and the profile is saved to `recoveryURL` instead, which `load()` uses while the main file stays
/// unreadable. Every save retries setting the main file aside, so the normal path resumes once that is possible.
///
/// A read-only store (`readOnly`, used by the self-test) never creates, moves, copies, writes or deletes anything:
/// it only reads.
final class ProfileStore: @unchecked Sendable {
    let url: URL
    /// Where the profile is saved while `url` holds a file that could not be read and could not be set aside.
    var recoveryURL: URL { url.deletingLastPathComponent().appendingPathComponent("profile.recovered.json") }
    let isReadOnly: Bool
    /// At most this many `profile.corrupt-*.json` files are kept.
    static let keptCorruptCopies = 3

    struct LoadResult {
        /// Nil when there is no profile or it could not be read at all.
        var profile: EngineProfile?
        var issue: ProfileIssue?
        /// One line for the log; nil when the file loaded cleanly or did not exist.
        var logMessage: String?
    }

    /// Why the main file may not be written over. Every case leaves the file's bytes alone.
    private enum Block {
        /// The file could not be read at all (permissions): it is never moved or written.
        case unreadable
        /// The file is not a readable profile and could not be moved aside (retried at each save).
        case undecodable
        /// Parts of the file could not be read and it could not be copied aside (retried at each save).
        case partial(fields: [String])
    }

    private let lock = NSLock()
    /// Guarded by `lock`.
    private var block: Block?
    /// The profile currently lives in `recoveryURL` (loaded from it or saved to it). Guarded by `lock`.
    private var usingRecovery = false
    private var consecutiveSaveFailures = 0
    private let now: @Sendable () -> Date

    /// - Parameters:
    ///   - readOnly: never change anything on disk (see the type's description).
    ///   - now: clock for the names of set-aside copies (tests).
    init(directory: URL? = nil, readOnly: Bool = false, now: @escaping @Sendable () -> Date = { Date() }) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sightline", isDirectory: true)
        if !readOnly { try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true) }
        url = base.appendingPathComponent("profile.json")
        isReadOnly = readOnly
        self.now = now
    }

    /// The issue reported while the main file is kept in place.
    private func keptInPlaceIssue(recoveryLoaded: Bool) -> ProfileIssue {
        .keptInPlace(fileName: url.lastPathComponent, folder: abbreviatingHomeDirectory(url.deletingLastPathComponent().path),
                     recoveryFileName: recoveryURL.lastPathComponent, recoveryLoaded: recoveryLoaded)
    }

    /// The recovery file, when present and readable in full.
    private func loadRecovery() -> EngineProfile? {
        guard let data = try? Data(contentsOf: recoveryURL),
              let profile = try? JSONDecoder().decode(EngineProfile.self, from: data), profile.unreadableFields.isEmpty else { return nil }
        return profile
    }

    /// The recovery file's profile when there is one, noting that the profile now lives there (the next save to the
    /// main file then removes it).
    private func usableRecovery() -> EngineProfile? {
        guard let recovered = loadRecovery() else { return nil }
        lock.lock(); usingRecovery = true; lock.unlock()
        return recovered
    }

    /// The main file cannot be used and stays as it is: the recovery file's profile when there is one, else `fallback`.
    private func keptInPlace(_ block: Block, fallback: EngineProfile?, reason: String) -> LoadResult {
        let recovered = loadRecovery()
        lock.lock()
        self.block = block
        usingRecovery = recovered != nil
        lock.unlock()
        let action = isReadOnly ? "left in place (read-only session)" : "left in place"
        let use = recovered != nil ? "using \(recoveryURL.lastPathComponent)" : isReadOnly ? "nothing is saved" : "saving to \(recoveryURL.lastPathComponent)"
        return LoadResult(profile: recovered ?? fallback, issue: keptInPlaceIssue(recoveryLoaded: recovered != nil),
                          logMessage: "profile \(reason); \(action), \(use)")
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, let context):
            return "missing \((context.codingPath + [key]).map(\.stringValue).joined(separator: "."))"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
            return "bad value at \(context.codingPath.map(\.stringValue).joined(separator: ".")): \(context.debugDescription)"
        case DecodingError.dataCorrupted(let context):
            let underlying = (context.underlyingError as NSError?)?.localizedDescription
            return "corrupted data at \(context.codingPath.map(\.stringValue).joined(separator: ".")): \(underlying ?? context.debugDescription)"
        default:
            return (error as NSError).localizedDescription
        }
    }

    func load() -> LoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            // The unreadable file was removed, as the issue message suggests: the recovery file holds the profile.
            guard let recovered = loadRecovery() else { return LoadResult() }
            lock.lock(); usingRecovery = true; lock.unlock()
            return LoadResult(profile: recovered, logMessage: "profile loaded from \(recoveryURL.lastPathComponent) (no \(url.lastPathComponent))")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // Exists but cannot be read (permissions): leave it alone and never write over it.
            return keptInPlace(.unreadable, fallback: nil, reason: "could not be read (\(Self.describe(error)))")
        }
        let decoded: EngineProfile
        do {
            decoded = try JSONDecoder().decode(EngineProfile.self, from: data)
        } catch {
            let reason = data.isEmpty ? "empty file" : Self.describe(error)
            if isReadOnly {
                // Not moved because this session changes nothing (the app itself would move it aside).
                var result = keptInPlace(.undecodable, fallback: nil, reason: "could not be read (\(reason))")
                if result.profile == nil { result.issue = .unreadable(backupFileName: nil) }
                return result
            }
            do {
                let backup = try moveAside()
                // A recovery file saved while this file could not be moved holds the newer profile.
                let recovered = usableRecovery()
                return LoadResult(profile: recovered, issue: .unreadable(backupFileName: backup.lastPathComponent),
                                  logMessage: "profile could not be read (\(reason)); moved to \(backup.path), "
                                    + (recovered != nil ? "using \(recoveryURL.lastPathComponent)" : "starting with defaults"))
            } catch let moveError {
                return keptInPlace(.undecodable, fallback: nil,
                                   reason: "could not be read (\(reason)) and could not be moved aside (\(Self.describe(moveError)))")
            }
        }
        guard !decoded.unreadableFields.isEmpty else { return LoadResult(profile: decoded) }
        let fields = decoded.unreadableFields.map(\.field)
        let reasons = decoded.unreadableFields.map { "\($0.field): \($0.reason)" }.joined(separator: "; ")
        if isReadOnly {
            lock.lock(); block = .partial(fields: fields); lock.unlock()
            return LoadResult(profile: decoded, issue: .partiallyRead(fields: fields, backupFileName: nil),
                              logMessage: "profile partly unreadable (\(reasons)); those parts reset, file left in place (read-only session)")
        }
        do {
            let backup = try copyAside()
            let recovered = usableRecovery()
            return LoadResult(profile: recovered ?? decoded, issue: .partiallyRead(fields: fields, backupFileName: backup.lastPathComponent),
                              logMessage: "profile partly unreadable (\(reasons)); those parts reset, original copied to \(backup.path)"
                                + (recovered != nil ? ", using \(recoveryURL.lastPathComponent)" : ""))
        } catch {
            // The readable parts are in use (unless a recovery file has newer ones); the file keeps the parts that could not be read.
            return keptInPlace(.partial(fields: fields), fallback: decoded,
                               reason: "partly unreadable (\(reasons)) and could not be copied aside (\(Self.describe(error)))")
        }
    }

    /// Writes the profile atomically (nothing, in a read-only store). Returns the number of consecutive failures
    /// including this one (0 on success), and the issue that replaces the load issue when this save managed to set an
    /// unreadable main file aside (so the normal path is back).
    @discardableResult
    func save(_ profile: EngineProfile) -> (failures: Int, error: Error?, resolved: ProfileIssue?) {
        lock.lock()
        defer { lock.unlock() }
        guard !isReadOnly else { return (0, nil, nil) }
        // Retry setting the main file aside; it may be possible now (folder writable again, flag removed).
        var resolved: ProfileIssue?
        switch block {
        case .undecodable?:
            if let backup = try? moveAside() { block = nil; resolved = .unreadable(backupFileName: backup.lastPathComponent) }
        case .partial(let fields)?:
            if let backup = try? copyAside() { block = nil; resolved = .partiallyRead(fields: fields, backupFileName: backup.lastPathComponent) }
        case .unreadable?, nil:
            break
        }
        let target = block == nil ? url : recoveryURL
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(profile)
            try data.write(to: target, options: .atomic)
            if target == recoveryURL {
                usingRecovery = true
            } else if usingRecovery {
                // The main file holds the profile again; the recovery copy would only go stale.
                try? FileManager.default.removeItem(at: recoveryURL)
                usingRecovery = false
            }
            consecutiveSaveFailures = 0
            return (0, nil, resolved)
        } catch {
            consecutiveSaveFailures += 1
            return (consecutiveSaveFailures, error, resolved)
        }
    }

    private static let corruptPrefix = "profile.corrupt-"

    /// `profile.corrupt-<yyyyMMdd-HHmmss-SSS>-<n>.json`, `n` one past the highest already used for that millisecond
    /// (never a number freed by pruning), so names order unambiguously (see `corruptCopyOrder`).
    private func corruptURL() -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let directory = url.deletingLastPathComponent()
        let stamp = formatter.string(from: now())
        let used = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .map(Self.corruptCopyOrder).filter { $0.stamp == stamp }.map(\.sequence)
        var n = (used.max() ?? 0) + 1
        var candidate = directory.appendingPathComponent("\(Self.corruptPrefix)\(stamp)-\(String(format: "%03d", n)).json")
        while FileManager.default.fileExists(atPath: candidate.path) {
            n += 1
            candidate = directory.appendingPathComponent("\(Self.corruptPrefix)\(stamp)-\(String(format: "%03d", n)).json")
        }
        return candidate
    }

    /// Sort key of a set-aside copy's name: its time stamp, then its sequence number (an unnumbered name, as older
    /// versions wrote first, counts as 1). Names that do not parse sort first, so they are pruned first.
    static func corruptCopyOrder(_ name: String) -> (stamp: String, sequence: Int) {
        guard name.hasPrefix(corruptPrefix), name.hasSuffix(".json") else { return ("", 0) }
        let body = name.dropFirst(corruptPrefix.count).dropLast(".json".count)
        // yyyyMMdd-HHmmss-SSS is 19 characters; anything after it is "-<n>".
        guard body.count >= 19 else { return ("", 0) }
        let stamp = String(body.prefix(19))
        let rest = body.dropFirst(19)
        if rest.isEmpty { return (stamp, 1) }
        guard rest.hasPrefix("-"), let n = Int(rest.dropFirst()) else { return (stamp, 0) }
        return (stamp, n)
    }

    private func moveAside() throws -> URL {
        let target = corruptURL()
        try FileManager.default.moveItem(at: url, to: target)
        pruneCorruptCopies(keeping: target)
        return target
    }

    private func copyAside() throws -> URL {
        let target = corruptURL()
        try FileManager.default.copyItem(at: url, to: target)
        pruneCorruptCopies(keeping: target)
        return target
    }

    /// Keeps the newest `keptCorruptCopies` (by `corruptCopyOrder`) and always `keeping`.
    private func pruneCorruptCopies(keeping: URL) {
        let directory = url.deletingLastPathComponent()
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(Self.corruptPrefix) && $0.hasSuffix(".json") && $0 != keeping.lastPathComponent }
            .sorted { Self.corruptCopyOrder($0) > Self.corruptCopyOrder($1) }
        for name in names.dropFirst(Self.keptCorruptCopies - 1) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

/// A small text log in ~/Library/Logs/Sightline for diagnosing tracking problems after the fact. When it grows past
/// `maxBytes` it is renamed to `engine.1.log` (replacing the previous one) and a new file is started, so at most about
/// twice that is kept however long the app runs. A log that does not `rotate` (read-only sessions such as the
/// self-test) only ever appends: it never renames or deletes a file.
final class DiagnosticsLog: @unchecked Sendable {
    let url: URL
    /// The previous log, kept after rotation.
    var rotatedURL: URL { url.deletingPathExtension().appendingPathExtension("1.log") }
    let maxBytes: Int
    let rotates: Bool
    private let queue = DispatchQueue(label: "sightline.log")
    private let formatter = ISO8601DateFormatter()
    /// Size of the current file as far as this process knows (queue only).
    private var size = 0

    init(directory: URL? = nil, maxBytes: Int = 1_000_000, rotates: Bool = true) {
        let directory = directory ?? FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Sightline", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("engine.log")
        self.maxBytes = maxBytes
        self.rotates = rotates
        size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if rotates, size > maxBytes { rotate() }
    }

    /// Queue only (or init).
    private func rotate() {
        let fm = FileManager.default
        try? fm.removeItem(at: rotatedURL)
        if (try? fm.moveItem(at: url, to: rotatedURL)) == nil { try? fm.removeItem(at: url) }
        size = 0
    }

    func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async { [self] in
            guard let data = line.data(using: .utf8) else { return }
            if rotates, size > 0, size + data.count > maxBytes { rotate() }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                size = Int((try? handle.seekToEnd()) ?? UInt64(size))
                if (try? handle.write(contentsOf: data)) != nil { size += data.count }
            } else if (try? data.write(to: url)) != nil {
                size = data.count
            }
        }
    }

    /// Waits until every message written so far is on disk.
    func flush() { queue.sync {} }
}
