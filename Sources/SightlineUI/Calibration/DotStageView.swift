import SwiftUI
import SightlineKit

/// The calibration target. A crisp 4 pt centre inside a ring that fills with progress while an
/// outer hairline contracts onto it. All feedback lives here; nothing else on screen moves.
public struct ReticleDot: View {
    let progress: Double
    let dimmed: Bool
    public init(progress: Double, dimmed: Bool = false) { self.progress = progress; self.dimmed = dimmed }

    public var body: some View {
        let p = min(max(progress, 0), 1)
        let outer = 34 - 13 * p
        ZStack {
            Circle().strokeBorder(SLColor.bone.opacity(0.26), lineWidth: 1)
                .frame(width: outer * 2, height: outer * 2)
            Circle().strokeBorder(SLColor.bone.opacity(0.14), lineWidth: 1)
                .frame(width: 36, height: 36)
            Circle().trim(from: 0, to: p)
                .stroke(SLColor.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 35, height: 35)
            // Four inward ticks aim the eye at the exact centre.
            ForEach(0..<4, id: \.self) { i in
                Rectangle().fill(SLColor.bone.opacity(0.4)).frame(width: 1, height: 5)
                    .offset(y: -13).rotationEffect(.degrees(Double(i) * 90))
            }
            Circle().fill(Color.white).frame(width: 4, height: 4)
        }
        .frame(width: 80, height: 80)
        .opacity(dimmed ? 0.55 : 1)
    }
}

/// Four short arcs around a head-sweep dot, one per head turn direction (screen left = the user's left).
/// Quiet hairlines until a direction is held; the one being held fills with the accent, a held one stays lit.
/// They sit outside the reticle so the eye can stay on the centre.
public struct HeadSweepMarks: View {
    let guidance: HeadSweepGuidance
    public init(_ guidance: HeadSweepGuidance) { self.guidance = guidance }

    static let radius: CGFloat = 52
    static let span: Double = 34

    public var body: some View {
        ZStack {
            ForEach(HeadTurnDirection.allCases, id: \.self) { d in mark(d) }
        }
        .frame(width: 2 * Self.radius + 8, height: 2 * Self.radius + 8)
        .allowsHitTesting(false)
    }

    /// Centre angle of a direction's arc, degrees clockwise from screen right (SwiftUI's y points down).
    private func angle(_ d: HeadTurnDirection) -> Double {
        switch d {
        case .right: return 0
        case .down: return 90
        case .left: return 180
        case .up: return 270
        }
    }

    private func arc(_ d: HeadTurnDirection, fraction: Double = 1) -> Path {
        let a = angle(d) - Self.span / 2
        var p = Path()
        p.addArc(center: CGPoint(x: Self.radius + 4, y: Self.radius + 4), radius: Self.radius,
                 startAngle: .degrees(a), endAngle: .degrees(a + Self.span * fraction), clockwise: false)
        return p
    }

