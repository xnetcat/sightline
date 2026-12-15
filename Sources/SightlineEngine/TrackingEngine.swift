import AppKit
import AVFoundation
import SightlineCore
import SightlineKit
import SightlineSensors
import SightlineVision

/// Remembers whether the foreign-clock warning was already logged (capture queue only).
private final class FrameClock: @unchecked Sendable {
    private var reported = false
    func reportForeign() -> Bool {
        defer { reported = true }
        return !reported
    }
}

public enum EngineSetupError: Error, LocalizedError {
    case modelsMissing

    public var errorDescription: String? {
        "Sightline's vision models are missing. Reinstall the app, or run `make app` from the source folder."
    }
}

/// What the engine may change on disk.
public enum EnginePersistence: Sendable, Equatable {
    /// The app: saves the profile and calibration sessions, sets unreadable profiles aside, prunes old files.
    case readWrite
    /// Diagnostics such as the self-test: the profile is only read (an unreadable one is not moved or copied aside),
    /// and nothing is written to or deleted from the profile, `sessions/`, patch directories or lid-sweep files.
    /// The engine log is only appended to (never rotated). The engine writes no user defaults in either mode.
    case readOnly
}

/// The real engine: built-in camera, face mesh and gaze network, AirPods and lid sensors,
/// personal calibration and filtering.
@MainActor
public final class TrackingEngine: GazeEngine {
    public private(set) var snapshot = EngineSnapshot()
    public var settings: EngineSettings {
        didSet {
            guard settings != oldValue else { return }
            core.setSettings(settings)
            if running { settings.useHeadphoneMotion ? headphones.start() : headphones.stop() }
        }
    }
    /// Geometry of the built-in display, updated when its display mode changes. While the display is unavailable
    /// (lid closed) it keeps the last known value and `snapshot.status` is `.displayUnavailable`.
    public private(set) var screen: ScreenGeometry
    public var captureSession: AVCaptureSession? { camera.session }

    /// Where the engine writes its diagnostics log.
    public let logURL: URL

    private let core: EngineCore
    private let camera = CameraCapture()
    private let lid = LidAngleSensor()
    private let headphones = HeadphoneMotion()
    private let log: DiagnosticsLog
    private var observers: [UUID: @MainActor (EngineSnapshot) -> Void] = [:]
    private var running = false
    private var announcedFrameSize = false
    /// False while the built-in display is not active.
    private var displayAvailable: Bool
    /// Why the camera is not delivering frames, and since when (uptime); cleared by the first frame captured later.
    private var cameraIssue: (issue: CameraIssue, since: TimeInterval)?
    private var screenObserver: NSObjectProtocol?

    /// What this engine may change on disk.
    public let persistence: EnginePersistence

    /// - Parameters:
    ///   - modelDirectory: folder holding the ONNX models; found automatically when nil.
    ///   - persistence: `.readOnly` for runs that must leave the user's calibration and settings untouched.
    public init(modelDirectory: URL? = nil, persistence: EnginePersistence = .readWrite) throws {
        guard let models = modelDirectory ?? ModelLocator.defaultDirectory() else { throw EngineSetupError.modelsMissing }
        let display = BuiltInDisplay.currentGeometry
        displayAvailable = display != nil
        screen = display ?? .macBookPro14
        self.persistence = persistence
        let readOnly = persistence == .readOnly
        log = DiagnosticsLog(rotates: !readOnly)
        logURL = log.url
        core = try EngineCore(screen: screen, modelDirectory: models, store: ProfileStore(readOnly: readOnly), log: log)
        if readOnly { log.write("read-only session: the profile, sessions and other files are not changed") }
        if display == nil { log.write("built-in display not active at launch") }
        settings = core.settings
        snapshot.calibration = core.summary
        snapshot.profileIssue = core.profileIssue
        snapshot.lidAngle = lid.isAvailable ? lid.readNow() : nil
        wireSensors()
        // Starts the background search for the saved session behind the calibration, so refinement is ready to offer.
        _ = core.canRefineCalibration
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysChanged() }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    /// Display mode changed, a display was added or removed, or the lid opened or closed.
    private func displaysChanged() {
        guard let geometry = BuiltInDisplay.currentGeometry else {
            guard displayAvailable else { return }
            displayAvailable = false
            log.write("built-in display not active")
            if running { setStatus(.displayUnavailable) }
            return
        }
        if geometry != screen {
            screen = geometry
            core.setScreen(geometry)
        }
        if !displayAvailable {
            displayAvailable = true
            log.write("built-in display active again")
            if running {
                setStatus(cameraIssue == nil ? .starting : .cameraUnavailable)
                camera.start()
            }
        }
    }

