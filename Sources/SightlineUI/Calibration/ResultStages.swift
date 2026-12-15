import SwiftUI
import SightlineKit

/// Plain-language reading of the validation error.
public struct CalibrationGrade: Equatable {
    public var title: String
    public var summary: String
    public var suggestion: String?
    public var tone: SLTone

    public init(degrees d: Double) {
        if d < 1.5 {
            title = "Excellent"; tone = .ok; suggestion = nil
            summary = "Your gaze lands within a few millimetres of where you look."
        } else if d < 2.5 {
            title = "Good"; tone = .ok; suggestion = nil
            summary = "Accurate enough for pointing at buttons and reading."
        } else if d < 4 {
            title = "Usable"; tone = .warn
            summary = "Fine for large targets, rough for small ones."
            suggestion = "Face a soft light and keep your head still, then recalibrate."
        } else {
            title = "Poor"; tone = .warn
            summary = "The estimate is too far off to rely on."
            suggestion = "Glare on glasses, dim light and moving during the dots are the usual causes. Fix one, then recalibrate."
        }
    }
}

/// Stage 5a: fitting the model.
public struct FittingView: View {
    let time: Double?
    public init(time: Double? = nil) { self.time = time }
    public var body: some View {
        VStack(spacing: SLSpace.lg) {
            if let t = time { arc(t) } else { TimelineView(.animation) { arc($0.date.timeIntervalSinceReferenceDate) } }
            Text("Fitting your gaze model").font(SLFont.title).foregroundStyle(SLColor.bone)
            Text("This takes a moment.").font(SLFont.body).foregroundStyle(SLColor.mist)
        }
    }
    private func arc(_ t: Double) -> some View {
        ZStack {
            Circle().strokeBorder(SLColor.hairline, lineWidth: 1)
            Circle().trim(from: 0, to: 0.28).stroke(SLColor.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(t * 220))
            Circle().fill(Color.white).frame(width: 4, height: 4)
        }
        .frame(width: 56, height: 56)
    }
}

/// Stage 5b: result with a to-scale map of validation targets and the mean predicted points.
public struct ResultsView: View {
    let summary: CalibrationSummary
    let screenSize: CGSize
    let onDone: () -> Void
    let onRecalibrate: () -> Void
    let onRefine: (() -> Void)?
    let refinedAlready: Bool

    public init(summary: CalibrationSummary, screenSize: CGSize, onDone: @escaping () -> Void,
                refinedAlready: Bool = false, onRefine: (() -> Void)? = nil, onRecalibrate: @escaping () -> Void) {
        self.summary = summary; self.screenSize = screenSize; self.onDone = onDone; self.onRecalibrate = onRecalibrate
        self.onRefine = onRefine; self.refinedAlready = refinedAlready
    }

    public var body: some View {
        let grade = CalibrationGrade(degrees: summary.accuracyDegrees)
        HStack(alignment: .center, spacing: 88) {
            VStack(alignment: .leading, spacing: SLSpace.lg) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Accuracy").font(SLFont.caption).foregroundStyle(SLColor.mist)
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(String(format: "%.2f", summary.accuracyDegrees)).font(SLFont.numeral(120)).foregroundStyle(SLColor.bone)
                        Text("°").font(SLFont.numeral(64)).foregroundStyle(SLColor.accent)
                    }
                    Text(String(format: "%.1f mm on the screen", summary.accuracyMM))
                        .font(SLFont.readout).foregroundStyle(SLColor.mist)
                    Text("Measured with your head held as it was during the dots.")
                        .font(SLFont.caption).foregroundStyle(SLColor.mist).padding(.top, 4)
                }
                VStack(alignment: .leading, spacing: SLSpace.xs) {
                    HStack(spacing: SLSpace.sm) {
                        Text(grade.title).font(SLFont.display(34)).foregroundStyle(SLColor.bone)
                        SLStatusPill(grade.tone == .ok ? "Ready to track" : "Needs attention", tone: grade.tone)
                    }
                    Text(grade.summary).font(SLFont.body).foregroundStyle(SLColor.mist)
                    if let s = grade.suggestion {
                        Text(s).font(SLFont.body).foregroundStyle(SLColor.bone).lineSpacing(3).padding(.top, 2)
                    }
                }
                .frame(maxWidth: 400, alignment: .leading)
                HStack(spacing: SLSpace.xl) {
                    SLMetricReadout("Steadiness", value: String(format: "%.2f", summary.precisionDegrees), unit: "°", size: .regular)
                    SLMetricReadout("Distance", value: String(format: "%.0f", summary.distanceMM / 10), unit: "cm", size: .regular)
                    SLMetricReadout("Targets", value: "\(summary.validation.count)", size: .regular)
                }
                HStack(spacing: SLSpace.sm) {
                    Button("Done", action: onDone).buttonStyle(SLPrimaryButtonStyle(emphasised: grade.tone == .ok))
                        .keyboardShortcut(.defaultAction)
                    if let onRefine { Button(refinedAlready ? "Refine more" : "Refine", action: onRefine).buttonStyle(SLSecondaryButtonStyle()) }
                    Button("Recalibrate", action: onRecalibrate).buttonStyle(SLSecondaryButtonStyle())
                }
            }
            VStack(alignment: .leading, spacing: SLSpace.xs) {
                ValidationMap(results: summary.validation, screenSize: screenSize, width: 600)
                HStack(spacing: SLSpace.md) {
                    legend(ring: true, "Where you were asked to look")
                    legend(ring: false, "Where the tracker thought you looked")
                }
            }
        }
        .padding(.horizontal, SLSpace.xxl)
    }

    private func legend(ring: Bool, _ text: String) -> some View {
        HStack(spacing: 6) {
            if ring { Circle().strokeBorder(SLColor.bone.opacity(0.8), lineWidth: 1).frame(width: 9, height: 9) }
            else { Circle().fill(SLColor.accent).frame(width: 5, height: 5).frame(width: 9, height: 9) }
            Text(text).font(SLFont.caption).foregroundStyle(SLColor.mist)
        }
    }
}

