import SwiftUI
import SightlineKit

/// Everything the refine screen draws. Injected directly for offscreen rendering.
public struct RefineState: Equatable {
    public enum Phase: Equatable { case idle, settling, collecting, fitting }
    public var phase: Phase = .idle
    public var kind: CalibrationTarget.Kind = .fit
    /// The dot, display points.
    public var dot: CGPoint
    public var progress: Double = 0
    /// The live predicted gaze, display points. Nil when no face or eyes are found.
    public var gaze: CGPoint?
    /// Viewing distance, mm (for converting the on-screen distance to degrees).
    public var distanceMM: Double = 560
    public var mmPerPoint: Double
    public var addedCount: Int = 0
    public var accuracyDegrees: Double?
    /// The error at the spot just fixed, before and after the refit, degrees.
    public var lastBefore: Double?
    public var lastAfter: Double?
    public var message: String?
    public var messageIsError = false
    /// While a head-sweep point is collected: which turn directions are held so far.
    public var sweep: HeadSweepGuidance?
    /// True when refining is the step right after the dots: shows a short explanation until the first action.
    public var showLeadIn = false

    public init(dot: CGPoint, mmPerPoint: Double) { self.dot = dot; self.mmPerPoint = mmPerPoint }

    public var busy: Bool { phase != .idle }
    public var ringVisible: Bool { phase == .idle && gaze != nil }
    public var errorMM: Double? { gaze.map { Double(hypot($0.x - dot.x, $0.y - dot.y)) * mmPerPoint } }
    public var errorDegrees: Double? { errorMM.map { atan($0 / max(distanceMM, 1)) * 180 / .pi } }
}

/// The refine screen: one dot, the live prediction as a ring, a line between them, and a control strip.
public struct RefineStageView: View {
    let state: RefineState
    let screenSize: CGSize
    let onMove: (CGPoint) -> Void
    let onFix: () -> Void
    let onHead: () -> Void
    let onNext: () -> Void
    let onUndo: () -> Void
    let onDone: () -> Void

    public init(state: RefineState, screenSize: CGSize, onMove: @escaping (CGPoint) -> Void = { _ in },
                onFix: @escaping () -> Void = {}, onHead: @escaping () -> Void = {}, onNext: @escaping () -> Void = {},
                onUndo: @escaping () -> Void = {}, onDone: @escaping () -> Void = {}) {
        self.state = state; self.screenSize = screenSize; self.onMove = onMove; self.onFix = onFix
        self.onHead = onHead; self.onNext = onNext; self.onUndo = onUndo; self.onDone = onDone
    }

    static let stripHeight: CGFloat = 142
    private var stripWidth: CGFloat { min(880, screenSize.width - 96) }

