import AVFoundation
import CoreGraphics
import Foundation
import SightlineTypes

// The contract between the tracking engine and the app UI.
// All screen coordinates here are logical points on the BUILT-IN display with a top-left origin.

public enum TrackingStatus: String, Sendable, Equatable {
    case stopped
    case needsCameraPermission
    /// The camera is not delivering frames; `EngineSnapshot.cameraIssue` says why.
    case cameraUnavailable
    /// The built-in display is not available (lid closed, or only external displays active). Gaze is only mapped to
    /// the built-in display, whose position relative to the camera is known.
    case displayUnavailable
    case starting
    /// Camera is running but no face is found.
    case searching
    case tracking
    /// Face found, eyes closed (blink): gaze output is held.
    case eyesClosed
}

public enum TrackingWarning: String, Sendable, CaseIterable, Hashable {
    case lowLight
    case tooClose
    case tooFar
    case offCenter
    case headTurned
    /// The screen hinge angle changed since calibration.
    case lidMoved
}

public enum HeadphoneState: Sendable, Equatable {
    /// No head-motion capable headphones API on this system.
    case unsupported
    case permissionDenied
    /// API available but no AirPods are delivering motion.
    case disconnected
    /// Motion is streaming. `fused` is true once the IMU is aligned and contributing to head pose.
    case connected(fused: Bool)
}

public struct CalibrationTargetResult: Codable, Sendable, Equatable {
    /// Target position, points.
    public var target: CGPoint
    /// Mean predicted gaze position while the user looked at the target, points.
    public var prediction: CGPoint
    public var errorDegrees: Double
    public var errorMM: Double

    public init(target: CGPoint, prediction: CGPoint, errorDegrees: Double, errorMM: Double) {
        self.target = target; self.prediction = prediction; self.errorDegrees = errorDegrees; self.errorMM = errorMM
    }
}

public struct CalibrationSummary: Codable, Sendable, Equatable {
    public var date: Date
    /// Mean angular error on the validation targets, degrees of visual angle.
    public var accuracyDegrees: Double
    /// The same error as an on-screen distance, millimetres.
    public var accuracyMM: Double
    /// Sample-to-sample RMS noise during fixation, degrees.
    public var precisionDegrees: Double
    public var fitTargetCount: Int
    public var sampleCount: Int
    /// One entry per validation target.
    public var validation: [CalibrationTargetResult]
    /// Lid angle when calibrated, degrees (nil without a sensor).
    public var lidAngle: Double?
    /// Viewing distance when calibrated, mm.
    public var distanceMM: Double

    public init(date: Date, accuracyDegrees: Double, accuracyMM: Double, precisionDegrees: Double, fitTargetCount: Int,
                sampleCount: Int, validation: [CalibrationTargetResult], lidAngle: Double?, distanceMM: Double) {
        self.date = date; self.accuracyDegrees = accuracyDegrees; self.accuracyMM = accuracyMM
        self.precisionDegrees = precisionDegrees; self.fitTargetCount = fitTargetCount; self.sampleCount = sampleCount
        self.validation = validation; self.lidAngle = lidAngle; self.distanceMM = distanceMM
    }
}

public struct EngineSnapshot: Sendable {
    public var status: TrackingStatus = .stopped
    public var warnings: Set<TrackingWarning> = []
    /// Processed camera frames per second.
    public var fps: Double = 0
    /// Camera capture to gaze output, milliseconds.
    public var latencyMs: Double = 0
    /// Face box in the un-mirrored camera image, normalised 0…1, top-left origin.
    public var faceBox: CGRect?
    /// Face-mesh landmarks, normalised like `faceBox`. Empty unless `EngineSettings.publishLandmarks`.
    public var landmarks: [CGPoint] = []
    /// Normalised iris centres (user's left, right).
    public var irisCenters: [CGPoint] = []
    public var distanceMM: Double?
    /// Head yaw, pitch, roll in degrees.
    public var headYawPitchRoll: SIMD3<Double>?
    /// Screen hinge angle in degrees (about 90–130 in normal use). Nil when the Mac has no lid sensor.
    public var lidAngle: Double?
    public var headphones: HeadphoneState = .unsupported
    /// Live detail of the AirPods motion stream (see RefinementAPI.swift). Nil when not applicable.
    public var headphoneDiagnostics: HeadphoneDiagnostics?
    /// Face brightness 0…1.
    public var brightness: Double?
    public var gaze: GazeSample?
    /// Present once a calibration exists.
    public var calibration: CalibrationSummary?
    /// Set while the saved profile (calibration and settings) could not be read or written. The UI should tell the user.
    public var profileIssue: ProfileIssue?
    /// Why the camera is not delivering frames; set with `status == .cameraUnavailable`.
    public var cameraIssue: CameraIssue?

