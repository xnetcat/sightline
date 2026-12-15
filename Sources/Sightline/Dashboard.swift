import SwiftUI
import SightlineIntegrations
import SightlineKit
import SightlineTypes
import SightlineUI

extension StatusPhase {
    var pillText: String {
        switch self {
        case .stopped: return "Tracking off"
        case .needsCameraPermission: return "Needs camera access"
        case .cameraUnavailable: return "No camera"
        case .displayUnavailable: return "No built-in screen"
        case .engineFailed: return "Not loaded"
        case .starting: return "Starting"
        case .searching: return "Looking for you"
        case .trackingRough: return "Tracking, rough"
        case .trackingCalibrated: return "Tracking"
        case .eyesClosed: return "Eyes closed"
        }
    }
    var tone: SLTone {
        switch self {
        case .needsCameraPermission, .cameraUnavailable, .displayUnavailable, .engineFailed: return .warn
        case .trackingCalibrated: return .ok
        default: return .neutral
        }
    }
}

extension TrackingWarning {
    /// Plain-language hint, or nil for warnings shown elsewhere.
    var hint: String? {
        switch self {
        case .lowLight: return "Too dark: face a window or lamp"
        case .tooClose: return "Too close: sit a little further back"
        case .tooFar: return "Too far: move closer to the screen"
        case .offCenter: return "Off to the side: sit in front of the screen"
        case .headTurned: return "Head turned: face the screen"
        case .lidMoved: return nil   // shown in the calibration card
        }
    }
}

// MARK: - Window content

struct MainView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar(model: model, live: model.live)
            ScrollView {
                Group {
                    if model.showIntro { IntroView(model: model, live: model.live) }
                    else { DashboardView(model: model, live: model.live) }
                }
                .padding(SLSpace.lg)
            }
        }
        .background(SLColor.ink)
        .preferredColorScheme(.dark)
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .geometry:
                GeometrySheetHost(engine: model.engine, trackingOn: model.isTrackingActive, onClose: { model.sheet = nil })
            case .recording(let result):
                RecordingSheet(result: result, onExport: { model.export(result, as: $0) }, onDone: { model.sheet = nil })
            }
        }
    }
}

struct HeaderBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel
    var body: some View {
        HStack(spacing: SLSpace.md) {
            Text("Sightline").font(.system(size: 22, weight: .light, design: .serif)).foregroundStyle(SLColor.bone)
            Spacer()
            SLStatusPill(model.phase.pillText, tone: model.phase.tone)
            if model.engineError == nil {
                Button(model.isTrackingActive ? "Pause" : "Start") { model.toggleTracking() }
                    .buttonStyle(SLCompactButtonStyle())
            }
        }
        .padding(.leading, 84).padding(.trailing, SLSpace.lg)
        .frame(height: 52)
        .background(SLColor.ink)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

struct DashboardView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel

    var body: some View {
        VStack(alignment: .leading, spacing: SLSpace.lg) {
            StatusBanner(model: model, live: live)
            HStack(alignment: .top, spacing: SLSpace.lg) {
                VStack(spacing: SLSpace.lg) {
                    LiveViewCard(model: model, live: live)
                    ScreenMiniature(model: model, live: live)
                    ReadoutsCard(live: live, airPodsOn: model.useAirPods)
                }
                .frame(width: 380)
                VStack(spacing: SLSpace.lg) {
                    CalibrationCard(model: model, live: live)
                    FeaturesCard(model: model)
                    SettingsCard(model: model, live: live)
                }
            }
        }
    }
}

// MARK: - Status banner

