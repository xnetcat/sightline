import Foundation

// macOS does not report the camera's field of view, yet the tracker needs it to turn pixel sizes
// into distances. Sightline measures it once per Mac with a "lid sweep": the user holds their head
// still and tilts the screen while the lid angle sensor reports the hinge angle.

public struct CameraFOV: Codable, Sendable, Equatable {
    public enum Source: String, Codable, Sendable {
        /// A typical value for MacBook cameras; good enough to work, not exact.
        case assumed
        /// Measured on this Mac with a lid sweep.
        case measured
    }
    /// Horizontal field of view of the processed camera image, degrees.
    public var horizontalDegrees: Double
    public var source: Source

    public init(horizontalDegrees: Double, source: Source) {
        self.horizontalDegrees = horizontalDegrees
        self.source = source
    }
}

/// What the user should do for the sweep to complete.
public enum LidSweepIssue: String, Sendable, Equatable {
    /// The screen has not been tilted through enough of an angle yet.
    case needsMoreTilt
    /// Keep tilting back and forth: more passes are needed for a precise value.
    case needsMorePasses
    /// The head moved (or is turning) during the sweep.
    case headMoved
    case faceNotVisible
    /// The passes disagree or the fit is implausible.
    case readingUnstable
}

public struct LidSweepStatus: Sendable, Equatable {
    /// Current hinge angle, degrees.
    public var lidAngle: Double?
    /// Range of hinge angles covered so far, degrees.
    public var angleSpan: Double
    /// Span needed for a measurement.
    public var requiredSpan: Double
    public var sampleCount: Int
    /// False when no face is visible (samples are not being collected).
    public var faceVisible: Bool
    /// False when AirPods report the head clearly turning; those frames are left out.
    public var headSteady: Bool
    /// True once enough data exists for `finishLidSweep` to succeed.
    public var isSufficient: Bool
    /// Why the sweep is not sufficient yet; nil when it is.
    public var issue: LidSweepIssue?
    /// Back-and-forth passes completed so far, and the number needed.
    public var passCount: Int
    public var requiredPasses: Int
    /// Frames left out of the fit (eyes closed, head turning).
    public var rejectedCount: Int
    /// Current estimate of the horizontal field of view and its one-sigma uncertainty, degrees, once one exists.
    public var estimateDegrees: Double?
    public var estimateUncertaintyDegrees: Double?

    public init(lidAngle: Double?, angleSpan: Double, requiredSpan: Double, sampleCount: Int,
                faceVisible: Bool, headSteady: Bool, isSufficient: Bool, issue: LidSweepIssue? = nil,
                passCount: Int = 0, requiredPasses: Int = 3, rejectedCount: Int = 0,
                estimateDegrees: Double? = nil, estimateUncertaintyDegrees: Double? = nil) {
        self.lidAngle = lidAngle; self.angleSpan = angleSpan; self.requiredSpan = requiredSpan
        self.sampleCount = sampleCount; self.faceVisible = faceVisible; self.headSteady = headSteady
        self.isSufficient = isSufficient; self.issue = issue; self.passCount = passCount
        self.requiredPasses = requiredPasses; self.rejectedCount = rejectedCount
        self.estimateDegrees = estimateDegrees; self.estimateUncertaintyDegrees = estimateUncertaintyDegrees
    }
}

public extension GazeEngine {
    /// The field of view currently used for the camera.
    var cameraFOV: CameraFOV { CameraFOV(horizontalDegrees: 68, source: .assumed) }
    /// True when this Mac has a lid angle sensor, so a lid sweep is possible.
    var supportsLidSweep: Bool { false }
    /// Starts collecting lid-sweep data. Tracking must be running.
    func beginLidSweep() {}
    /// Progress of the sweep in progress, or nil when none is running.
    func lidSweepStatus() -> LidSweepStatus? { nil }
    /// Solves for the field of view, stores it and returns it. Nil when the data was not good
    /// enough (too little tilt, head moved); the previous value is kept in that case.
    func finishLidSweep() -> CameraFOV? { nil }
    func cancelLidSweep() {}
}