    private func wireSensors() {
        let core = self.core
        let log = self.log
        let clock = FrameClock()
        camera.onFrame = { [weak self] pixelBuffer, timestamp in
            // Calibration pairs each frame with the dot shown at the frame's capture time, so frame
            // times must be on the system uptime clock. If the camera reports some other clock, fall
            // back to arrival time minus a typical capture delay.
            let now = ProcessInfo.processInfo.systemUptime
            var time = timestamp
            if !(timestamp > now - 0.5 && timestamp < now + 0.02) {
                time = now - 0.035
                if clock.reportForeign() { log.write("camera timestamps are not on the uptime clock (frame \(timestamp), now \(now)); using arrival time") }
            }
            let snapshot = core.process(pixelBuffer: pixelBuffer, timestamp: time)
            DispatchQueue.main.async { self?.publish(snapshot, capturedAt: time) }
        }
        camera.onError = { [weak self] error in
            DispatchQueue.main.async { self?.cameraFailed(error) }
        }
        lid.onChange = { reading in
            core.setLid(angle: reading.angle, isMoving: reading.isMoving, timestamp: reading.timestamp)
        }
        headphones.onSample = { sample in
            // Arrival time is on the camera's clock; the fusion estimates the remaining Bluetooth lag itself.
            core.addIMU(rotationRate: sample.rotationRate, timestamp: sample.arrivalTime)
        }
        headphones.onStateChange = { state in
            core.setHeadphoneState(Self.headphoneState(state))
        }
        headphones.onEvent = { message in log.write(message) }
        headphones.onConnectionChange = { connected in core.setHeadphoneDeviceConnected(connected) }
        core.setHeadphoneState(Self.headphoneState(headphones.state))
    }

    private nonisolated static func headphoneState(_ state: HeadphoneMotionState) -> HeadphoneState {
        switch state {
        case .unsupported: return .unsupported
        case .denied: return .permissionDenied
        case .notDetermined, .disconnected: return .disconnected
        case .streaming: return .connected(fused: false)
        }
    }

    // MARK: Observers

    public func addObserver(_ handler: @escaping @MainActor (EngineSnapshot) -> Void) -> ObserverToken {
        let id = UUID()
        observers[id] = handler
        return ObserverToken { [weak self] in
            Task { @MainActor in self?.observers[id] = nil }
        }
    }

    private func publish(_ new: EngineSnapshot, capturedAt time: TimeInterval) {
        guard running else { return }
        if let issue = cameraIssue {
            // A frame captured before the camera failed says nothing about whether it is back.
            guard time > issue.since else { return }
            cameraIssue = nil
            log.write("camera delivering frames again")
        }
        var new = new
        if !displayAvailable {
            // Gaze is only meaningful on the built-in display.
            new.status = .displayUnavailable
            new.gaze = nil
        }
        if !announcedFrameSize {
            announcedFrameSize = true
            let size = camera.frameSize
            log.write("camera delivering \(Int(size.width))x\(Int(size.height)); center stage \(camera.isCenterStageActive), portrait \(camera.isPortraitEffectActive), studio light \(camera.isStudioLightActive)")
        }
        snapshot = new
        for handler in observers.values { handler(new) }
    }

    private func setStatus(_ status: TrackingStatus) {
        var s = EngineSnapshot()
        s.status = status
        s.cameraIssue = status == .cameraUnavailable ? cameraIssue?.issue : nil
        s.profileIssue = core.profileIssue
        s.calibration = core.summary
        s.lidAngle = lid.angle
        snapshot = s
        for handler in observers.values { handler(s) }
    }

    // MARK: Lifecycle