/// A miniature of the screen drawn to scale. Each validation target is a ring; a line runs to the
/// mean predicted point (gold).
public struct ValidationMap: View {
    let results: [CalibrationTargetResult]
    let screenSize: CGSize
    let width: CGFloat
    public init(results: [CalibrationTargetResult], screenSize: CGSize, width: CGFloat) {
        self.results = results; self.screenSize = screenSize; self.width = width
    }
    public var body: some View {
        let s = width / screenSize.width
        let h = screenSize.height * s
        Canvas { ctx, size in
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 8), with: .color(SLColor.graphite))
            // Camera notch and the 40 pt keep-out strip.
            let notchW = 200 * s
            ctx.fill(Path(roundedRect: CGRect(x: (size.width - notchW) / 2, y: -8, width: notchW, height: 32 * s + 8), cornerRadius: 5),
                     with: .color(SLColor.ink))
            var strip = Path(); strip.move(to: CGPoint(x: 0, y: 40 * s)); strip.addLine(to: CGPoint(x: size.width, y: 40 * s))
            ctx.stroke(strip, with: .color(SLColor.hairline), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
            for r in results {
                let t = CGPoint(x: r.target.x * s, y: r.target.y * s)
                let p = CGPoint(x: r.prediction.x * s, y: r.prediction.y * s)
                var line = Path(); line.move(to: t); line.addLine(to: p)
                ctx.stroke(line, with: .color(SLColor.bone.opacity(0.55)), lineWidth: 1)
                ctx.stroke(Path(ellipseIn: CGRect(x: t.x - 5, y: t.y - 5, width: 10, height: 10)), with: .color(SLColor.bone.opacity(0.85)), lineWidth: 1)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)), with: .color(SLColor.accent))
            }
            ctx.stroke(Path(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5), cornerRadius: 8),
                       with: .color(SLColor.hairlineStrong), lineWidth: 1)
        }
        .frame(width: width, height: h)
    }
}

/// Stage 5c: fitting failed.
public struct CalibrationErrorView: View {
    let message: String
    let onRetry: () -> Void
    let onClose: () -> Void
    public init(message: String, onRetry: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.message = message; self.onRetry = onRetry; self.onClose = onClose
    }
    public var body: some View {
        VStack(spacing: SLSpace.lg) {
            SLStatusPill("Calibration stopped", tone: .warn)
            Text("The calibration didn't finish").font(SLFont.display(38)).foregroundStyle(SLColor.bone)
            Text(message).font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(3)
                .multilineTextAlignment(.center).frame(width: 460)
            HStack(spacing: SLSpace.sm) {
                Button("Retry", action: onRetry).buttonStyle(SLPrimaryButtonStyle(emphasised: true)).keyboardShortcut(.defaultAction)
                Button("Close", action: onClose).buttonStyle(SLSecondaryButtonStyle())
            }
            .padding(.top, SLSpace.xs)
        }
    }
}
