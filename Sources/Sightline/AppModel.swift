import AppKit
import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers
import SightlineIntegrations
import SightlineKit
import SightlineTypes
import SightlineUI

/// What the status banner should say. Derived from the engine status plus load errors.
enum StatusPhase: Equatable {
    case stopped, needsCameraPermission, cameraUnavailable, displayUnavailable, engineFailed(String)
    case starting, searching, trackingRough, trackingCalibrated, eyesClosed

    init(status: TrackingStatus, engineError: String?, calibrated: Bool) {
        if let engineError { self = .engineFailed(engineError); return }
        switch status {
        case .stopped: self = .stopped
        case .needsCameraPermission: self = .needsCameraPermission
        case .cameraUnavailable: self = .cameraUnavailable
        case .displayUnavailable: self = .displayUnavailable
        case .starting: self = .starting
        case .searching: self = .searching
        case .eyesClosed: self = .eyesClosed
        case .tracking: self = calibrated ? .trackingCalibrated : .trackingRough
        }
    }

    /// Camera is delivering frames.
    var isRunning: Bool {
        switch self {
        case .starting, .searching, .trackingRough, .trackingCalibrated, .eyesClosed: return true
        default: return false
        }
    }
}

struct RecordingResult: Identifiable {
    let id = UUID()
    let session: RecordedSession
    let heatmap: NSImage
    var duration: Double { session.duration }
    var fixationCount: Int { session.fixations.count }
}