    public init() {}
}

/// `path` with the home directory written as `~`, so paths shown to the user or pasted into reports do not carry
/// the account name. `home` defaults to the current user's home directory.
public func abbreviatingHomeDirectory(_ path: String, home: String = NSHomeDirectory()) -> String {
    let home = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
    guard !home.isEmpty, home != "/" else { return path }
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}

/// A problem with the saved profile (calibration, camera field of view and settings).
public enum ProfileIssue: Sendable, Equatable {
    /// The saved profile could not be read at all, so defaults are in use. The file was moved aside under
    /// `backupFileName` (next to it in Application Support); nil only when it was not moved because this session
    /// changes nothing on disk.
    case unreadable(backupFileName: String?)
    /// The saved profile `fileName` in `folder` (home shown as `~`) could not be read, or only partly, and could not be
    /// moved or copied aside (a file without read permission is not even tried), so it is left exactly as it is and
    /// never written over. Calibration and settings are
    /// saved to `recoveryFileName` in the same folder instead; `recoveryLoaded` when they were loaded from there.
    case keptInPlace(fileName: String, folder: String, recoveryFileName: String, recoveryLoaded: Bool)
    /// Parts of the saved profile could not be read and were reset to defaults (`fields`); everything else was kept.
    /// A copy of the original file was kept under `backupFileName` (nil when the copy failed).
    case partiallyRead(fields: [String], backupFileName: String?)
    /// Saving the profile failed repeatedly; changes since then are not kept after quitting.
    case notSaved(reason: String)

    /// One or two sentences for the user.
    public var message: String {
        switch self {
        case .unreadable(let backup?):
            return "Your saved calibration could not be read, so Sightline started without it. The old file was kept as \(backup). Calibrate again to continue."
        case .unreadable(nil):
            return "Your saved calibration could not be read, so Sightline started without it. The file was left as it is."
        case .keptInPlace(let file, let folder, let recovery, let recoveryLoaded):
            let state = recoveryLoaded
                ? " Your calibration and settings were loaded from \(recovery) in the same folder, and changes are saved there."
                : " Sightline started without what it could not read. Calibrate again: new calibrations and settings are saved to \(recovery) in the same folder and used from then on."
            return "Sightline could not read all of \(file) in \(folder), and that file is left exactly as it is." + state
                + " To go back to the normal file, remove \(file) or make it and its folder writable."
        case .partiallyRead(let fields, let backup):
            let what = fields.contains("model") ? "Your calibration" : "Some saved settings"
            return "\(what) could not be read and \(fields.contains("model") ? "was" : "were") reset." + (backup.map { " A copy of the old file was kept as \($0)." } ?? "")
        case .notSaved(let reason):
            return "Sightline cannot save your calibration and settings (\(reason)). Changes will be lost when you quit."
        }
    }
}

/// Why the camera is not available.
public enum CameraIssue: Sendable, Equatable {
    /// This Mac has no built-in camera, or it is not available (for example the lid is closed). External cameras and
    /// iPhones are not used: the gaze geometry assumes the camera in the lid.
    case noBuiltInCamera
    /// The built-in camera went away while tracking.
    case disconnected
    /// The system interrupted the camera (for example another app took it); tracking resumes when it comes back.
    case interrupted
    /// The camera reported an error; tracking resumes if it recovers. The associated text is the system's technical
    /// description, for the log only: `message` does not show it.
    case failed(String)

    public var message: String {
        switch self {
        case .noBuiltInCamera: return "The built-in camera is not available. Sightline only uses the camera above this Mac's screen; open the lid if it is closed."
        case .disconnected: return "The built-in camera stopped. Tracking resumes when it is available again."
        case .interrupted: return "The camera was interrupted, possibly by another app. Tracking resumes when it is available again."
        case .failed: return "The camera stopped working. Tracking resumes if it recovers; if it does not, quit other apps that use the camera, or restart the Mac."
        }
    }
}