    public func start() {
        guard !running else { return }
        switch CameraCapture.authorizationStatus {
        case .authorized:
            startSensors()
        case .notDetermined:
            setStatus(.starting)
            Task { [weak self] in
                let granted = await CameraCapture.requestAccess()
                guard let self else { return }
                if granted { self.startSensors() } else { self.setStatus(.needsCameraPermission) }
            }
        default:
            setStatus(.needsCameraPermission)
        }
    }

    private func startSensors() {
        guard !running else { return }
        running = true
        announcedFrameSize = false
        cameraIssue = nil
        setStatus(displayAvailable ? .starting : .displayUnavailable)
        core.resetTracking()
        camera.start()
        if lid.isAvailable { lid.start(interval: 0.1) }
        if settings.useHeadphoneMotion { headphones.start() }
        log.write("tracking started")
    }

    public func stop() {
        guard running else { return }
        running = false
        core.endRefinement()
        camera.stop()
        lid.stop()
        headphones.stop()
        core.save()
        setStatus(.stopped)
        log.write("tracking stopped")
    }

    private func cameraFailed(_ error: CameraCaptureError) {
        log.write("camera error: \(error)")
        guard let issue = Self.cameraIssue(for: error) else {
            running = false
            camera.stop()
            setStatus(.needsCameraPermission)
            return
        }
        guard running else { return }
        // The capture layer keeps trying: it restarts after interruptions and runtime errors and re-attaches the
        // built-in camera when it is connected again. The first frame captured after this clears the state.
        cameraIssue = (issue, ProcessInfo.processInfo.systemUptime)
        setStatus(displayAvailable ? .cameraUnavailable : .displayUnavailable)
    }

    /// Nil for a missing permission (not recoverable without the user).
    nonisolated static func cameraIssue(for error: CameraCaptureError) -> CameraIssue? {
        switch error {
        case .notAuthorized: return nil
        case .noCamera: return .noBuiltInCamera
        case .disconnected: return .disconnected
        case .interrupted: return .interrupted
        case .configurationFailed(let why), .runtime(let why): return .failed(why)
        }
    }

    // MARK: Calibration

    public func beginCalibration() { core.beginCalibration() }
    public func setCalibrationTarget(_ target: CalibrationTarget?) { core.setCalibrationTarget(target) }
    public func calibrationProgress(for id: Int) -> Double { core.calibrationProgress(for: id) }
    public func headSweepGuidance(for id: Int) -> HeadSweepGuidance? { core.headSweepGuidance(for: id) }
    public func cancelCalibration() { core.cancelCalibration() }

    public func finishCalibration() async throws -> CalibrationSummary {
        let core = self.core
        let summary = try await Task.detached(priority: .userInitiated) { try core.finishCalibration() }.value
        snapshot.calibration = summary
        return summary
    }

    public func resetCalibration() {
        core.resetCalibration()
        snapshot.calibration = nil
    }

    public func addRefinementPoint(_ point: CGPoint) {
        core.addRefinementPoint(Vec2(Double(point.x), Double(point.y)))
    }

    // MARK: Interactive refinement

    public var canRefineCalibration: Bool { core.canRefineCalibration }
    public func beginRefinement() throws { try core.beginRefinement() }
    public func endRefinement() { core.endRefinement() }

    public func refit() async throws -> RefinementResult {
        let core = self.core
        let result = try await Task.detached(priority: .userInitiated) { try core.refit() }.value
        snapshot.calibration = result.summary
        return result
    }

    public func undoLastRefinementPoint() async throws -> RefinementResult {
        let core = self.core
        let result = try await Task.detached(priority: .userInitiated) { try core.undoLastRefinementPoint() }.value
        snapshot.calibration = result.summary
        return result
    }

    // MARK: Camera field of view

    public var cameraFOV: CameraFOV { core.cameraFOV }
    public var supportsLidSweep: Bool { lid.isAvailable }
    public func beginLidSweep() { core.beginLidSweep() }
    public func lidSweepStatus() -> LidSweepStatus? { core.lidSweepStatus(imageSize: camera.frameSize) }
    public func cancelLidSweep() { core.cancelLidSweep(imageSize: camera.frameSize) }

    public func finishLidSweep() -> CameraFOV? {
        let result = core.finishLidSweep(imageSize: camera.frameSize)
        snapshot.calibration = core.summary
        return result
    }
}
