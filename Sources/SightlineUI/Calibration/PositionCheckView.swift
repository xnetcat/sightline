import AVFoundation
import SwiftUI
import SightlineKit

/// Stage 1: is the user in a good place? Live readouts, a face-in-frame schematic and Start.
public struct PositionCheckView: View {
    let readout: PositionReadout
    let session: AVCaptureSession?
    let onStart: () -> Void
    let onCancel: () -> Void

    public init(readout: PositionReadout, session: AVCaptureSession?, onStart: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.readout = readout; self.session = session; self.onStart = onStart; self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: SLSpace.xl) {
            VStack(alignment: .leading, spacing: SLSpace.xs) {
                Text("Check your position").font(SLFont.display(44)).foregroundStyle(SLColor.bone)
                Text("Sit comfortably. Keep your head still while the dots appear, and follow each one with your eyes.")
                    .font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(3)
                    .frame(maxWidth: 520, alignment: .leading)
            }
            HStack(alignment: .top, spacing: SLSpace.xxl) {
                CameraFrameView(readout: readout, session: session).frame(width: 400, height: 300)
                checks.frame(width: 440)
            }
            HStack(spacing: SLSpace.sm) {
                Button("Start", action: onStart)
                    .buttonStyle(SLPrimaryButtonStyle(emphasised: readout.allPass))
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", action: onCancel).buttonStyle(SLSecondaryButtonStyle())
                Text(readout.allPass ? "Everything looks good." : "You can start anyway.")
                    .font(SLFont.caption).foregroundStyle(SLColor.fog).padding(.leading, SLSpace.xs)
            }
        }
        .padding(.horizontal, SLSpace.xxl)
    }

    private var checks: some View {
        let r = readout
        return VStack(spacing: 0) {
            CheckRow(label: "Face", value: r.faceFound ? "Found" : "Not found", state: r.faceCheck,
                     note: r.faceFound ? nil : "Look at the camera and keep your face in view.")
            Divider().overlay(SLColor.hairline)
            CheckRow(label: "Distance", value: r.distanceCM.map { String(format: "%.0f cm", $0) } ?? "–", state: r.distanceCheck,
                     note: distanceNote) { DistanceGauge(cm: r.distanceCM) }
            Divider().overlay(SLColor.hairline)
            CheckRow(label: "Position", value: centreValue, state: r.centreCheck, note: nil)
            Divider().overlay(SLColor.hairline)
            CheckRow(label: "Lighting", value: r.brightness.map { String(format: "%.0f%%", $0 * 100) } ?? "–", state: r.lightingCheck,
                     note: lightingNote)
            Divider().overlay(SLColor.hairline)
            CheckRow(label: "Screen angle", value: r.lidAngle.map { String(format: "%.0f°", $0) } ?? "No sensor", state: r.lidCheck,
                     note: r.lidCheck == .warn ? "Tilt the screen so you look slightly down at it." : nil)
            Divider().overlay(SLColor.hairline)
            CheckRow(label: "AirPods", value: airpodsValue, state: .unknown,
                     note: "Optional. AirPods steady the tracking when they are in.")
        }
    }

    private var distanceNote: String? {
        guard let d = readout.distanceCM, readout.faceFound else { return nil }
        if d < PositionReadout.idealDistanceCM.lowerBound { return "Too close. Move back a little." }
        if d > PositionReadout.idealDistanceCM.upperBound { return "Too far. Move closer." }
        return nil
    }
    private var centreValue: String {
        guard let o = readout.centreOffset else { return "–" }
        if o.x < -0.12 { return "Move right" }
        if o.x > 0.12 { return "Move left" }
        if o.y > 0.18 { return "Sit higher" }
        if o.y < -0.18 { return "Sit lower" }
        return "Centred"
    }
    private var lightingNote: String? {
        guard readout.faceFound, let b = readout.brightness else { return nil }
        if b < 0.3 { return "Too dark. Face a lamp or a window." }
        if b > 0.9 { return "Too bright. Move out of direct light." }
        return nil
    }
    private var airpodsValue: String {
        switch readout.headphones {
        case .connected(let fused): return fused ? "Connected" : "Aligning"
        case .disconnected: return "Not connected"
        case .permissionDenied: return "Not allowed"
        case .unsupported: return "Unavailable"
        }
    }
}