struct StatusBanner: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel

    var body: some View {
        let phase = model.phase
        HStack(alignment: .center, spacing: SLSpace.lg) {
            VStack(alignment: .leading, spacing: SLSpace.xs) {
                Text(title(phase)).font(SLFont.display(30)).foregroundStyle(SLColor.bone)
                Text(message(phase)).font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 560, alignment: .leading)
                if case .engineFailed(let text) = phase {
                    Text(text).font(SLFont.readout).foregroundStyle(SLColor.warn).textSelection(.enabled)
                        .padding(SLSpace.sm).frame(maxWidth: 560, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: SLRadius.small).fill(SLColor.plate))
                }
                let hints = live.snap.warnings.compactMap(\.hint).sorted()
                if phase.isRunning, !hints.isEmpty {
                    VStack(alignment: .leading, spacing: 4) { ForEach(hints, id: \.self) { HintLine(text: $0) } }.padding(.top, 2)
                }
                if let e = model.lastError { HintLine(text: e) }
                if let issue = live.snap.profileIssue { HintLine(text: issue.message) }
            }
            Spacer(minLength: SLSpace.md)
            action(phase)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .slCard(padding: SLSpace.lg)
        .overlay(alignment: .leading) {
            Rectangle().fill(phase.tone == .warn ? SLColor.warn : (phase == .trackingRough ? SLColor.accent : Color.clear))
                .frame(width: 2).padding(.vertical, 1)
        }
    }

    private func title(_ p: StatusPhase) -> String {
        switch p {
        case .stopped: return "Tracking is off"
        case .needsCameraPermission: return "Allow the camera"
        case .cameraUnavailable: return "Camera not available"
        case .displayUnavailable: return "Built-in screen not available"
        case .engineFailed: return "Tracking could not load"
        case .starting: return "Starting the camera"
        case .searching: return "Looking for your face"
        case .trackingRough: return "Tracking, but rough"
        case .trackingCalibrated: return "Tracking"
        case .eyesClosed: return "Eyes closed"
        }
    }

    private func message(_ p: StatusPhase) -> String {
        switch p {
        case .stopped: return "Press Start and Sightline finds your face and follows your eyes. Video is processed on this Mac and never sent anywhere."
        case .needsCameraPermission: return "Sightline needs the camera to see your eyes. Open System Settings, switch Sightline on under Camera, then press Start."
        case .cameraUnavailable:
            return live.snap.cameraIssue?.message ?? "The camera is missing or another app is using it. Close apps that use the camera, then try again."
        case .displayUnavailable:
            return "Sightline follows your eyes on this Mac's own screen, and that screen is not available now. Open the lid, or switch the built-in screen back on. Tracking continues when it returns."
        case .engineFailed: return "Sightline could not start its tracking engine, so nothing that needs tracking will work. Reinstall the app, or share the reason below if you ask for help."
        case .starting: return "This takes a moment."
        case .searching: return "Sit in front of the screen at about an arm's length, with light on your face."
        case .trackingRough: return "Tracking works but is rough until you calibrate. Expect it to be off by a few centimetres. Calibrating takes about two minutes."
        case .trackingCalibrated:
            if let c = live.snap.calibration {
                return String(format: "Accurate to about %.1f° (%.0f mm on the screen), %@.", c.accuracyDegrees, c.accuracyMM,
                              CalibrationGrade(degrees: c.accuracyDegrees).title.lowercased())
            }
            return "Sightline is following your eyes."
        case .eyesClosed: return "Sightline holds the last position until you open your eyes."
        }
    }

    @ViewBuilder private func action(_ p: StatusPhase) -> some View {
        switch p {
        case .stopped:
            Button("Start") { model.startTracking() }.buttonStyle(SLPrimaryButtonStyle(emphasised: live.snap.calibration == nil))
        case .needsCameraPermission:
            VStack(alignment: .trailing, spacing: SLSpace.xs) {
                Button("Open Camera Settings") { model.openCameraSettings() }.buttonStyle(SLPrimaryButtonStyle(emphasised: true))
                Button("Try again") { model.startTracking() }.buttonStyle(SLSecondaryButtonStyle())
            }
        case .cameraUnavailable, .displayUnavailable:
            Button("Try again") { model.startTracking() }.buttonStyle(SLPrimaryButtonStyle(emphasised: true))
        case .trackingRough:
            Button("Calibrate") { model.calibrate() }.buttonStyle(SLPrimaryButtonStyle(emphasised: true))
        default:
            EmptyView()
        }
    }
}

// MARK: - Readouts