public struct EngineSettings: Codable, Sendable, Equatable {
    /// 0 = most responsive, 1 = smoothest.
    public var smoothing: Double = 0.5
    /// Include the 478 landmarks in snapshots (for the camera preview overlay).
    public var publishLandmarks: Bool = false
    /// Learn from mouse clicks: a click is evidence the user is looking at the click point.
    public var clickRefinement: Bool = true
    /// Fuse AirPods head motion when available.
    public var useHeadphoneMotion: Bool = true
    /// Save the gaze network's input patch (a small face image) of every calibration frame next to the session
    /// file, so gaze networks can be compared offline. Stays on this Mac.
    public var keepCalibrationPatches: Bool = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case smoothing, publishLandmarks, clickRefinement, useHeadphoneMotion, keepCalibrationPatches
    }

    /// Missing keys (settings saved by an older version) keep their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EngineSettings()
        smoothing = try c.decodeIfPresent(Double.self, forKey: .smoothing) ?? d.smoothing
        publishLandmarks = try c.decodeIfPresent(Bool.self, forKey: .publishLandmarks) ?? d.publishLandmarks
        clickRefinement = try c.decodeIfPresent(Bool.self, forKey: .clickRefinement) ?? d.clickRefinement
        useHeadphoneMotion = try c.decodeIfPresent(Bool.self, forKey: .useHeadphoneMotion) ?? d.useHeadphoneMotion
        keepCalibrationPatches = try c.decodeIfPresent(Bool.self, forKey: .keepCalibrationPatches) ?? d.keepCalibrationPatches
    }
}

public struct CalibrationTarget: Sendable, Equatable {
    public enum Kind: Sendable {
        /// Look at the dot and hold still: data is used to fit the personal model.
        case fit
        /// Keep looking at the dot while slowly turning and nodding the head. Teaches the model to
        /// separate head movement from eye movement. Progress measures head-pose coverage.
        case headSweep
        /// Look at the dot: data is held out and used only to measure accuracy.
        case validation
    }
    /// Stable identifier of the target. A moving (pursuit) target keeps one id while its point changes.
    public var id: Int
    public var point: CGPoint
    public var kind: Kind

    public init(id: Int, point: CGPoint, kind: Kind) {
        self.id = id; self.point = point; self.kind = kind
    }
}

public enum CalibrationError: Error, LocalizedError, Sendable {
    case notEnoughData
    case poorQuality(String)

    public var errorDescription: String? {
        switch self {
        case .notEnoughData: return "Not enough eye data was collected. Keep your face in view and look at each dot until it completes."
        case .poorQuality(let why): return why
        }
    }
}

public final class ObserverToken: @unchecked Sendable {
    private let onCancel: () -> Void
    public init(_ onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    public func cancel() { onCancel() }
    deinit { onCancel() }
}

@MainActor
public protocol GazeEngine: AnyObject {
    var snapshot: EngineSnapshot { get }
    var settings: EngineSettings { get set }
    /// Geometry of the built-in display.
    var screen: ScreenGeometry { get }
    /// Capture session for a live preview layer. Nil when there is no real camera (mock engine).
    var captureSession: AVCaptureSession? { get }

    /// Calls `handler` on the main actor after every processed camera frame (about 30 Hz).
    /// Keep the returned token alive; releasing or cancelling it removes the observer.
    func addObserver(_ handler: @escaping @MainActor (EngineSnapshot) -> Void) -> ObserverToken

    /// Starts the camera and tracking. Triggers the camera permission prompt on first use.
    func start()
    func stop()

    // Calibration. The UI owns the choreography (which dots, when); the engine collects and fits.
    func beginCalibration()
    /// The dot the user is currently asked to look at. Pass nil between dots. For a moving dot call
    /// this every display frame with the same id and the new position.
    func setCalibrationTarget(_ target: CalibrationTarget?)
    /// 0…1: how much usable eye data has been gathered for the target with this id.
    /// Only steady, eyes-open frames count, so the UI should advance when this reaches 1.
    func calibrationProgress(for id: Int) -> Double
    /// Turn-and-hold state of a head-sweep target (see HeadSweepAPI.swift, which supplies a default).
    func headSweepGuidance(for id: Int) -> HeadSweepGuidance?
    /// Fits the personal gaze model from the collected targets, evaluates it on the validation
    /// targets, saves it and returns the result.
    func finishCalibration() async throws -> CalibrationSummary
    func cancelCalibration()
    /// Forgets the personal calibration (tracking continues with the uncalibrated model).
    func resetCalibration()

    /// Tells the engine the user is looking at `point` right now (e.g. they just clicked there).
    func addRefinementPoint(_ point: CGPoint)

    // Camera geometry (see CameraGeometryAPI.swift, which supplies defaults). Declared as requirements so
    // calls through `any GazeEngine` reach the real engine's implementations, not the defaults.
    var cameraFOV: CameraFOV { get }
    var supportsLidSweep: Bool { get }
    func beginLidSweep()
    func lidSweepStatus() -> LidSweepStatus?
    func finishLidSweep() -> CameraFOV?
    func cancelLidSweep()

    // Interactive refinement (see RefinementAPI.swift, which supplies defaults).
    var canRefineCalibration: Bool { get }
    func beginRefinement() throws
    func refit() async throws -> RefinementResult
    func undoLastRefinementPoint() async throws -> RefinementResult
    func endRefinement()
}
