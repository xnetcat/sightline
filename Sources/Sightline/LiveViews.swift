import AVFoundation
import SwiftUI
import SightlineKit
import SightlineTypes
import SightlineUI

// The fast-moving drawings. Each is a Canvas inside a TimelineView that reads the engine feed directly,
// so only the canvas redraws at frame rate; the rest of the window updates at about 10 Hz.

struct LiveViewCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel

    var body: some View {
        Card("Camera", trailing: {
            Toggle("Show landmarks", isOn: $model.showLandmarks)
                .toggleStyle(SLToggleStyle()).font(SLFont.caption).foregroundStyle(SLColor.mist)
        }) {
            ZStack {
                Rectangle().fill(SLColor.ink)
                if let session = model.engine.captureSession, model.isTrackingActive {
                    CameraPreview(session: session) { UILog.write("dashboard camera \($0)") }
                } else {
                    PreviewPlaceholder(message: placeholderText)
                }
                if model.isTrackingActive {
                    PreviewOverlay(feed: model.feed, showLandmarks: model.showLandmarks)
                }
                ReticleCorners(arm: 14).stroke(SLColor.hairlineStrong, lineWidth: 1).padding(1)
            }
            .aspectRatio(model.cameraAspect, contentMode: .fit)
            .clipped()
            .onAppear { model.liveViewVisibilityChanged(true) }
            .onDisappear { model.liveViewVisibilityChanged(false) }
            Text(caption).font(SLFont.caption).foregroundStyle(SLColor.fog)
        }
    }

    private var placeholderText: String {
        switch model.phase {
        case .needsCameraPermission: return "Camera access is off"
        case .cameraUnavailable: return "No camera found"
        case .displayUnavailable: return "Built-in screen not available"
        case .engineFailed: return "Tracking did not load"
        case .starting: return "Starting the camera"
        default:
            if model.isTrackingActive { return model.isMock ? "Demo mode: no camera, simulated face" : "" }
            return "Camera is off"
        }
    }
    private var caption: String {
        model.isTrackingActive ? "Shown mirrored, like a mirror. Video stays on this Mac." : "Your camera image appears here once tracking starts."
    }
}

struct PreviewPlaceholder: View {
    let message: String
    var body: some View {
        ZStack {
            Ellipse().strokeBorder(SLColor.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                .frame(width: 96, height: 128).offset(y: -10)
            Text(message).font(SLFont.caption).foregroundStyle(SLColor.fog).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 14)
        }
    }
}

/// Face box, iris centres and (optionally) landmarks over the mirrored preview.
struct PreviewOverlay: View {
    let feed: LiveFeed
    let showLandmarks: Bool
    var body: some View {
        // The snapshot is handed to the canvas as a value on every tick. A canvas whose closure only
        // captures the feed object looks unchanged to SwiftUI from one tick to the next and is not redrawn.
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            PreviewOverlayCanvas(snapshot: feed.latest, showLandmarks: showLandmarks, tick: timeline.date)
        }
    }
}

private struct PreviewOverlayCanvas: View {
    let snapshot: EngineSnapshot
    let showLandmarks: Bool
    let tick: Date
    var body: some View {
        Canvas { ctx, size in
            let s = snapshot
            UILog.countOverlayDraw()
            // The preview is mirrored, the engine's coordinates are not: flip x.
            func map(_ p: CGPoint) -> CGPoint { CGPoint(x: (1 - p.x) * size.width, y: p.y * size.height) }
            if showLandmarks {
                var dots = Path()
                for p in s.landmarks {
                    let q = map(p)
                    dots.addRect(CGRect(x: q.x - 0.8, y: q.y - 0.8, width: 1.6, height: 1.6))
                }
                ctx.fill(dots, with: .color(SLColor.ok.opacity(0.85)))
            }
            if let b = s.faceBox {
                let r = CGRect(x: (1 - b.maxX) * size.width, y: b.minY * size.height, width: b.width * size.width, height: b.height * size.height)
                let tone = s.status == .eyesClosed ? SLColor.fog : SLColor.ok
                ctx.stroke(Path(roundedRect: r, cornerRadius: 3), with: .color(tone.opacity(0.35)), lineWidth: 1)
                ctx.stroke(ReticleCorners(arm: 10).path(in: r), with: .color(tone), lineWidth: 1.5)
            }
            for p in s.irisCenters {
                let q = map(p)
                ctx.stroke(Path(ellipseIn: CGRect(x: q.x - 5, y: q.y - 5, width: 10, height: 10)), with: .color(SLColor.accent), lineWidth: 1.2)
                ctx.fill(Path(ellipseIn: CGRect(x: q.x - 1.2, y: q.y - 1.2, width: 2.4, height: 2.4)), with: .color(SLColor.accent))
            }
        }
    }
}

