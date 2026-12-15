import CoreGraphics
import Foundation

// Two additions to the engine contract:
//  - live AirPods diagnostics, so the UI can show that head-motion data is really arriving and in use;
//  - interactive refinement: after a calibration the user watches the live prediction against a dot,
//    adds more points wherever it is off, and repeats until they are satisfied.

/// Live state of the AirPods head-motion stream. Present in `EngineSnapshot.headphoneDiagnostics`
/// whenever the "Use AirPods" setting is on and the motion API exists.
public struct HeadphoneDiagnostics: Sendable, Equatable {
    /// Motion samples received per second (AirPods deliver about 25–50).
    public var sampleRateHz: Double
    /// Seconds since the last motion sample; nil when none has arrived yet.
    public var secondsSinceLastSample: Double?
    /// Head turning speed measured by the AirPods gyro right now, degrees per second.
    public var gyroSpeedDegPerSec: Double
    /// Head turning speed measured by the camera at the same moment, degrees per second.
    /// When the AirPods are in use the two follow each other.
    public var cameraSpeedDegPerSec: Double
    /// True once the gyro is aligned with the camera and steadying the head-pose estimate.
    public var aligned: Bool
    /// Estimated Bluetooth delay of the motion samples, milliseconds (nil until aligned).
    public var lagMs: Double?
    /// True when macOS sees the AirPods as connected to this Mac. Connected AirPods that send no samples
    /// are usually playing from another device (they switch to an iPhone automatically).
    public var deviceConnected = false

    public init(sampleRateHz: Double, secondsSinceLastSample: Double?, gyroSpeedDegPerSec: Double,
                cameraSpeedDegPerSec: Double, aligned: Bool, lagMs: Double?) {
        self.sampleRateHz = sampleRateHz; self.secondsSinceLastSample = secondsSinceLastSample
        self.gyroSpeedDegPerSec = gyroSpeedDegPerSec; self.cameraSpeedDegPerSec = cameraSpeedDegPerSec
        self.aligned = aligned; self.lagMs = lagMs
    }
}

/// Result of one `refit()` during refinement.
public struct RefinementResult: Sendable, Equatable {
    /// The calibration as it stands now (already applied to live tracking and saved).
    public var summary: CalibrationSummary
    /// Number of points added in this refinement so far.
    public var addedPointCount: Int
    /// Error at the most recently added point with the model from before it was added, degrees.
    public var lastPointErrorBeforeDegrees: Double?
    /// The same with the refitted model, degrees.
    public var lastPointErrorAfterDegrees: Double?

    public init(summary: CalibrationSummary, addedPointCount: Int,
                lastPointErrorBeforeDegrees: Double?, lastPointErrorAfterDegrees: Double?) {
        self.summary = summary; self.addedPointCount = addedPointCount
        self.lastPointErrorBeforeDegrees = lastPointErrorBeforeDegrees
        self.lastPointErrorAfterDegrees = lastPointErrorAfterDegrees
    }
}

public enum RefinementError: Error, LocalizedError, Sendable {
    /// No calibration exists, or its raw data is no longer available.
    case nothingToRefine
    public var errorDescription: String? { "Calibrate first; refinement continues from an existing calibration." }
}

// Defaults, so an engine without these features (and the mock) still conforms. The methods are also
// declared as requirements on `GazeEngine` so calls through `any GazeEngine` reach the real engine.
public extension GazeEngine {
    /// True when a calibration exists and its raw samples can be continued (from memory or the saved session).
    var canRefineCalibration: Bool { false }
    /// Opens a refinement on top of the current calibration. Live tracking keeps using the current model.
    /// While open, the UI adds points with `setCalibrationTarget` (kind `.fit` for a still look, `.headSweep`
    /// for "keep looking while moving your head") and watches `calibrationProgress(for:)`, exactly as in a
    /// calibration, then calls `refit()`. Use ids that are unique within the refinement.
    func beginRefinement() throws { throw RefinementError.nothingToRefine }
    /// Fits from the original calibration plus every point added so far, applies the model to live
    /// tracking, saves it, and leaves the refinement open for more points.
    func refit() async throws -> RefinementResult { throw RefinementError.nothingToRefine }
    /// Removes the most recently added point and restores the model from before it.
    func undoLastRefinementPoint() async throws -> RefinementResult { throw RefinementError.nothingToRefine }
    /// Closes the refinement, keeping the model from the last `refit()`.
    func endRefinement() {}
}
