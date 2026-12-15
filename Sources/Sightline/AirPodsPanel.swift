import SwiftUI
import SightlineKit
import SightlineUI

/// What the "Use AirPods" row says about the motion stream, in plain words.
enum AirPodsState {
    static func describe(enabled: Bool, headphones: HeadphoneState, diagnostics d: HeadphoneDiagnostics?) -> (text: String, tone: SLTone) {
        guard enabled else { return ("Off", .neutral) }
        switch headphones {
        case .unsupported: return ("Head motion from AirPods is not available on this Mac", .neutral)
        case .permissionDenied: return ("Motion access is off for Sightline", .warn)
        case .disconnected:
            // Connected to this Mac but silent: they switched to another device, which then owns the motion data.
            if d?.deviceConnected == true {
                return ("Your AirPods are playing from another device, such as your iPhone, so they send no motion here. Choose them as this Mac's sound output to bring them back.", .warn)
            }
            return ("Waiting for AirPods", .neutral)
        case .connected(let fused):
            guard let d else { return (fused ? "In use" : "Connected, lining up with the camera: turn your head a little", fused ? .ok : .accent) }
            if let gap = d.secondsSinceLastSample, gap > 2 {
                return (String(format: "Connected, but no motion for %.0f seconds", gap), .warn)
            }
            if d.aligned { return (String(format: "In use · %.0f samples/s", d.sampleRateHz), .ok) }
            return ("Connected, lining up with the camera: turn your head a little", .accent)
        }
    }
}

/// Compact live panel under the "Use AirPods" switch: a state line, and while AirPods are connected a
/// six-second chart of head turning speed from the AirPods and from the camera.
struct AirPodsPanel: View {
    let enabled: Bool
    let headphones: HeadphoneState
    let diagnostics: HeadphoneDiagnostics?
    let trace: [AirPodsTracePoint]

    private var connected: Bool { if case .connected = headphones { return true } else { return false } }

    var body: some View {
        let state = AirPodsState.describe(enabled: enabled, headphones: headphones, diagnostics: diagnostics)
        VStack(alignment: .leading, spacing: SLSpace.xs) {
            HintLine(text: state.text, tone: state.tone)
            if enabled, connected, let d = diagnostics {
                Text("Head turning speed, degrees per second. Turn your head and both lines should rise together.")
                    .font(SLFont.caption).foregroundStyle(SLColor.fog).fixedSize(horizontal: false, vertical: true)
                AirPodsChart(trace: trace)
                    .frame(height: 92)
                if let lag = d.lagMs {
                    Text(String(format: "Delay between AirPods and camera: about %.0f ms", lag))
                        .font(SLFont.caption).foregroundStyle(SLColor.fog)
                }
            }
        }
    }
}

/// Two traces over the last six seconds. The AirPods line is solid gold, the camera line dashed sage, and
/// each is named at its right end, so the chart reads without colour.
struct AirPodsChart: View {
    let trace: [AirPodsTracePoint]
    private let gutter: CGFloat = 86

    var body: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: 0, y: 6, width: size.width - gutter, height: size.height - 12)
            let top = max(40, ((trace.map { max($0.gyro, $0.camera) }.max() ?? 0) / 20).rounded(.up) * 20)
            let end = trace.last?.time ?? 0
            func point(_ t: TimeInterval, _ v: Double) -> CGPoint {
                CGPoint(x: plot.minX + plot.width * CGFloat(1 - (end - t) / LiveModel.traceSeconds),
                        y: plot.maxY - plot.height * CGFloat(min(v, top) / top))
            }
            // Baseline and half-way rule.
            for f in [0.0, 0.5, 1.0] {
                var rule = Path(); let y = plot.maxY - plot.height * f
                rule.move(to: CGPoint(x: plot.minX, y: y)); rule.addLine(to: CGPoint(x: plot.maxX, y: y))
                ctx.stroke(rule, with: .color(f == 0 ? SLColor.hairlineStrong : SLColor.hairline), lineWidth: 1)
            }
            ctx.draw(Text("\(Int(top))").font(SLFont.caption).foregroundColor(SLColor.fog),
                     at: CGPoint(x: plot.maxX - 3, y: plot.minY + 7), anchor: .trailing)
            guard trace.count > 1 else {
                ctx.draw(Text("Waiting for motion").font(SLFont.caption).foregroundColor(SLColor.fog),
                         at: CGPoint(x: plot.midX, y: plot.midY), anchor: .center)
                return
            }
            func line(_ value: KeyPath<AirPodsTracePoint, Double>, _ colour: Color, width: CGFloat, dash: [CGFloat]) {
                var p = Path()
                for (i, s) in trace.enumerated() {
                    let q = point(s.time, s[keyPath: value])
                    if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
                }
                ctx.stroke(p, with: .color(colour), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash))
            }
            line(\.camera, SLColor.ok, width: 1.5, dash: [4, 3])
            line(\.gyro, SLColor.accent, width: 2, dash: [])
            // Direct labels at the right end, pushed apart when the lines meet.
            let last = trace[trace.count - 1]
            var ya = point(last.time, last.gyro).y, yb = point(last.time, last.camera).y
            if abs(ya - yb) < 13 {
                let mid = (ya + yb) / 2
                if ya <= yb { ya = mid - 6.5; yb = mid + 6.5 } else { ya = mid + 6.5; yb = mid - 6.5 }
            }
            ctx.draw(Text(String(format: "AirPods %.0f", last.gyro)).font(SLFont.caption).foregroundColor(SLColor.accent),
                     at: CGPoint(x: plot.maxX + 8, y: ya), anchor: .leading)
            ctx.draw(Text(String(format: "Camera %.0f", last.camera)).font(SLFont.caption).foregroundColor(SLColor.ok),
                     at: CGPoint(x: plot.maxX + 8, y: yb), anchor: .leading)
        }
        .accessibilityLabel("Head turning speed from the AirPods and from the camera over the last six seconds")
    }
}