/// A few lines of UI diagnostics next to the engine log, so preview problems can be read back afterwards.
enum UILog {
    private static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Sightline/ui.log")
    nonisolated(unsafe) private static var draws = 0
    nonisolated(unsafe) private static var windowStart = 0.0
    nonisolated(unsafe) private static var reports = 0
    nonisolated(unsafe) private static var lastLandmarkCount = -1

    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// Counts overlay redraws and reports the rate for the first few 5 s windows (main thread only).
    static func countOverlayDraw() {
        let now = ProcessInfo.processInfo.systemUptime
        if windowStart == 0 { windowStart = now }
        draws += 1
        if now - windowStart >= 5, reports < 6 {
            write(String(format: "camera overlay: %.1f redraws/s", Double(draws) / (now - windowStart)))
            reports += 1; draws = 0; windowStart = now
        } else if now - windowStart >= 5 { draws = 0; windowStart = now }
    }

    /// Logs when the number of landmarks arriving with snapshots changes (0 <-> 478).
    static func noteLandmarks(_ count: Int, wanted: Bool) {
        guard count != lastLandmarkCount else { return }
        lastLandmarkCount = count
        write("landmarks in snapshot: \(count) (show landmarks \(wanted ? "on" : "off"))")
    }
}

/// The screen drawn to scale with the live gaze point: raw is faint, smoothed is bright, a ring tightens during a fixation.
struct ScreenMiniature: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel

    var body: some View {
        let screen = model.engine.screen
        Card("Where you look", trailing: { legend }) {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                Canvas { ctx, size in draw(&ctx, size: size, screen: screen) }
            }
            .aspectRatio(screen.sizePoints.x / screen.sizePoints.y, contentMode: .fit)
            Text(caption).font(SLFont.caption).foregroundStyle(SLColor.mist)
        }
    }

    private var legend: some View {
        HStack(spacing: SLSpace.sm) {
            HStack(spacing: 5) {
                Circle().strokeBorder(SLColor.fog, lineWidth: 1).frame(width: 7, height: 7)
                Text("Raw").font(SLFont.caption).foregroundStyle(SLColor.fog)
            }
            HStack(spacing: 5) {
                Circle().fill(SLColor.accent).frame(width: 6, height: 6)
                Text("Smoothed").font(SLFont.caption).foregroundStyle(SLColor.mist)
            }
        }
    }

    private var caption: String {
        let s = live.snap
        guard model.isTrackingActive else { return "Shown when tracking is on. Drawn to the scale of your screen." }
        guard let g = s.gaze else { return "Waiting for a gaze estimate" }
        if s.status == .eyesClosed { return "Eyes closed: holding the last position" }
        if !g.onScreen { return "Looking off the screen" }
        if g.isFixation { return String(format: "Fixating for %.1f s", g.fixationDuration) }
        return "Moving"
    }

    private func draw(_ ctx: inout GraphicsContext, size: CGSize, screen: ScreenGeometry) {
        let frame = CGRect(origin: .zero, size: size)
        ctx.fill(Path(frame), with: .color(SLColor.ink))
        for f in [1.0 / 3, 2.0 / 3] {
            var p = Path()
            p.move(to: CGPoint(x: size.width * f, y: 0)); p.addLine(to: CGPoint(x: size.width * f, y: size.height))
            p.move(to: CGPoint(x: 0, y: size.height * f)); p.addLine(to: CGPoint(x: size.width, y: size.height * f))
            ctx.stroke(p, with: .color(SLColor.hairline), lineWidth: 1)
        }
        // Camera notch.
        let notch = CGRect(x: size.width / 2 - size.width * 0.045, y: 0, width: size.width * 0.09, height: max(3, size.height * 0.03))
        ctx.fill(Path(roundedRect: notch, cornerRadius: 2), with: .color(SLColor.hairlineStrong))
        ctx.stroke(Path(frame.insetBy(dx: 0.5, dy: 0.5)), with: .color(SLColor.hairlineStrong), lineWidth: 1)

        guard model.isTrackingActive, let g = model.feed.latest.gaze else { return }
        let k = size.width / screen.sizePoints.x
        func clamp(_ v: Vec2) -> CGPoint {
            CGPoint(x: min(max(v.x * k, 3), size.width - 3), y: min(max(v.y * k, 3), size.height - 3))
        }
        let closed = model.feed.latest.status == .eyesClosed
        let a = (g.onScreen && !closed) ? 1.0 : 0.35
        let raw = clamp(g.rawPoint), p = clamp(g.point)
        ctx.stroke(Path(ellipseIn: CGRect(x: raw.x - 3, y: raw.y - 3, width: 6, height: 6)), with: .color(SLColor.fog.opacity(a)), lineWidth: 1)
        var path = Path(); path.move(to: raw); path.addLine(to: p)
        ctx.stroke(path, with: .color(SLColor.fog.opacity(0.4 * a)), lineWidth: 0.5)
        if g.isFixation && !closed {
            let t = min(g.fixationDuration / 1.2, 1)
            let r = 16 - 9 * t
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                       with: .color(SLColor.accent.opacity(0.75)), lineWidth: 1)
        }
        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(SLColor.accent.opacity(a)))
    }
}
