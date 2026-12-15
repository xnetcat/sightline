import AppKit
import SightlineKit

// Side effects (pointer warping, global event monitors) live behind these protocols so the logic
// in CursorController / ClickRefinement is testable with fakes that never touch the real cursor.

/// A mouse event reduced to what the integrations need. Locations are built-in display points, top-left origin.
public struct MouseEvent: Sendable, Equatable {
    public enum Kind: Sendable { case moved, leftDown, leftUp, dragged, otherDown }
    public var kind: Kind
    public var locationDisplay: CGPoint
    /// Same time base as `ProcessInfo.systemUptime` (and as `GazeSample.timestamp`).
    public var timestamp: TimeInterval
    public var clickCount: Int
    /// True while any mouse button is held (including this event's own button).
    public var buttonDown: Bool

    public init(kind: Kind, locationDisplay: CGPoint, timestamp: TimeInterval, clickCount: Int = 0, buttonDown: Bool = false) {
        self.kind = kind; self.locationDisplay = locationDisplay; self.timestamp = timestamp
        self.clickCount = clickCount; self.buttonDown = buttonDown
    }
}

@MainActor
public protocol MouseEventSource: AnyObject {
    func start(_ handler: @escaping @MainActor (MouseEvent) -> Void)
    func stop()
}

@MainActor
public protocol PointerControlling: AnyObject {
    /// Current pointer position in built-in display points (top-left origin).
    var position: CGPoint { get }
    func warp(to displayPoint: CGPoint)
}

/// Global + local `NSEvent` monitors for mouse events.
///
/// Permissions: global monitors for *mouse* events (moved, clicks, drags) work without any TCC
/// permission on current macOS; only global *keyboard* monitoring needs Accessibility / Input
/// Monitoring. Global monitors never see events delivered to this app's own windows, hence the local monitor.
@MainActor
public final class SystemMouseEventSource: MouseEventSource {
    private var global: Any?
    private var local: Any?
    public init() {}

    public func start(_ handler: @escaping @MainActor (MouseEvent) -> Void) {
        stop()
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                           .rightMouseDown, .rightMouseDragged, .otherMouseDown, .otherMouseDragged]
        let convert: (NSEvent) -> MouseEvent? = { e in
            let kind: MouseEvent.Kind
            switch e.type {
            case .mouseMoved: kind = .moved
            case .leftMouseDown: kind = .leftDown
            case .leftMouseUp: kind = .leftUp
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .dragged
            default: kind = .otherDown
            }
            let down = NSEvent.pressedMouseButtons != 0 || kind == .leftDown || kind == .otherDown
            return MouseEvent(kind: kind, locationDisplay: BuiltInDisplay.displayPoint(fromAppKit: NSEvent.mouseLocation),
                              timestamp: e.timestamp, clickCount: e.clickCount, buttonDown: kind == .leftUp ? NSEvent.pressedMouseButtons != 0 : down)
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: mask) { e in
            MainActor.assumeIsolated { if let m = convert(e) { handler(m) } }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { e in
            MainActor.assumeIsolated { if let m = convert(e) { handler(m) } }
            return e
        }
    }

    public func stop() {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        global = nil; local = nil
    }
}

/// The real pointer.
@MainActor
public final class SystemPointer: PointerControlling {
    public init() {}
    public var position: CGPoint { BuiltInDisplay.displayPoint(fromAppKit: NSEvent.mouseLocation) }

    public func warp(to displayPoint: CGPoint) {
        // Points are on the built-in display; with it inactive (lid closed) there is nowhere meaningful to warp to.
        guard BuiltInDisplay.screen != nil else { return }
        // Meant to stop macOS ignoring hardware mouse movement for ~250 ms after a warp. Note: the SDK documents the
        // suppression interval only for events posted through this source, not for CGWarpMouseCursorPosition; whether
        // the freeze happens (and what prevents it) is not verified on hardware.
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0
        CGWarpMouseCursorPosition(BuiltInDisplay.quartzPoint(fromDisplayPoint: displayPoint))
    }
}
