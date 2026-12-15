import SwiftUI
import SightlineIntegrations
import SightlineKit
import SightlineUI

// MARK: - Camera geometry (lid sweep)

@MainActor
final class GeometryModel: ObservableObject {
    enum Phase { case idle, measuring(LidSweepStatus), done(CameraFOV), failed }
    @Published var phase: Phase = .idle
    @Published var fov: CameraFOV
    /// Why the last sweep had not completed, for the failure message.
    @Published var lastIssue: LidSweepIssue?
    let supported: Bool
    let trackingOn: Bool
    private let engine: any GazeEngine
    private var timer: Timer?

    init(engine: any GazeEngine, trackingOn: Bool) {
        self.engine = engine
        self.trackingOn = trackingOn
        fov = engine.cameraFOV
        supported = engine.supportsLidSweep
    }

    func begin() {
        engine.beginLidSweep()
        lastIssue = nil
        phase = .measuring(engine.lidSweepStatus() ?? LidSweepStatus(lidAngle: nil, angleSpan: 0, requiredSpan: 10, sampleCount: 0,
                                                                     faceVisible: false, headSteady: true, isSufficient: false,
                                                                     issue: .needsMoreTilt))
        timer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, case .measuring = self.phase, let s = self.engine.lidSweepStatus() else { return }
                self.phase = .measuring(s)
                self.lastIssue = s.issue
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func finish() {
        timer?.invalidate(); timer = nil
        if let result = engine.finishLidSweep() { fov = result; phase = .done(result) } else { phase = .failed }
    }

    func cancel() {
        timer?.invalidate(); timer = nil
        if case .measuring = phase { engine.cancelLidSweep() }
        phase = .idle
    }
}

/// Owns the sweep model for as long as the sheet is open.
struct GeometrySheetHost: View {
    @StateObject private var model: GeometryModel
    let onClose: () -> Void
    init(engine: any GazeEngine, trackingOn: Bool, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: GeometryModel(engine: engine, trackingOn: trackingOn))
        self.onClose = onClose
    }
    var body: some View {
        CameraGeometrySheet(model: model, onClose: onClose).onDisappear { model.cancel() }
    }
}

struct CameraGeometrySheet: View {
    @ObservedObject var model: GeometryModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: SLSpace.lg) {
            VStack(alignment: .leading, spacing: SLSpace.xs) {
                Text("Camera field of view").font(SLFont.display(30)).foregroundStyle(SLColor.bone)
                Text("Your Mac does not say how wide its camera sees, so Sightline measures it once. It uses this to judge how far away you sit.")
                    .font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline, spacing: SLSpace.md) {
                SLMetricReadout("Current value", value: String(format: "%.0f", model.fov.horizontalDegrees), unit: "°", size: .large)
                SLStatusPill(model.fov.source == .measured ? "Measured" : "Assumed", tone: model.fov.source == .measured ? .ok : .neutral)
            }
            Hairline()
            switch model.phase {
            case .idle: idle
            case .measuring(let s): measuring(s)
            case .done(let f): done(f)
            case .failed: failed
            }
        }
        .padding(SLSpace.xl)
        .frame(width: 540)
        .background(SLColor.ink)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var idle: some View {
        if !model.supported {
            Text("This Mac has no screen angle sensor, so Sightline keeps the standard value. Nothing to do here.")
                .font(SLFont.body).foregroundStyle(SLColor.mist)
        } else {
            HintLine(text: "A new value clears your calibration, so it is best to do this before you calibrate.", tone: .accent)
            if !model.trackingOn { HintLine(text: "Tracking must be running. Close this and press Start first.") }
            Text("Measuring takes about 20 seconds.").font(SLFont.caption).foregroundStyle(SLColor.fog)
        }
        buttons {
            if model.supported {
                Button("Measure") { model.begin() }.buttonStyle(SLPrimaryButtonStyle(emphasised: true)).slDisabled(!model.trackingOn)
            }
            Button("Close", action: onClose).buttonStyle(SLSecondaryButtonStyle())
        }
    }

    private func measuring(_ s: LidSweepStatus) -> some View {
        VStack(alignment: .leading, spacing: SLSpace.md) {
            Text("Hold the screen by its top edge first. Then, keeping your head still and your eyes on the screen, tilt it slowly back and forth through about 20°, two or three times.")
                .font(SLFont.body).foregroundStyle(SLColor.bone).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            SweepGauge(span: s.angleSpan, required: s.requiredSpan, done: s.isSufficient)
            HStack(alignment: .top, spacing: SLSpace.xl) {
                SLMetricReadout("Screen angle", value: s.lidAngle.map { String(format: "%.0f", $0) } ?? "—", unit: "°")
                SLMetricReadout("Estimate", value: s.estimateDegrees.map { String(format: "%.0f", $0) } ?? "—",
                                unit: s.estimateUncertaintyDegrees.map { String(format: "° ± %.1f", $0) } ?? "°")
                VStack(alignment: .leading, spacing: 6) {
                    HintLine(text: Self.hint(for: s), tone: Self.tone(for: s))
                    HintLine(text: "Passes \(min(s.passCount, s.requiredPasses)) of \(s.requiredPasses)",
                             tone: s.passCount >= s.requiredPasses ? .ok : .neutral)
                    Text("\(s.sampleCount) frames used, \(s.rejectedCount) left out").font(SLFont.caption).foregroundStyle(SLColor.fog)
                }
            }
            buttons {
                Button("Finish") { model.finish() }.buttonStyle(SLPrimaryButtonStyle(emphasised: s.isSufficient)).slDisabled(!s.isSufficient)
                Button("Cancel") { model.cancel() }.buttonStyle(SLSecondaryButtonStyle())
            }
        }
    }

    static func hint(for s: LidSweepStatus) -> String {
        switch s.issue {
        case nil: return "Ready. Press Finish, or keep tilting for a closer value."
        case .needsMoreTilt?: return String(format: "Tilt further: about %.0f° more.", max(1, s.requiredSpan - s.angleSpan))
        case .needsMorePasses?: return "Keep tilting back and forth."
        case .headMoved?: return "Your head moved. Keep it still and keep tilting."
        case .faceNotVisible?: return "Face not visible. Look at the screen."
        case .readingUnstable?: return "Readings disagree. Keep tilting slowly and steadily."
        }
    }

    static func tone(for s: LidSweepStatus) -> SLTone {
        switch s.issue {
        case nil: return .ok
        case .needsMoreTilt?, .needsMorePasses?: return .accent
        case .headMoved?, .faceNotVisible?, .readingUnstable?: return .warn
        }
    }

    private func done(_ f: CameraFOV) -> some View {
        VStack(alignment: .leading, spacing: SLSpace.md) {
            Text("Measured: \(String(format: "%.1f", f.horizontalDegrees))°").font(SLFont.display(24)).foregroundStyle(SLColor.bone)
            Text("If the value changed, your earlier calibration was cleared. Calibrate again to continue.")
                .font(SLFont.body).foregroundStyle(SLColor.mist).fixedSize(horizontal: false, vertical: true)
            buttons { Button("Done", action: onClose).buttonStyle(SLPrimaryButtonStyle(emphasised: true)) }
        }
    }

    private var failed: some View {
        VStack(alignment: .leading, spacing: SLSpace.md) {
            Text("That did not give a clear reading").font(SLFont.display(24)).foregroundStyle(SLColor.bone)
            Text(failureAdvice + " Your previous value was kept.")
                .font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            buttons {
                Button("Retry") { model.begin() }.buttonStyle(SLPrimaryButtonStyle(emphasised: true))
                Button("Close", action: onClose).buttonStyle(SLSecondaryButtonStyle())
            }
        }
    }

    private var failureAdvice: String {
        switch model.lastIssue {
        case .headMoved?: return "Your head moved during the sweep. Rest your elbows or lean back in the chair, keep your head still and tilt again."
        case .faceNotVisible?: return "Your face was not visible for long enough. Sit in front of the camera and keep looking at the screen."
        case .needsMoreTilt?: return "The screen was not tilted far enough. Tilt it through about 20°."
        default: return "Keep your head still, keep looking at the screen, and tilt it slowly back and forth two or three times."
        }
    }

    private func buttons<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: SLSpace.sm) { content() }.padding(.top, SLSpace.xs)
    }
}

