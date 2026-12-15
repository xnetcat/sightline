import AppKit
import QuartzCore
import SightlineKit
import SightlineTypes

/// A transparent, click-through window over the built-in display that draws where the user is looking.
/// Everything is drawn with CALayers; a display link moves them at screen refresh rate, easing toward the
/// newest 30 Hz sample so the marker glides instead of stepping.
@MainActor
final class GazeOverlayController: NSObject {
    var style: OverlayStyle = .off { didSet { if style != oldValue { styleChanged() } } }
    /// True while something else owns the screen (calibration).
    var suspended = false { didSet { if suspended != oldValue { refresh() } } }

    private let engine: any GazeEngine
    private var token: ObserverToken?
    private var window: NSWindow?
    private var link: CADisplayLink?
    private var engineRunning = false

    // Layers
    private let root = CALayer()
    private let marker = CALayer()
    private let ring = CAShapeLayer()
    private let ticks = CAShapeLayer()
    private let centre = CAShapeLayer()
    private let spot = CAGradientLayer()

    // Motion state, window-local points (bottom-left origin).
    private var target = CGPoint.zero
    private var shown = CGPoint.zero
    private var hasTarget = false
    private var alpha: CGFloat = 0
    private var wantVisible = false
    private var tighten: CGFloat = 0           // 0 = loose ring, 1 = fully tightened
    private var tightenTarget: CGFloat = 0
    private var lastSampleTime: TimeInterval = 0
    private var lastFrameTime: TimeInterval = 0

    private static let ringRadius: CGFloat = 34

    init(engine: any GazeEngine) {
        self.engine = engine
        super.init()
        buildLayers()
        token = engine.addObserver { [weak self] snap in self?.receive(snap) }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    // MARK: input

    private func receive(_ snap: EngineSnapshot) {
        let running = snap.status == .tracking || snap.status == .eyesClosed || snap.status == .searching
        if running != engineRunning { engineRunning = running; refresh() }
        guard isActive, let g = snap.gaze else { wantVisible = false; return }
        let local = localPoint(forDisplayPoint: CGPoint(x: g.point.x, y: g.point.y))
        if !hasTarget { shown = local; hasTarget = true }
        target = local
        wantVisible = snap.status == .tracking && g.confidence >= 0.5 && g.onScreen
        tightenTarget = g.isFixation ? CGFloat(min(g.fixationDuration / 1.0, 1)) : 0
        lastSampleTime = ProcessInfo.processInfo.systemUptime
    }

    private func localPoint(forDisplayPoint p: CGPoint) -> CGPoint {
        let global = BuiltInDisplay.appKitPoint(fromDisplayPoint: p)
        let origin = window?.frame.origin ?? .zero
        return CGPoint(x: global.x - origin.x, y: global.y - origin.y)
    }

    // MARK: lifecycle

    private var isActive: Bool { style != .off && !suspended && engineRunning }

    private func styleChanged() {
        ring.isHidden = style != .ring
        ticks.isHidden = style != .ring
        centre.isHidden = style != .ring
        spot.isHidden = style != .spotlight
        refresh()
    }

    private func refresh() {
        if isActive { show() } else { hide() }
    }

    private func show() {
        guard let screen = BuiltInDisplay.screen else { return }
        if window == nil {
            let w = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
            w.isReleasedWhenClosed = false
            w.level = .statusBar
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.ignoresMouseEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.wantsLayer = true
            v.layer = root
            w.contentView = v
            window = w
        }
        window?.setFrame(screen.frame, display: false)
        root.frame = CGRect(origin: .zero, size: screen.frame.size)
        window?.orderFrontRegardless()
        if link == nil {
            let l = screen.displayLink(target: self, selector: #selector(step(_:)))
            l.add(to: .main, forMode: .common)
            link = l
            lastFrameTime = 0
        }
        styleChanged_noRefresh()
    }

    private func styleChanged_noRefresh() {
        ring.isHidden = style != .ring
        ticks.isHidden = style != .ring
        centre.isHidden = style != .ring
        spot.isHidden = style != .spotlight
    }

    private func hide() {
        link?.invalidate(); link = nil
        window?.orderOut(nil)
        alpha = 0; hasTarget = false; wantVisible = false
    }

    @objc private func screensChanged() {
        link?.invalidate(); link = nil
        hasTarget = false
        refresh()
    }

    func shutdown() { hide(); token = nil; window?.close(); window = nil }

    // MARK: drawing

    private func buildLayers() {
        let r = Self.ringRadius
        ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = NSColor(srgbRed: 0.94, green: 0.725, blue: 0.333, alpha: 0.9).cgColor  // accent
        ring.lineWidth = 1.5
        let t = CGMutablePath()
        for a in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 2) {
            let c = CGFloat(cos(a)), s = CGFloat(sin(a))
            t.move(to: CGPoint(x: c * (r + 4), y: s * (r + 4)))
            t.addLine(to: CGPoint(x: c * (r + 11), y: s * (r + 11)))
        }
        ticks.path = t
        ticks.strokeColor = NSColor(white: 1, alpha: 0.55).cgColor
        ticks.lineWidth = 1
        ticks.fillColor = nil
        centre.path = CGPath(ellipseIn: CGRect(x: -2, y: -2, width: 4, height: 4), transform: nil)
        centre.fillColor = NSColor(white: 1, alpha: 0.9).cgColor
        marker.addSublayer(ticks)
        marker.addSublayer(ring)
        marker.addSublayer(centre)
        marker.opacity = 0

        spot.type = .radial
        spot.startPoint = CGPoint(x: 0.5, y: 0.5)
        spot.endPoint = CGPoint(x: 1, y: 1)
        spot.opacity = 0
        spot.isHidden = true

        root.addSublayer(spot)
        root.addSublayer(marker)
    }

    @objc private func step(_ link: CADisplayLink) {
        guard hasTarget, let size = window?.frame.size else { return }
        let now = link.targetTimestamp
        let dt = lastFrameTime == 0 ? 1.0 / 60 : min(now - lastFrameTime, 0.1)
        lastFrameTime = now
        let stale = ProcessInfo.processInfo.systemUptime - lastSampleTime > 0.5
        let visible = wantVisible && !stale

        let k = CGFloat(1 - exp(-dt / 0.05))
        shown.x += (target.x - shown.x) * k
        shown.y += (target.y - shown.y) * k
        let ka = CGFloat(1 - exp(-dt / (visible ? 0.08 : 0.3)))
        alpha += ((visible ? 1 : 0) - alpha) * ka
        let kt = CGFloat(1 - exp(-dt / 0.25))
        tighten += (tightenTarget - tighten) * kt

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch style {
        case .ring:
            marker.position = shown
            let s = 1 - 0.38 * tighten
            marker.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
            marker.opacity = Float(alpha)
            ring.lineWidth = 1.5 + tighten
        case .spotlight:
            let diag = hypot(size.width, size.height)
            let d = diag * 2
            spot.bounds = CGRect(x: 0, y: 0, width: d, height: d)
            spot.position = shown
            let inner = 120 / diag, outer = 300 / diag
            let dim = NSColor(srgbRed: 0.027, green: 0.035, blue: 0.043, alpha: 0.62).cgColor
            spot.colors = [NSColor.clear.cgColor, NSColor.clear.cgColor, dim, dim]
            spot.locations = [0, NSNumber(value: Double(inner)), NSNumber(value: Double(outer)), 1]
            spot.opacity = Float(alpha)
        case .off: break
        }
        CATransaction.commit()
    }
}