struct ReadoutsCard: View {
    @ObservedObject var live: LiveModel
    var airPodsOn = false
    var body: some View {
        let s = live.snap
        let running = s.status != .stopped && s.status != .needsCameraPermission && s.status != .cameraUnavailable
        Card("Readouts") {
            VStack(spacing: 0) {
                ValueRow(label: "Distance from screen", value: running ? (s.distanceMM.map { String(format: "%.0f cm", $0 / 10) } ?? "—") : "—")
                Hairline()
                ValueRow(label: "Head turn", value: deg(s.headYawPitchRoll?.x, running))
                Hairline()
                ValueRow(label: "Head nod", value: deg(s.headYawPitchRoll?.y, running))
                Hairline()
                ValueRow(label: "Head tilt", value: deg(s.headYawPitchRoll?.z, running))
                Hairline()
                ValueRow(label: "Screen angle", value: s.lidAngle.map { String(format: "%.0f°", $0) } ?? "No sensor",
                         note: s.lidAngle == nil ? "This Mac does not report its screen angle." : nil)
                Hairline()
                let waitingForAirPods = airPodsOn && s.headphones == .disconnected
                let onAnotherDevice = waitingForAirPods && s.headphoneDiagnostics?.deviceConnected == true
                ValueRow(label: "AirPods", value: onAnotherDevice ? "On another device" : waitingForAirPods ? "Waiting for AirPods" : airPods(s.headphones), tone: nil,
                         note: onAnotherDevice
                            ? "They switched to another device, such as your iPhone. Choose them as this Mac's sound output and tracking picks them up again."
                            : waitingForAirPods
                            ? "Put your AirPods in your ears and connect them to this Mac. Tracking picks them up again by itself within a few seconds."
                            : "Optional. When your AirPods are in, they steady the tracking as you move your head.")
                Hairline()
                ValueRow(label: "Frame rate", value: running ? String(format: "%.0f per second", s.fps) : "—")
                Hairline()
                ValueRow(label: "Delay", value: running ? String(format: "%.0f ms", s.latencyMs) : "—")
            }
        }
    }
    private func deg(_ v: Double?, _ running: Bool) -> String { running ? (v.map { String(format: "%+.0f°", $0) } ?? "—") : "—" }
    private func airPods(_ h: HeadphoneState) -> String {
        switch h {
        case .unsupported: return "Not supported"
        case .permissionDenied: return "Motion access off"
        case .disconnected: return "Not connected"
        case .connected(let fused): return fused ? "Connected" : "Connected, aligning"
        }
    }
}

// MARK: - Calibration

struct CalibrationCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel

    var body: some View {
        let s = live.snap
        Card("Calibration") {
            if let c = s.calibration {
                HStack(alignment: .top, spacing: SLSpace.xl) {
                    VStack(alignment: .leading, spacing: 0) {
                        SLMetricReadout("Accuracy", value: String(format: "%.2f", c.accuracyDegrees), unit: "°", size: .large)
                        Text(String(format: "%.1f mm on the screen", c.accuracyMM)).font(SLFont.readout).foregroundStyle(SLColor.mist)
                    }
                    VStack(alignment: .leading, spacing: SLSpace.sm) {
                        SLMetricReadout("Steadiness", value: String(format: "%.2f", c.precisionDegrees), unit: "°")
                        Text("Calibrated " + Self.dateText(c.date)).font(SLFont.caption).foregroundStyle(SLColor.fog)
                    }
                }
                Text(CalibrationGrade(degrees: c.accuracyDegrees).summary).font(SLFont.caption).foregroundStyle(SLColor.mist)
                Text("Accuracy is how close the estimate lands to where you look. Steadiness is how little it wobbles when you hold your gaze.")
                    .font(SLFont.caption).foregroundStyle(SLColor.fog).fixedSize(horizontal: false, vertical: true)
                if s.warnings.contains(.lidMoved) {
                    HintLine(text: "Screen angle changed since calibration. Recalibrate for the best accuracy.")
                }
            } else {
                Text("Not calibrated").font(SLFont.display(26)).foregroundStyle(SLColor.bone)
                Text("Tracking works but is rough until you calibrate. Follow 22 dots with your eyes while sitting where you normally work. It takes about two minutes.")
                    .font(SLFont.body).foregroundStyle(SLColor.mist).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: SLSpace.sm) {
                let uncal = s.calibration == nil
                let attention = s.warnings.contains(.lidMoved)
                Button(uncal ? "Calibrate" : "Recalibrate") { model.calibrate() }
                    .buttonStyle(SLPrimaryButtonStyle(emphasised: uncal || attention))
                    .slDisabled(!model.canCalibrate)
                if !uncal {
                    Button("Check accuracy") { model.calibrate(checkOnly: true) }
                        .buttonStyle(SLSecondaryButtonStyle()).slDisabled(!model.canCalibrate)
                    Button("Refine calibration") { model.refineCalibration() }
                        .buttonStyle(SLSecondaryButtonStyle()).slDisabled(!model.canRefine)
                }
                if !model.canCalibrate {
                    Text(model.engineError != nil ? "Tracking did not load" : "Start tracking first").font(SLFont.caption).foregroundStyle(SLColor.fog)
                }
            }
        }
    }

    static func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium; f.timeStyle = .short
        return f.string(from: d)
    }
}

// MARK: - Features