enum AppSheet: Identifiable {
    case geometry
    case recording(RecordingResult)
    var id: String {
        switch self { case .geometry: return "geometry"; case .recording(let r): return r.id.uuidString }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let engine: any GazeEngine
    let isMock: Bool
    let engineError: String?
    let logURL: URL?
    let isFixture: Bool
    let live = LiveModel()
    let feed = LiveFeed()

    private var prefs: AppPreferences

    // Preferences
    @Published var overlayStyle: OverlayStyle { didSet {
        prefs.overlayStyle = overlayStyle
        if overlayStyle != .off { prefs.lastVisibleOverlayStyle = overlayStyle }
        overlay?.style = overlayStyle
    } }
    @Published var cursorMode: CursorMode { didSet { prefs.cursorMode = cursorMode; applyCursor() } }
    @Published var streamEnabled: Bool { didSet { prefs.streamEnabled = streamEnabled; applyStream() } }
    @Published var streamPort: Int { didSet { prefs.streamPort = streamPort; if streamEnabled { applyStream() } } }
    @Published var originPolicy: GazeServer.OriginPolicy { didSet { prefs.originPolicy = originPolicy; if streamEnabled { applyStream() } } }
    @Published var showLandmarks: Bool { didSet { prefs.showLandmarks = showLandmarks; updateLandmarkPublishing() } }
    @Published var introDismissed: Bool { didSet { prefs.introDismissed = introDismissed } }

    // Live-ish state that changes rarely (compared before assigning, so it does not publish at frame rate)
    @Published private(set) var serverClients = 0
    @Published private(set) var streamError: String?
    /// The stream is switched on and the server is listening. False while it failed to start.
    @Published private(set) var streamRunning = false
    @Published private(set) var hotKeyRegistered = false
    @Published private(set) var cameraAuthorized = false
    @Published private(set) var cameraAspect: CGFloat = 4.0 / 3.0
    @Published private(set) var fov: CameraFOV
    @Published private(set) var isRecording = false
    @Published private(set) var recordingSamples = 0
    @Published private(set) var recordingStarted: Date?
    @Published private(set) var calibrating = false
    @Published var sheet: AppSheet?
    @Published var confirmingReset = false
    @Published var lastError: String?

    var hotKeyText: String { cursor?.hotKey.description ?? HotKey.default.description }
    var clickLearning: Bool {
        get { engine.settings.clickRefinement }
        set { objectWillChange.send(); engine.settings.clickRefinement = newValue; clicks?.isEnabled = newValue }
    }
    var smoothing: Double {
        get { engine.settings.smoothing }
        set { objectWillChange.send(); engine.settings.smoothing = newValue }
    }
    var useAirPods: Bool {
        get { engine.settings.useHeadphoneMotion }
        set { objectWillChange.send(); engine.settings.useHeadphoneMotion = newValue }
    }
    var keepCalibrationPatches: Bool {
        get { engine.settings.keepCalibrationPatches }
        set { objectWillChange.send(); engine.settings.keepCalibrationPatches = newValue }
    }
    var streamAddress: String { "ws://127.0.0.1:\(streamPort)" }
    var phase: StatusPhase {
        StatusPhase(status: live.snap.status, engineError: engineError, calibrated: live.snap.calibration != nil)
    }
    var overlayOn: Bool { overlayStyle != .off }
    /// First-run intro shows until there is a calibration or the user skips it.
    var showIntro: Bool { live.snap.calibration == nil && !introDismissed }

    private var cursor: CursorController?
    private var server: GazeServer?
    private var recorder: SessionRecorder?
    private var clicks: ClickRefinement?
    private var overlay: GazeOverlayController?
    private var coordinator: CalibrationCoordinator?
    private var token: ObserverToken?
    private var lastSlowRefresh: TimeInterval = 0
    private var liveViewVisible = false
    private var windowVisible = true
    private var savedCursorMode: CursorMode?

    // MARK: setup

    /// - Parameter fixture: no components are created and nothing is started; used by `--render`.
    init(bundle: EngineBundle, prefs: AppPreferences = AppPreferences(), fixture: Bool = false) {
        engine = bundle.engine
        isMock = bundle.isMock
        engineError = bundle.failure
        logURL = bundle.logURL
        isFixture = fixture
        self.prefs = prefs
        overlayStyle = prefs.overlayStyle
        cursorMode = prefs.cursorMode
        streamEnabled = prefs.streamEnabled
        streamPort = prefs.streamPort
        originPolicy = prefs.originPolicy
        showLandmarks = prefs.showLandmarks
        introDismissed = prefs.introDismissed
        fov = bundle.engine.cameraFOV
        cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        guard !fixture else { return }

        recorder = SessionRecorder(engine: engine)
        clicks = ClickRefinement(engine: engine, isEnabled: engine.settings.clickRefinement)
        cursor = CursorController(engine: engine, mode: .off)
        overlay = GazeOverlayController(engine: engine)
        overlay?.style = overlayStyle
        token = engine.addObserver { [weak self] snap in self?.receive(snap) }
        applyCursor()
        if streamEnabled { applyStream() }
        // Start automatically only when the camera is already allowed.
        if cameraAuthorized, engineError == nil { engine.start() }
    }

    func setCameraAuthorizedForRender(_ v: Bool) { cameraAuthorized = v }
    func setStreamStateForRender(clients: Int, origin: GazeServer.OriginPolicy) {
        streamEnabled = true; streamRunning = true; serverClients = clients; originPolicy = origin
    }
    func setStreamFailedForRender(port: Int) {
        streamEnabled = true; streamRunning = false; streamPort = port
        streamError = StreamPolicy.message(for: GazeServerError.failedToListen("Address already in use"), port: port)
    }
    func setHotKeyRegisteredForRender(_ v: Bool) { hotKeyRegistered = v }
    func setRecordingStateForRender() { isRecording = true; recordingSamples = 412; recordingStarted = Date().addingTimeInterval(-14) }

    func setFixture(_ snap: EngineSnapshot) {
        feed.push(snap)
        live.snap = snap
    }

    private func receive(_ snap: EngineSnapshot) {
        feed.push(snap)
        live.offer(snap)
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSlowRefresh > 0.25 else { return }
        lastSlowRefresh = now
        if snap.faceBox != nil { UILog.noteLandmarks(snap.landmarks.count, wanted: showLandmarks) }
        refreshSlow(snap)
    }

    private func refreshSlow(_ snap: EngineSnapshot) {
        let clients = server?.clientCount ?? 0
        if clients != serverClients { serverClients = clients }
        let authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        if authorized != cameraAuthorized { cameraAuthorized = authorized }
        if isRecording, let r = recorder, r.sampleCount != recordingSamples { recordingSamples = r.sampleCount }
        let f = engine.cameraFOV
        if f != fov { fov = f }
        if snap.status == .tracking || snap.status == .searching, let a = Self.cameraAspect(of: engine), abs(a - cameraAspect) > 0.01 {
            cameraAspect = a
        }
    }

    private static func cameraAspect(of engine: any GazeEngine) -> CGFloat? {
        guard let input = engine.captureSession?.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).first else { return nil }
        let d = CMVideoFormatDescriptionGetDimensions(input.device.activeFormat.formatDescription)
        guard d.width > 0, d.height > 0 else { return nil }
        return CGFloat(d.width) / CGFloat(d.height)
    }

    // MARK: tracking

    var isTrackingActive: Bool { phase.isRunning }

    func startTracking() {
        guard engineError == nil else { return }
        engine.start()
    }
    func pauseTracking() { engine.stop() }
    func toggleTracking() { isTrackingActive ? pauseTracking() : startTracking() }