struct CheckRow<Extra: View>: View {
    let label: String
    let value: String
    let state: PositionReadout.Check
    let note: String?
    let extra: Extra
    init(label: String, value: String, state: PositionReadout.Check, note: String?, @ViewBuilder extra: () -> Extra) {
        self.label = label; self.value = value; self.state = state; self.note = note; self.extra = extra()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: SLSpace.sm) {
                glyph.frame(width: 14, height: 14)
                Text(label).font(SLFont.body).foregroundStyle(SLColor.bone)
                Spacer(minLength: 0)
                Text(value).font(SLFont.readout).foregroundStyle(state == .warn ? SLColor.warn : SLColor.mist)
            }
            extra.padding(.leading, 26)
            if let note {
                Text(note).font(SLFont.caption).foregroundStyle(state == .warn ? SLColor.warn.opacity(0.9) : SLColor.fog)
                    .padding(.leading, 26).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 11)
    }
    @ViewBuilder private var glyph: some View {
        switch state {
        case .ok:
            Canvas { c, s in
                var p = Path(); p.move(to: CGPoint(x: 2, y: 7.5)); p.addLine(to: CGPoint(x: 5.5, y: 11)); p.addLine(to: CGPoint(x: 12, y: 3.5))
                c.stroke(p, with: .color(SLColor.ok), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        case .warn:
            Canvas { c, s in
                var p = Path(); p.move(to: CGPoint(x: 3, y: 3)); p.addLine(to: CGPoint(x: 11, y: 11))
                p.move(to: CGPoint(x: 11, y: 3)); p.addLine(to: CGPoint(x: 3, y: 11))
                c.stroke(p, with: .color(SLColor.warn), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
        case .unknown:
            Circle().strokeBorder(SLColor.fog, lineWidth: 1).frame(width: 8, height: 8)
        }
    }
}
extension CheckRow where Extra == EmptyView {
    init(label: String, value: String, state: PositionReadout.Check, note: String?) {
        self.init(label: label, value: value, state: state, note: note) { EmptyView() }
    }
}

/// 30–90 cm scale with the 45–70 cm ideal band and a marker at the current distance.
struct DistanceGauge: View {
    let cm: Double?
    private let range = 30.0...90.0
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let x: (Double) -> CGFloat = { v in w * CGFloat((min(max(v, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound)) }
            let ideal = PositionReadout.idealDistanceCM
            ZStack(alignment: .topLeading) {
                Rectangle().fill(SLColor.hairlineStrong).frame(height: 1).offset(y: 8)
                Rectangle().fill(SLColor.ok.opacity(0.45)).frame(width: x(ideal.upperBound) - x(ideal.lowerBound), height: 3)
                    .offset(x: x(ideal.lowerBound), y: 7)
                ForEach([30, 45, 60, 70, 90], id: \.self) { v in
                    Rectangle().fill(SLColor.fog).frame(width: 1, height: 5).offset(x: x(Double(v)), y: 5)
                }
                if let cm {
                    Rectangle().fill(SLColor.bone).frame(width: 1.5, height: 13).offset(x: x(cm) - 0.75, y: 1)
                }
            }
        }
        .frame(height: 16)
    }
}

/// Schematic of the camera frame: where the face is now, and where it should be.
struct CameraFrameView: View {
    let readout: PositionReadout
    let session: AVCaptureSession?

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack {
                RoundedRectangle(cornerRadius: SLRadius.small).fill(SLColor.graphite)
                if let session {
                    CameraPreview(session: session).opacity(0.5)
                        .clipShape(RoundedRectangle(cornerRadius: SLRadius.small))
                }
                // Rule-of-thirds ticks and centre cross.
                Path { p in
                    p.move(to: CGPoint(x: w / 2 - 8, y: h * 0.45)); p.addLine(to: CGPoint(x: w / 2 + 8, y: h * 0.45))
                    p.move(to: CGPoint(x: w / 2, y: h * 0.45 - 8)); p.addLine(to: CGPoint(x: w / 2, y: h * 0.45 + 8))
                }.stroke(SLColor.fog, lineWidth: 1)
                // Ideal target region.
                RoundedRectangle(cornerRadius: 40)
                    .strokeBorder(SLColor.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                    .frame(width: w * 0.30, height: h * 0.54)
                    .position(x: w / 2, y: h * 0.45)
                if readout.faceFound, let b = readout.faceBox {
                    let ok = readout.centreCheck == .ok
                    let mx = (1 - b.midX) * w
                    let color = ok ? SLColor.ok : SLColor.warn
                    ZStack {
                        Ellipse().stroke(color, lineWidth: 1.5)
                        Rectangle().fill(color.opacity(0.6)).frame(width: 1, height: 10).offset(y: -5)
                    }
                    .frame(width: b.width * w, height: b.height * h)
                    .position(x: mx, y: b.midY * h)
                } else {
                    Text("No face in view").font(SLFont.caption).foregroundStyle(SLColor.fog)
                }
                ReticleCorners(arm: 16).stroke(SLColor.mist.opacity(0.8), lineWidth: 1)
            }
        }
    }
}
