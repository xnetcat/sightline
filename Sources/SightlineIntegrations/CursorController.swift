import AppKit
import SightlineKit
import SightlineTypes

public enum CursorMode: String, Codable, CaseIterable, Sendable {
    case off
    /// A global hotkey jumps the pointer to the gaze point.
    case teleportOnHotkey
    /// The pointer jumps to the gaze point when the hand starts moving the mouse after a pause.
    case assistOnMouseMove
}

/// Pure decision logic: should the pointer be warped, and where to? No side effects, no clocks.
/// All times are seconds in one time base (`ProcessInfo.systemUptime`); positions are display points.
public struct WarpPolicy: Sendable, Equatable {
    /// A gaze sample older than this is ignored.
    public var maxGazeAge: TimeInterval = 0.25
    public var minConfidence: Double = 0.5
    /// Assist mode: the mouse must have been idle this long before a movement counts as "starting".
    public var idleThreshold: TimeInterval = 0.3
    /// Assist mode: warp only if the pointer is farther than this (points) from the gaze point.
    public var distanceThreshold: Double = 200
    /// Assist mode: minimum time between warps.
    public var cooldown: TimeInterval = 0.6

    public init() {}

    private func usable(_ gaze: GazeSample?, now: TimeInterval) -> GazeSample? {
        guard let g = gaze, g.onScreen, g.confidence >= minConfidence, now - g.timestamp < maxGazeAge, now >= g.timestamp - 0.05,
              g.point.x.isFinite, g.point.y.isFinite else { return nil }
        return g
    }

    /// Hotkey press: jump when the latest sample is recent, on-screen and confident.
    public func teleportTarget(gaze: GazeSample?, now: TimeInterval) -> CGPoint? {
        usable(gaze, now: now).map { CGPoint(x: $0.point.x, y: $0.point.y) }
    }

    /// A mouse-moved event. `idleBefore` is the time since the previous movement (nil = no previous movement known).
    public func assistTarget(gaze: GazeSample?, pointer: CGPoint, now: TimeInterval, idleBefore: TimeInterval?,
                             buttonDown: Bool, lastWarp: TimeInterval?) -> CGPoint? {
        guard !buttonDown else { return nil }
        if let idleBefore, idleBefore < idleThreshold { return nil }
        if let lastWarp, now - lastWarp < cooldown { return nil }
        guard let g = usable(gaze, now: now), g.isFixation else { return nil }
        let target = CGPoint(x: g.point.x, y: g.point.y)
        guard hypot(target.x - pointer.x, target.y - pointer.y) > distanceThreshold else { return nil }
        return target
    }
}

/// Moves the pointer to where the user is looking.
///
/// Permissions: the Carbon hotkey needs none. Global mouse-moved monitoring (`NSEvent` global monitor)
/// needs no Accessibility / Input Monitoring permission on current macOS either (only keyboard
/// events are gated), and warping with `CGWarpMouseCursorPosition` is not gated. `needsPermission`
/// is therefore false; it exists so the UI has one place to ask, and `openPermissionSettings()` opens
/// the Accessibility pane as the fallback if a future macOS starts gating it.
@MainActor
public final class CursorController {
    public var mode: CursorMode { didSet { if mode != oldValue { applyMode() } } }
    public var hotKey: HotKey { didSet { if hotKey != oldValue { applyMode() } } }
    public var policy = WarpPolicy()
    /// False when the hotkey could not be registered (taken by another app). Meaningful in teleport mode.
    public private(set) var hotKeyRegistered = false
    public private(set) var needsPermission = false
    public private(set) var warpCount = 0
    public private(set) var lastWarpPoint: CGPoint?
    /// Called after each warp with the destination (display points).
    public var onWarp: ((CGPoint) -> Void)?

    private let engine: any GazeEngine
    private let pointer: PointerControlling
    private let hotKeys: HotKeyRegistering
    private let mouse: MouseEventSource
    private let clock: () -> TimeInterval
    private var token: ObserverToken?
    private var hotKeyToken: ObserverToken?
    private var latest: GazeSample?
    private var lastMove: TimeInterval?
    private var lastWarp: TimeInterval?

    public init(engine: any GazeEngine, mode: CursorMode = .off, hotKey: HotKey = .default, policy: WarpPolicy = WarpPolicy(),
                pointer: PointerControlling? = nil, hotKeys: HotKeyRegistering? = nil, mouse: MouseEventSource? = nil,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.engine = engine
        self.mode = mode
        self.hotKey = hotKey
        self.policy = policy
        self.pointer = pointer ?? SystemPointer()
        self.hotKeys = hotKeys ?? CarbonHotKeys()
        self.mouse = mouse ?? SystemMouseEventSource()
        self.clock = clock
        token = engine.addObserver { [weak self] snap in self?.latest = snap.gaze }
        applyMode()
    }

    public func openPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func applyMode() {
        hotKeyToken = nil; hotKeyRegistered = false
        mouse.stop()
        switch mode {
        case .off: break
        case .teleportOnHotkey:
            hotKeyToken = hotKeys.register(hotKey) { [weak self] in self?.hotKeyPressed() }
            hotKeyRegistered = hotKeyToken != nil
        case .assistOnMouseMove:
            lastMove = nil
            mouse.start { [weak self] e in self?.handle(e) }
        }
    }

    func hotKeyPressed() {
        guard mode == .teleportOnHotkey, let target = policy.teleportTarget(gaze: latest, now: clock()) else { return }
        warp(to: target)
    }

    func handle(_ e: MouseEvent) {
        guard mode == .assistOnMouseMove, e.kind == .moved || e.kind == .dragged else { return }
        let idle = lastMove.map { e.timestamp - $0 }
        lastMove = e.timestamp
        if e.kind == .dragged { return }
        if let target = policy.assistTarget(gaze: latest, pointer: e.locationDisplay, now: clock(), idleBefore: idle,
                                            buttonDown: e.buttonDown, lastWarp: lastWarp) {
            warp(to: target)
            lastMove = e.timestamp
        }
    }

    private func warp(to p: CGPoint) {
        pointer.warp(to: p)
        lastWarp = clock()
        lastWarpPoint = p
        warpCount += 1
        onWarp?(p)
    }
}