    func openCameraSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func windowVisibilityChanged(_ visible: Bool) { windowVisible = visible; updateLandmarkPublishing() }
    func liveViewVisibilityChanged(_ visible: Bool) { liveViewVisible = visible; updateLandmarkPublishing() }
    private func updateLandmarkPublishing() {
        guard !isFixture else { return }
        let want = liveViewVisible && windowVisible && showLandmarks
        if engine.settings.publishLandmarks != want { engine.settings.publishLandmarks = want }
    }

    // MARK: overlay / cursor

    func toggleOverlay() { overlayStyle = overlayOn ? .off : prefs.lastVisibleOverlayStyle }

    private func applyCursor() {
        guard let cursor else { return }
        cursor.mode = calibrating ? .off : cursorMode
        hotKeyRegistered = cursor.hotKeyRegistered
    }

    // MARK: stream

    /// Stops any running server, then starts a new one if the switch is on. When the start fails the
    /// switch stays on (the saved preference is the user's choice), the error stays visible, and
    /// switching off and on, changing the port, or "Try again" starts it again.
    private func applyStream() {
        guard !isFixture else { return }
        server?.stop()
        server = nil
        serverClients = 0
        let outcome = StreamPolicy.start(enabled: streamEnabled, port: streamPort) {
            let s = GazeServer(engine: engine, port: UInt16(clamping: streamPort))
            s.originPolicy = originPolicy
            try s.start()
            server = s
        }
        streamRunning = outcome.running
        streamError = outcome.error
    }

    func retryStream() { applyStream() }

    func copyStreamAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(streamAddress, forType: .string)
    }

    // MARK: calibration

    var canCalibrate: Bool { phase.isRunning }

    var canRefine: Bool { canCalibrate && live.snap.calibration != nil && engine.canRefineCalibration }

    func calibrate(checkOnly: Bool = false) { present(checkOnly ? .validationOnly : .full) }

    /// Opens the refine screen: watch the prediction against a dot and add points until it matches.
    func refineCalibration() { guard canRefine else { return }; present(.refine) }

    private func present(_ mode: CalibrationMode) {
        guard !calibrating, canCalibrate else { return }
        calibrating = true
        overlay?.suspended = true
        applyCursor()
        coordinator = CalibrationCoordinator(engine: engine)
        coordinator?.present(mode: mode) { [weak self] _ in
            guard let self else { return }
            self.calibrating = false
            self.overlay?.suspended = false
            self.applyCursor()
            self.coordinator = nil
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func resetCalibration() {
        engine.resetCalibration()
        confirmingReset = false
    }

    // MARK: recording

    func toggleRecording() {
        guard let recorder else { return }
        if recorder.isRecording {
            let session = recorder.stop()
            isRecording = false
            recordingStarted = nil
            let size = CGSize(width: 960, height: 960 * session.screenHeight / max(session.screenWidth, 1))
            sheet = .recording(RecordingResult(session: session, heatmap: session.heatmapImage(size: size)))
        } else {
            recorder.start()
            recordingSamples = 0
            recordingStarted = Date()
            isRecording = true
        }
    }

    func export(_ result: RecordingResult, as kind: ExportKind) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Sightline recording." + kind.fileExtension
        panel.allowedContentTypes = [kind.contentType]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            switch kind {
            case .csv: try result.session.exportCSV(to: url)
            case .json: try result.session.exportJSON(to: url)
            case .png:
                guard let data = RecordingImage.png(for: result) else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url, options: .atomic)
            }
            lastError = nil
        } catch {
            lastError = "Could not save the file: \(error.localizedDescription)"
        }
    }

    func revealLog() {
        guard let logURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([logURL])
    }

    func shutdown() {
        overlay?.shutdown()
        engine.stop()
        server?.stop()
    }
}

enum ExportKind {
    case csv, json, png
    var fileExtension: String { switch self { case .csv: return "csv"; case .json: return "json"; case .png: return "png" } }
    var contentType: UTType { switch self { case .csv: return .commaSeparatedText; case .json: return .json; case .png: return .png } }
}

enum RecordingImage {
    /// The heatmap laid over a dark screen-shaped canvas.
    static func png(for r: RecordingResult) -> Data? {
        let size = r.heatmap.size
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor(srgbRed: 7 / 255, green: 9 / 255, blue: 11 / 255, alpha: 1).setFill()
            rect.fill()
            r.heatmap.draw(in: rect)
            NSColor(srgbRed: 0.22, green: 0.27, blue: 0.31, alpha: 1).setStroke()
            NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
            return true
        }
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
