import AppKit
import SwiftUI
import SightlineKit
import SightlineUI

// sightline-calibration-demo --render <dir>   renders every stage to PNG, no window
// sightline-calibration-demo                  runs the live flow against MockEngine in a full-screen window

let size = CGSize(width: 1512, height: 982)

func summary(degrees: Double, spread: CGFloat) -> CalibrationSummary {
    let f: [(CGFloat, CGFloat)] = [(0.15, 0.40), (0.85, 0.60), (0.40, 0.15), (0.60, 0.85), (0.38, 0.62), (0.62, 0.38)]
    let offs: [(CGFloat, CGFloat)] = [(0.8, -0.5), (-0.6, 0.9), (0.3, 0.7), (-0.9, -0.4), (0.5, -0.8), (-0.4, 0.3)]
    let mmPerPt = 301.8 / 1512.0
    let results = zip(f, offs).map { fr, o -> CalibrationTargetResult in
        let t = CGPoint(x: fr.0 * size.width, y: fr.1 * size.height)
        let p = CGPoint(x: t.x + o.0 * spread, y: t.y + o.1 * spread)
        let d = Double(hypot(p.x - t.x, p.y - t.y))
        return CalibrationTargetResult(target: t, prediction: p, errorDegrees: d * mmPerPt / 560 * 57.3, errorMM: d * mmPerPt)
    }
    return CalibrationSummary(date: Date(), accuracyDegrees: degrees, accuracyMM: degrees / 57.3 * 560, precisionDegrees: 0.31,
                              fitTargetCount: 13, sampleCount: 312, validation: results, lidAngle: 112, distanceMM: 560)
}

@MainActor func screenshot<V: View>(_ dir: String, _ name: String, flow: Double, _ view: V) {
    let content = CalibrationScreen(flow: flow, size: size) { view }
    let r = ImageRenderer(content: content)
    r.scale = 2
    guard let cg = r.cgImage else { print("failed: \(name)"); return }
    let rep = NSBitmapImageRep(cgImage: cg)
    let path = "\(dir)/\(name).png"
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("wrote \(path) (\(cg.width)x\(cg.height))")
}

@MainActor func renderAll(to dir: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let good = PositionReadout(faceFound: true, distanceMM: 580, faceBox: CGRect(x: 0.36, y: 0.2, width: 0.28, height: 0.46),
                               brightness: 0.52, lidAngle: 112, headphones: .connected(fused: true))
    let bad = PositionReadout(faceFound: true, distanceMM: 330, faceBox: CGRect(x: 0.5, y: 0.34, width: 0.4, height: 0.6),
                              brightness: 0.18, lidAngle: 142, headphones: .disconnected)
    screenshot(dir, "01-position-pass", flow: 0, PositionCheckView(readout: good, session: nil, onStart: {}, onCancel: {}))
    screenshot(dir, "02-position-fail", flow: 0, PositionCheckView(readout: bad, session: nil, onStart: {}, onCancel: {}))
    screenshot(dir, "03-fit-dot", flow: 0.3,
               DotStageView(state: DotStageState(kind: .fit, point: CGPoint(x: size.width * 0.25, y: size.height * 0.75), progress: 0.6), screenSize: size))
    screenshot(dir, "04-fit-dot-hint", flow: 0.3,
               DotStageView(state: DotStageState(kind: .fit, point: CGPoint(x: size.width * 0.94, y: size.height * 0.94), progress: 0.1, showHint: true), screenSize: size))
    screenshot(dir, "05-head-sweep", flow: 0.6,
               DotStageView(state: DotStageState(kind: .headSweep, point: CGPoint(x: size.width * 2 / 3, y: size.height * 2 / 3), progress: 0.45), screenSize: size, headTime: 1.0))
    screenshot(dir, "06-validation", flow: 0.8,
               DotStageView(state: DotStageState(kind: .validation, point: CGPoint(x: size.width * 0.4, y: size.height * 0.15), progress: 0.3), screenSize: size))
    screenshot(dir, "07-fitting", flow: 0.95, FittingView(time: 0.3))
    screenshot(dir, "08-results-good", flow: 1,
               ResultsView(summary: summary(degrees: 0.92, spread: 22), screenSize: size, onDone: {}, onRecalibrate: {}))
    screenshot(dir, "09-results-poor", flow: 1,
               ResultsView(summary: summary(degrees: 4.8, spread: 120), screenSize: size, onDone: {}, onRecalibrate: {}))
    screenshot(dir, "10-error", flow: 0.95,
               CalibrationErrorView(message: CalibrationError.notEnoughData.errorDescription ?? "", onRetry: {}, onClose: {}))
}

let args = CommandLine.arguments
_ = NSApplication.shared
MainActor.assumeIsolated {
    if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
        renderAll(to: args[i + 1])
    } else {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let engine = MockEngine()
        engine.start()
        let coordinator = CalibrationCoordinator(engine: engine)
        coordinator.present { summary in
            if let s = summary { print(String(format: "accuracy %.2f deg (%.1f mm)", s.accuracyDegrees, s.accuracyMM)) } else { print("cancelled") }
            engine.stop()
            NSApp.terminate(nil)
        }
        withExtendedLifetime(coordinator) { app.run() }
    }
}