struct FeaturesCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Card("Features") {
            VStack(spacing: 0) {
                overlayRow
                Hairline()
                cursorRow
                Hairline()
                streamRow
                Hairline()
                learnRow
                Hairline()
                recordingRow
            }
        }
    }

    private var overlayRow: some View {
        FeatureRow("Gaze overlay", "Draws a marker on your screen where you are looking.") {
            SLSegmented(selection: $model.overlayStyle,
                        options: [(.off, "Off"), (.ring, "Ring"), (.spotlight, "Spotlight")]).frame(width: 260)
        } detail: {
            if model.overlayStyle == .spotlight {
                Text("Spotlight dims everything except a soft circle around your gaze.").font(SLFont.caption).foregroundStyle(SLColor.fog)
            }
        }
    }

    private var cursorRow: some View {
        FeatureRow("Cursor control", "Moves the mouse pointer to where you look.") {
            SLSegmented(selection: $model.cursorMode,
                        options: CursorMode.allCases.map { ($0, $0.title) }).frame(width: 270)
        } detail: {
            switch model.cursorMode {
            case .off: EmptyView()
            case .teleportOnHotkey:
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("Press").font(SLFont.caption).foregroundStyle(SLColor.mist)
                        Text(model.hotKeyText).font(SLFont.readout).foregroundStyle(SLColor.bone)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(SLColor.hairlineStrong, lineWidth: 1))
                        Text("and the pointer jumps to your gaze.").font(SLFont.caption).foregroundStyle(SLColor.mist)
                    }
                    if model.hotKeyRegistered { HintLine(text: "Shortcut is ready", tone: .ok) }
                    else { HintLine(text: "Another app already uses this shortcut, so it is not active.") }
                }
            case .assistOnMouseMove:
                Text("When you start moving the mouse after a pause, the pointer first jumps to where you are looking.")
                    .font(SLFont.caption).foregroundStyle(SLColor.mist).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var streamRow: some View {
        FeatureRow("Data stream for other apps", "Lets other programs on this Mac read your gaze position live.") {
            Toggle("", isOn: $model.streamEnabled).toggleStyle(SLToggleStyle()).labelsHidden()
        } detail: {
            if model.streamEnabled {
                VStack(alignment: .leading, spacing: SLSpace.sm) {
                    if let e = model.streamError {
                        HStack(alignment: .firstTextBaseline, spacing: SLSpace.sm) {
                            HintLine(text: e)
                            Spacer(minLength: SLSpace.sm)
                            Button("Try again") { model.retryStream() }.buttonStyle(SLCompactButtonStyle())
                        }
                    } else if model.streamRunning {
                        HStack(spacing: SLSpace.sm) {
                            Text(model.streamAddress).font(SLFont.readout).foregroundStyle(SLColor.bone).textSelection(.enabled)
                            Button("Copy") { model.copyStreamAddress() }.buttonStyle(SLCompactButtonStyle())
                            Spacer()
                            HintLine(text: model.serverClients == 1 ? "1 app connected" : "\(model.serverClients) apps connected",
                                     tone: model.serverClients > 0 ? .ok : .neutral)
                        }
                    }
                    HStack(spacing: SLSpace.sm) {
                        Text("Port").font(SLFont.caption).foregroundStyle(SLColor.mist)
                        portField
                            .font(SLFont.readout).foregroundStyle(SLColor.bone).frame(width: 56, alignment: .leading)
                            .padding(.horizontal, 6).padding(.vertical, 4)
                            .overlay(RoundedRectangle(cornerRadius: SLRadius.small).strokeBorder(SLColor.hairlineStrong, lineWidth: 1))
                        Spacer()
                        SLSegmented(selection: $model.originPolicy,
                                    options: [(.localOnly, "Local pages only"), (.any, "Any website")]).frame(width: 270)
                    }
                    if model.originPolicy == .any {
                        HintLine(text: "Any website you open in a browser can read where you look.")
                    } else {
                        Text("Only pages running on this Mac, and other apps, can connect.").font(SLFont.caption).foregroundStyle(SLColor.fog)
                    }
                }
            }
        }
    }

    /// Offscreen renders cannot draw a native text field (they show a "not allowed" sign), so renders show the number.
    @ViewBuilder private var portField: some View {
        if model.isFixture {
            Text(String(model.streamPort))
        } else {
            TextField("", value: Binding(get: { model.streamPort }, set: { model.streamPort = min(max($0, 1024), 65535) }),
                      format: .number.grouping(.never))
                .textFieldStyle(.plain)
        }
    }

    private var learnRow: some View {
        FeatureRow("Learn from clicks", "Each click tells Sightline where you were looking, so accuracy improves as you work. This means Sightline notices your mouse clicks anywhere on this Mac. Switch it off if you would rather it did not.") {
            Toggle("", isOn: Binding(get: { model.clickLearning }, set: { model.clickLearning = $0 }))
                .toggleStyle(SLToggleStyle()).labelsHidden()
        }
    }

    private var recordingRow: some View {
        FeatureRow("Recording", "Records where you look, then shows a heatmap you can export.") {
            if model.isRecording {
                Button("Stop recording") { model.toggleRecording() }.buttonStyle(SLCompactButtonStyle(emphasised: true))
            } else {
                Button("Start recording") { model.toggleRecording() }.buttonStyle(SLCompactButtonStyle())
                    .slDisabled(!model.isTrackingActive)
            }
        } detail: {
            if model.isRecording, let start = model.recordingStarted {
                TimelineView(.periodic(from: start, by: 1)) { ctx in
                    let t = Int(ctx.date.timeIntervalSince(start))
                    HintLine(text: String(format: "Recording %d:%02d, %d samples", t / 60, t % 60, model.recordingSamples), tone: .accent)
                }
            }
        }
    }
}