/// Tilt covered so far against the tilt needed. The fill is gold while measuring: it is the live thing.
struct SweepGauge: View {
    let span: Double
    let required: Double
    let done: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let w = geo.size.width
                let full = max(required * 1.4, 1)
                ZStack(alignment: .leading) {
                    Rectangle().fill(SLColor.plate)
                    Rectangle().fill(done ? SLColor.ok : SLColor.accent).frame(width: w * CGFloat(min(span / full, 1)))
                    Rectangle().fill(SLColor.bone).frame(width: 1).offset(x: w * CGFloat(required / full))
                }
                .overlay(Rectangle().strokeBorder(SLColor.hairlineStrong, lineWidth: 1))
            }
            .frame(height: 8)
            HStack {
                Text(String(format: "%.0f° tilted", span)).font(SLFont.readout).foregroundStyle(SLColor.bone)
                Spacer()
                Text(String(format: "%.0f° needed", required)).font(SLFont.readout).foregroundStyle(SLColor.mist)
            }
        }
    }
}

// MARK: - Recording

struct RecordingSheet: View {
    let result: RecordingResult
    let onExport: (ExportKind) -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: SLSpace.lg) {
            VStack(alignment: .leading, spacing: SLSpace.xs) {
                Text("Where you looked").font(SLFont.display(30)).foregroundStyle(SLColor.bone)
                Text("Brighter areas are where your gaze rested longest. Drawn to the scale of your screen.")
                    .font(SLFont.body).foregroundStyle(SLColor.mist)
            }
            Image(nsImage: result.heatmap).resizable().interpolation(.high)
                .aspectRatio(result.session.screenWidth / max(result.session.screenHeight, 1), contentMode: .fit)
                .background(SLColor.graphite)
                .overlay(Rectangle().strokeBorder(SLColor.hairlineStrong, lineWidth: 1))
            HStack(spacing: SLSpace.xl) {
                SLMetricReadout("Duration", value: Self.time(result.duration))
                SLMetricReadout("Fixations", value: "\(result.fixationCount)")
                SLMetricReadout("Samples", value: "\(result.session.samples.count)")
            }
            HStack(spacing: SLSpace.sm) {
                Button("Export CSV") { onExport(.csv) }.buttonStyle(SLCompactButtonStyle())
                Button("Export JSON") { onExport(.json) }.buttonStyle(SLCompactButtonStyle())
                Button("Export PNG") { onExport(.png) }.buttonStyle(SLCompactButtonStyle())
                Spacer()
                Button("Done", action: onDone).buttonStyle(SLPrimaryButtonStyle(emphasised: false)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(SLSpace.xl)
        .frame(width: 640)
        .background(SLColor.ink)
        .preferredColorScheme(.dark)
    }

    static func time(_ s: Double) -> String {
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}
