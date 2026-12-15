import Foundation

// Guidance for head-sweep dots ("turn and hold"): while looking at the dot, the user turns the head about 15° to
// each side and up and down, pausing briefly each way. The UI shows which of the four directions are done.

/// A head turn direction, from the user's own point of view (left = toward the user's left shoulder,
/// up = chin up). On screen the user's left is screen left.
public enum HeadTurnDirection: Int, CaseIterable, Sendable, Hashable {
    case left, right, up, down
}

/// Live state of one head-sweep target.
public struct HeadSweepGuidance: Sendable, Equatable {
    /// Directions held long enough already. Any order counts.
    public var done: Set<HeadTurnDirection>
    /// The direction the head is turned far enough in right now (relative to the pose when the dot appeared),
    /// nil while it is near that pose.
    public var current: HeadTurnDirection?
    /// True while the head is turned far enough in `current` and slow enough to count as holding.
    public var holding: Bool
    /// 0…1: how far through the required pause the current hold is (0 when not holding).
    public var holdFraction: Double

    public init(done: Set<HeadTurnDirection> = [], current: HeadTurnDirection? = nil, holding: Bool = false,
                holdFraction: Double = 0) {
        self.done = done; self.current = current; self.holding = holding; self.holdFraction = holdFraction
    }
}

public extension GazeEngine {
    /// Turn-and-hold state for the head-sweep target with this id; nil for other targets or unknown ids.
    func headSweepGuidance(for id: Int) -> HeadSweepGuidance? { nil }
}
