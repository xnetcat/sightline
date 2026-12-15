import CoreGraphics
import SightlineKit

/// The choreography: which dots, where, in which order.
/// All points are display points (top-left origin) on the built-in display.
enum CalibrationPlan {
    /// Dots never go above this (camera notch / menu bar strip).
    static let topKeepOut: CGFloat = 40
    /// Smallest distance from any edge, so the ring is never clipped.
    static let edgeMargin: CGFloat = 36

    static func point(_ fx: CGFloat, _ fy: CGFloat, in size: CGSize) -> CGPoint {
        CGPoint(x: min(max(fx * size.width, edgeMargin), size.width - edgeMargin),
                y: min(max(fy * size.height, topKeepOut + edgeMargin), size.height - edgeMargin))
    }

    /// 3x3 grid inset 6% plus the four quadrant centres. Centre first (id 0), the rest shuffled.
    static func fitTargets(in size: CGSize, using rng: inout some RandomNumberGenerator) -> [CalibrationTarget] {
        var fractions: [(CGFloat, CGFloat)] = []
        for fy in [0.06, 0.5, 0.94] { for fx in [0.06, 0.5, 0.94] { fractions.append((fx, fy)) } }
        for fy in [0.25, 0.75] { for fx in [0.25, 0.75] { fractions.append((fx, fy)) } }
        let all = fractions.enumerated().map {
            CalibrationTarget(id: $0.offset, point: point($0.element.0, $0.element.1, in: size), kind: .fit)
        }
        let centre = all[4]
        return [centre] + all.filter { $0.id != 4 }.shuffled(using: &rng)
    }

    static func headSweepTargets(in size: CGSize) -> [CalibrationTarget] {
        [CalibrationTarget(id: 100, point: point(0.5, 0.5, in: size), kind: .headSweep),
         CalibrationTarget(id: 101, point: point(1.0 / 3, 1.0 / 3, in: size), kind: .headSweep),
         CalibrationTarget(id: 102, point: point(2.0 / 3, 2.0 / 3, in: size), kind: .headSweep)]
    }

    /// Spots offered by "Next spot" in the refine screen: corners, edges, centre, then thirds.
    static func refineSpots(in size: CGSize) -> [CGPoint] {
        let f: [(CGFloat, CGFloat)] = [(0.06, 0.06), (0.94, 0.94), (0.94, 0.06), (0.06, 0.94), (0.5, 0.06), (0.5, 0.94),
                                       (0.06, 0.5), (0.94, 0.5), (0.5, 0.5),
                                       (1.0 / 3, 1.0 / 3), (2.0 / 3, 2.0 / 3), (2.0 / 3, 1.0 / 3), (1.0 / 3, 2.0 / 3)]
        return f.map { point($0.0, $0.1, in: size) }
    }

    /// Positions that are not fit targets, so accuracy is measured on held-out points.
    static func validationTargets(in size: CGSize) -> [CalibrationTarget] {
        let f: [(CGFloat, CGFloat)] = [(0.15, 0.40), (0.85, 0.60), (0.40, 0.15), (0.60, 0.85), (0.38, 0.62), (0.62, 0.38)]
        return f.enumerated().map { CalibrationTarget(id: 200 + $0.offset, point: point($0.element.0, $0.element.1, in: size), kind: .validation) }
    }
}

/// Everything a dot stage needs to draw. Injected directly for offscreen rendering.
public struct DotStageState: Equatable {
    public enum Phase: Equatable { case gliding, settling, collecting }
    public var kind: CalibrationTarget.Kind
    public var point: CGPoint
    public var progress: Double
    public var phase: Phase
    public var showHint: Bool
    /// Head-sweep dots: which turn directions are held so far.
    public var sweep: HeadSweepGuidance?

    public init(kind: CalibrationTarget.Kind, point: CGPoint, progress: Double = 0, phase: Phase = .collecting, showHint: Bool = false,
                sweep: HeadSweepGuidance? = nil) {
        self.kind = kind; self.point = point; self.progress = progress; self.phase = phase; self.showHint = showHint
        self.sweep = sweep
    }
}

/// What the position check shows, derived from an engine snapshot.
public struct PositionReadout: Equatable {
    public enum Check: Equatable { case ok, warn, unknown }

    public var faceFound: Bool
    public var distanceMM: Double?
    public var faceBox: CGRect?
    public var brightness: Double?
    public var lidAngle: Double?
    public var headphones: HeadphoneState

    public init(faceFound: Bool, distanceMM: Double?, faceBox: CGRect?, brightness: Double?, lidAngle: Double?, headphones: HeadphoneState) {
        self.faceFound = faceFound; self.distanceMM = distanceMM; self.faceBox = faceBox
        self.brightness = brightness; self.lidAngle = lidAngle; self.headphones = headphones
    }

    public init(snapshot s: EngineSnapshot) {
        let found = (s.status == .tracking || s.status == .eyesClosed) && s.faceBox != nil
        self.init(faceFound: found, distanceMM: s.distanceMM, faceBox: s.faceBox, brightness: s.brightness,
                  lidAngle: s.lidAngle, headphones: s.headphones)
    }

    public static let idealDistanceCM: ClosedRange<Double> = 45...70

    public var faceCheck: Check { faceFound ? .ok : .warn }
    public var distanceCM: Double? { distanceMM.map { $0 / 10 } }
    public var distanceCheck: Check {
        guard faceFound, let d = distanceCM else { return .unknown }
        return Self.idealDistanceCM.contains(d) ? .ok : .warn
    }
    /// Face centre offset from the ideal spot, in mirrored (as the user sees it) frame fractions.
    public var centreOffset: CGPoint? {
        guard faceFound, let b = faceBox else { return nil }
        return CGPoint(x: (1 - b.midX) - 0.5, y: b.midY - 0.45)
    }
    public var centreCheck: Check {
        guard let o = centreOffset else { return .unknown }
        return abs(o.x) < 0.12 && abs(o.y) < 0.18 ? .ok : .warn
    }
    public var lightingCheck: Check {
        guard faceFound, let b = brightness else { return .unknown }
        return b >= 0.3 && b <= 0.9 ? .ok : .warn
    }
    public var lidCheck: Check {
        guard let a = lidAngle else { return .unknown }
        return (90...135).contains(a) ? .ok : .warn
    }
    /// AirPods are optional and never block.
    public var allPass: Bool {
        faceCheck == .ok && distanceCheck == .ok && centreCheck == .ok && lightingCheck == .ok && lidCheck != .warn
    }
}