// MARK: - Settings

struct SettingsCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var live: LiveModel

    var body: some View {
        Card("Settings") {
            VStack(spacing: 0) {
                FeatureRow("Smoothing", "Higher is steadier but slower to follow. Lower reacts faster but jitters more.") {
                    EmptyView()
                } detail: {
                    VStack(spacing: 2) {
                        SLSlider(value: Binding(get: { model.smoothing }, set: { model.smoothing = $0 }))
                        HStack {
                            Text("Quick").font(SLFont.caption).foregroundStyle(SLColor.fog)
                            Spacer()
                            Text("Steady").font(SLFont.caption).foregroundStyle(SLColor.fog)
                        }
                    }
                }
                Hairline()
                FeatureRow("Use AirPods", "Optional. Steadies tracking when your AirPods are in your ears.") {
                    Toggle("", isOn: Binding(get: { model.useAirPods }, set: { model.useAirPods = $0 }))
                        .toggleStyle(SLToggleStyle()).labelsHidden()
                } detail: {
                    AirPodsPanel(enabled: model.useAirPods, headphones: live.snap.headphones,
                                 diagnostics: live.snap.headphoneDiagnostics, trace: live.airPodsTrace)
                }
                Hairline()
                FeatureRow("Camera field of view",
                           "How wide your camera sees. Used to judge distance. Currently \(Int(model.fov.horizontalDegrees.rounded()))°, \(model.fov.source == .measured ? "measured on this Mac" : "assumed").") {
                    Button(model.fov.source == .measured ? "Details" : "Measure") { model.sheet = .geometry }.buttonStyle(SLCompactButtonStyle())
                        .slDisabled(model.engineError != nil)
                }
                Hairline()
                resetRow
                Hairline()
                FeatureRow("Keep calibration photos",
                           "Off by default. When on, Sightline saves small pictures of your face from each calibration, so you can compare how well different tracking versions work on your own data. They stay on this Mac, take about 50 MB per calibration, and only the newest 3 are kept.") {
                    Toggle("", isOn: Binding(get: { model.keepCalibrationPatches }, set: { model.keepCalibrationPatches = $0 }))
                        .toggleStyle(SLToggleStyle()).labelsHidden()
                }
                if model.logURL != nil {
                    Hairline()
                    FeatureRow("Diagnostics log", "Shows the log file in Finder. Useful if you need to report a problem.") {
                        Button("Reveal in Finder") { model.revealLog() }.buttonStyle(SLCompactButtonStyle())
                    }
                }
            }
        }
    }

    @ViewBuilder private var resetRow: some View {
        if model.confirmingReset {
            FeatureRow("Forget your calibration?", "Tracking carries on, but it will be rough until you calibrate again.") {
                HStack(spacing: SLSpace.xs) {
                    Button("Reset") { model.resetCalibration() }.buttonStyle(SLCompactButtonStyle())
                        .overlay(RoundedRectangle(cornerRadius: SLRadius.small).strokeBorder(SLColor.warn, lineWidth: 1))
                    Button("Keep it") { model.confirmingReset = false }.buttonStyle(SLCompactButtonStyle())
                }
            }
        } else {
            FeatureRow("Reset calibration", "Forgets your personal calibration and goes back to the rough, uncalibrated model.") {
                Button("Reset…") { model.confirmingReset = true }.buttonStyle(SLCompactButtonStyle())
                    .slDisabled(live.snap.calibration == nil)
            }
        }
    }
}
