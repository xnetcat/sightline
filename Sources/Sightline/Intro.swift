import SwiftUI
import SightlineKit
import SightlineUI

/// First run: three steps instead of an empty dashboard.
struct IntroView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel

    private var cameraDone: Bool { model.cameraAuthorized }
    private var measuredDone: Bool { model.fov.source == .measured }
    private var canMeasure: Bool { model.engine.supportsLidSweep }
    /// The first step that still needs doing; it gets the gold button.
    private var current: Int {
        if !cameraDone { return 1 }
        if canMeasure && !measuredDone { return 2 }
        return 3
    }

    var body: some View {
        HStack(alignment: .top, spacing: SLSpace.xl) {
            VStack(alignment: .leading, spacing: SLSpace.lg) {
                VStack(alignment: .leading, spacing: SLSpace.xs) {
                    Text("Set up Sightline").font(SLFont.display(40)).foregroundStyle(SLColor.bone)
                    Text("Three short steps, then your eyes can point at things. Video is processed on this Mac and nothing is sent anywhere. Images are only saved if you turn on the optional setting for calibration photos.")
                        .font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(2).frame(maxWidth: 440, alignment: .leading)
                }
                if let e = model.engineError {
                    Text(e).font(SLFont.readout).foregroundStyle(SLColor.warn).textSelection(.enabled)
                        .padding(SLSpace.sm).background(RoundedRectangle(cornerRadius: SLRadius.small).fill(SLColor.plate))
                }
                VStack(spacing: 0) {
                    step(1, "Allow the camera", "Sightline watches your eyes through the camera.", done: cameraDone) { cameraAction }
                    Hairline()
                    step(2, "Measure your camera", "Optional, about 20 seconds. Makes distance readings more accurate.",
                         done: measuredDone, skipped: !canMeasure && cameraDone,
                         note: canMeasure ? nil : "This Mac has no screen angle sensor, so it uses the standard value.") { measureAction }
                    Hairline()
                    step(3, "Calibrate", "Follow 22 dots with your eyes. It takes about two minutes.", done: false) { calibrateAction }
                }
                .frame(maxWidth: 520)
                Button("Skip setup and open the dashboard") { model.introDismissed = true }
                    .buttonStyle(SLSecondaryButtonStyle()).padding(.leading, -14)
            }
            LiveViewCard(model: model, live: live).frame(width: 380)
        }
    }

    @ViewBuilder private var cameraAction: some View {
        if model.phase == .needsCameraPermission {
            Button("Open Camera Settings") { model.openCameraSettings() }.buttonStyle(SLCompactButtonStyle(emphasised: current == 1))
        } else {
            Button("Allow camera") { model.startTracking() }.buttonStyle(SLCompactButtonStyle(emphasised: current == 1))
                .slDisabled(model.engineError != nil)
        }
    }
    @ViewBuilder private var measureAction: some View {
        Button("Measure") { model.sheet = .geometry }.buttonStyle(SLCompactButtonStyle(emphasised: current == 2))
            .slDisabled(!canMeasure || !model.isTrackingActive)
    }
    @ViewBuilder private var calibrateAction: some View {
        Button("Calibrate") { model.calibrate() }.buttonStyle(SLCompactButtonStyle(emphasised: current == 3))
            .slDisabled(!model.canCalibrate)
    }

    private func step<A: View>(_ n: Int, _ title: String, _ detail: String, done: Bool, skipped: Bool = false, note: String? = nil,
                               @ViewBuilder action: () -> A) -> some View {
        HStack(alignment: .top, spacing: SLSpace.md) {
            ZStack {
                Circle().strokeBorder(done ? SLColor.ok : (current == n ? SLColor.accent : SLColor.hairlineStrong), lineWidth: 1)
                if done { Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(SLColor.ok) }
                else { Text("\(n)").font(.system(size: 11, weight: .regular).monospacedDigit()).foregroundStyle(current == n ? SLColor.accent : SLColor.fog) }
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(SLFont.headline).foregroundStyle(skipped ? SLColor.fog : SLColor.bone)
                Text(detail).font(SLFont.caption).foregroundStyle(SLColor.mist).fixedSize(horizontal: false, vertical: true)
                if let note { Text(note).font(SLFont.caption).foregroundStyle(SLColor.fog).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: SLSpace.sm)
            if done { Text("Done").font(SLFont.caption).foregroundStyle(SLColor.ok) } else { action() }
        }
        .padding(.vertical, SLSpace.md)
    }
}