    @ViewBuilder private func mark(_ d: HeadTurnDirection) -> some View {
        let done = guidance.done.contains(d)
        let active = guidance.current == d && !done
        let round = StrokeStyle(lineWidth: 1.5, lineCap: .round)
        if done {
            arc(d).stroke(SLColor.accent.opacity(0.8), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        } else {
            arc(d).stroke(SLColor.bone.opacity(active ? 0.42 : 0.16), style: round)
            if active && guidance.holding && guidance.holdFraction > 0 {
                arc(d, fraction: guidance.holdFraction)
                    .stroke(SLColor.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
    }
}

/// A small looping wireframe head: turns left, holds, turns right, holds, then the same up and down.
public struct HeadMotionGlyph: View {
    let fixedTime: Double?
    public init(time: Double? = nil) { fixedTime = time }

    public var body: some View {
        if let t = fixedTime { glyph(t) } else {
            TimelineView(.animation) { ctx in glyph(ctx.date.timeIntervalSinceReferenceDate) }
        }
    }

    private func glyph(_ t: Double) -> some View {
        // Four 2 s legs (left, right, up, down): 0.5 s out, 0.8 s held, 0.5 s back, 0.2 s at rest.
        let phase = t.truncatingRemainder(dividingBy: 8)
        let leg = Int(phase / 2), u = phase - Double(leg) * 2
        let e = u < 0.5 ? u / 0.5 : (u < 1.3 ? 1 : max(0, 1 - (u - 1.3) / 0.5))
        let out = e * e * (3 - 2 * e)
        let yaw = leg == 0 ? -0.62 * out : (leg == 1 ? 0.62 * out : 0)
        let pitch = leg == 2 ? -0.5 * out : (leg == 3 ? 0.5 * out : 0)
        return Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r: CGFloat = 20
            let line = GraphicsContext.Shading.color(SLColor.mist.opacity(0.7))
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: line, lineWidth: 1)
            let mw = 2 * r * abs(cos(yaw))
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - mw / 2, y: c.y - r, width: mw, height: 2 * r)),
                       with: .color(SLColor.mist.opacity(0.35)), lineWidth: 1)
            let eh = 2 * r * abs(cos(pitch))
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - eh / 2, width: 2 * r, height: eh)),
                       with: .color(SLColor.mist.opacity(0.35)), lineWidth: 1)
            let n = CGPoint(x: c.x + r * sin(yaw) * 0.95, y: c.y + r * sin(pitch) * 0.95)
            ctx.fill(Path(ellipseIn: CGRect(x: n.x - 2.5, y: n.y - 2.5, width: 5, height: 5)), with: .color(SLColor.accent))
        }
        .frame(width: 52, height: 52)
    }
}

/// One dot stage (fit, head sweep or validation): ink background, the dot, and a quiet caption beside it.
public struct DotStageView: View {
    let state: DotStageState
    let screenSize: CGSize
    let headTime: Double?
    public init(state: DotStageState, screenSize: CGSize, headTime: Double? = nil) {
        self.state = state; self.screenSize = screenSize; self.headTime = headTime
    }

    public static let hintText = "Look at the dot. Blink normally."
    public static let headSweepText = "Keep your eyes on the dot. Turn your head left, right, up and down, pausing briefly each way."

    public var body: some View {
        ZStack(alignment: .topLeading) {
            SLColor.ink
            ReticleDot(progress: state.progress, dimmed: state.phase != .collecting)
                .position(state.point)
            if state.kind == .headSweep {
                HeadSweepMarks(state.sweep ?? HeadSweepGuidance())
                    .opacity(state.phase == .collecting ? 1 : 0.55)
                    .position(state.point)
            }
            caption
        }
        .frame(width: screenSize.width, height: screenSize.height)
        .ignoresSafeArea()
    }

    @ViewBuilder private var caption: some View {
        if state.kind == .headSweep {
            let h: CGFloat = 130
            VStack(spacing: 10) {
                HeadMotionGlyph(time: headTime)
                Text(Self.headSweepText)
                    .font(SLFont.caption).foregroundStyle(SLColor.mist)
                    .multilineTextAlignment(.center).lineSpacing(3)
                    .frame(width: 330)
            }
            .frame(width: 340, height: h)
            // Clear of the turn marks around the dot (radius 52).
            .position(captionCentre(height: h, gap: 66))
        } else if state.showHint {
            Text(Self.hintText)
                .font(SLFont.caption).foregroundStyle(SLColor.mist)
                .frame(width: 300, height: 24)
                .position(captionCentre(height: 24, gap: 44))
        }
    }

    private func captionCentre(height: CGFloat, gap: CGFloat) -> CGPoint {
        let x = min(max(state.point.x, 160), screenSize.width - 160)
        let below = state.point.y < screenSize.height * 0.72
        let y = below ? state.point.y + gap + height / 2 : state.point.y - gap - height / 2
        return CGPoint(x: x, y: y)
    }
}
