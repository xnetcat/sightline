import AppKit
import SightlineKit

/// Feeds mouse clicks to the engine as "the user is looking here" evidence.
///
/// Permissions: like the mouse-moved monitor in `CursorController`, a global left-mouse-down monitor
/// needs no Accessibility / Input Monitoring permission on current macOS (only keyboard monitoring
/// is gated). Global monitors do not see clicks inside this app's own windows; a local monitor covers those.
@MainActor
public final class ClickRefinement {
    public var isEnabled: Bool { didSet { if isEnabled != oldValue { apply() } } }
    public private(set) var refinementCount = 0

    private let engine: any GazeEngine
    private let mouse: MouseEventSource
    private var dragging = false

    public init(engine: any GazeEngine, isEnabled: Bool = false, mouse: MouseEventSource? = nil) {
        self.engine = engine
        self.isEnabled = isEnabled
        self.mouse = mouse ?? SystemMouseEventSource()
        apply()
    }

    private func apply() {
        mouse.stop()
        dragging = false
        guard isEnabled else { return }
        mouse.start { [weak self] e in self?.handle(e) }
    }

    func handle(_ e: MouseEvent) {
        switch e.kind {
        case .dragged: dragging = true
        case .leftUp: dragging = false
        case .leftDown:
            // Skip a second click of a double click, a click that begins while a drag is in progress,
            // and clicks that land outside the built-in display.
            guard isEnabled, e.clickCount <= 1, !dragging else { return }
            let size = engine.screen.sizePoints
            let p = e.locationDisplay
            guard p.x >= 0, p.y >= 0, Double(p.x) <= size.x, Double(p.y) <= size.y else { return }
            engine.addRefinementPoint(p)
            refinementCount += 1
        default: break
        }
    }
}