    /// The strip sits at the bottom, and jumps to the top when the dot comes near it.
    private var stripAtTop: Bool {
        let bottom = CGRect(x: (screenSize.width - stripWidth) / 2, y: screenSize.height - 24 - Self.stripHeight,
                            width: stripWidth, height: Self.stripHeight)
        return bottom.insetBy(dx: -80, dy: -80).contains(state.dot)
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            SLColor.ink
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { onMove($0.location) })
            prediction.allowsHitTesting(false)
            ReticleDot(progress: state.progress, dimmed: state.phase == .settling || state.phase == .fitting)
                .position(state.dot)
                .animation(.easeInOut(duration: 0.35), value: state.dot)
                .allowsHitTesting(false)
            if state.kind == .headSweep && state.phase == .collecting {
                HeadSweepMarks(state.sweep ?? HeadSweepGuidance())
                    .position(state.dot)
            }
            if state.showLeadIn { leadIn.allowsHitTesting(false) }
            strip
                .position(x: screenSize.width / 2,
                          y: stripAtTop ? 52 + Self.stripHeight / 2 : screenSize.height - 24 - Self.stripHeight / 2)
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .ignoresSafeArea()
    }

    // MARK: lead-in

    /// Placed clear of the dot and the strip: above the strip's resting place, or below the top strip.
    private var leadIn: some View {
        VStack(alignment: .leading, spacing: SLSpace.xs) {
            Text("One last step").font(SLFont.display(30)).foregroundStyle(SLColor.bone)
            Text("The white dot is where you should look. The gold ring is where Sightline thinks you are looking. Fix any spot that is off until they match, then press Done.")
                .font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(3)
        }
        .frame(width: 520, alignment: .leading)
        .position(x: screenSize.width / 2, y: stripAtTop ? 52 + Self.stripHeight + 24 + 50 : 130)
    }

    // MARK: prediction ring and line

    private var prediction: some View {
        Canvas { ctx, _ in
            guard state.ringVisible, let g = state.gaze else { return }
            let r: CGFloat = 15
            let dx = state.dot.x - g.x, dy = state.dot.y - g.y
            let d = hypot(dx, dy)
            if d > r + 2 {
                var line = Path()
                line.move(to: CGPoint(x: g.x + dx / d * r, y: g.y + dy / d * r))
                line.addLine(to: state.dot)
                ctx.stroke(line, with: .color(SLColor.bone.opacity(0.5)), lineWidth: 1)
            }
            ctx.fill(Path(ellipseIn: CGRect(x: g.x - r, y: g.y - r, width: 2 * r, height: 2 * r)), with: .color(SLColor.accent.opacity(0.10)))
            ctx.stroke(Path(ellipseIn: CGRect(x: g.x - r, y: g.y - r, width: 2 * r, height: 2 * r)), with: .color(SLColor.accent), lineWidth: 2)
            ctx.fill(Path(ellipseIn: CGRect(x: g.x - 1.5, y: g.y - 1.5, width: 3, height: 3)), with: .color(SLColor.accent))
        }
    }

    // MARK: control strip

    private var strip: some View {
        VStack(alignment: .leading, spacing: SLSpace.sm) {
            HStack(alignment: .top, spacing: SLSpace.xl) {
                distanceMetric
                metric("Points added", value: "\(state.addedCount)")
                metric("Accuracy", value: state.accuracyDegrees.map { String(format: "%.2f°", $0) } ?? "—")
                if let b = state.lastBefore, let a = state.lastAfter {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("This spot, before and after").font(SLFont.caption).foregroundStyle(SLColor.mist)
                        HStack(spacing: 6) {
                            Text(String(format: "%.1f°", b)).foregroundStyle(SLColor.mist)
                            Text("to").font(SLFont.caption).foregroundStyle(SLColor.fog)
                            Text(String(format: "%.1f°", a)).foregroundStyle(SLColor.ok)
                        }
                        .font(SLFont.numeral(26))
                    }
                }
                Spacer(minLength: 0)
            }
            message.frame(height: 18, alignment: .leading)
            HStack(spacing: SLSpace.xs) {
                RefineButton("Fix this spot", key: "Space", action: onFix).disabled(state.busy)
                RefineButton("Teach head movement here", key: "H", action: onHead).disabled(state.busy)
                RefineButton("Next spot", key: "→", action: onNext).disabled(state.busy)
                RefineButton("Undo last", key: "⌘Z", action: onUndo).disabled(state.busy || state.addedCount == 0)
                Spacer(minLength: 0)
                RefineButton("Done", key: "Return", action: onDone).disabled(state.busy)
            }
            .opacity(state.busy ? 0.45 : 1)
        }
        .padding(SLSpace.md)
        .frame(width: stripWidth, height: Self.stripHeight, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: SLRadius.card).fill(SLColor.graphite))
        .overlay(RoundedRectangle(cornerRadius: SLRadius.card).strokeBorder(SLColor.hairlineStrong, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture {}   // clicks on the strip must not move the dot
    }

    private var distanceMetric: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Ring to dot").font(SLFont.caption).foregroundStyle(SLColor.mist)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if state.ringVisible, let deg = state.errorDegrees, let mm = state.errorMM {
                    Text(String(format: "%.1f°", deg)).font(SLFont.numeral(26)).foregroundStyle(SLColor.bone)
                    Text(String(format: "%.0f mm", mm)).font(SLFont.readout).foregroundStyle(SLColor.mist)
                } else {
                    Text("—").font(SLFont.numeral(26)).foregroundStyle(SLColor.fog)
                }
            }
        }
        .frame(width: 150, alignment: .leading)
    }

    private func metric(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(SLFont.caption).foregroundStyle(SLColor.mist)
            Text(value).font(SLFont.numeral(26)).foregroundStyle(SLColor.bone)
        }
        .frame(minWidth: 90, alignment: .leading)
    }

    @ViewBuilder private var message: some View {
        if let text = state.message {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if state.messageIsError { Circle().fill(SLColor.warn).frame(width: 5, height: 5).offset(y: -1) }
                Text(text).font(SLFont.caption).foregroundStyle(state.messageIsError ? SLColor.bone : SLColor.mist)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
        } else {
            Color.clear
        }
    }
}

/// A strip button with its key shown as a small engraved chip.
struct RefineButton: View {
    let title: String
    let key: String
    var filled = false
    let action: () -> Void
    init(_ title: String, key: String, filled: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.key = key; self.filled = filled; self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(SLFont.label)
                Text(key).font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(filled ? SLColor.onAccent.opacity(0.7) : SLColor.mist)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(filled ? SLColor.onAccent.opacity(0.4) : SLColor.hairlineStrong, lineWidth: 1))
            }
            .foregroundStyle(filled ? SLColor.onAccent : SLColor.bone)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: SLRadius.small).fill(filled ? SLColor.accent : .clear))
            .overlay(RoundedRectangle(cornerRadius: SLRadius.small).strokeBorder(filled ? .clear : SLColor.hairlineStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}
