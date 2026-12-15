import AppKit
import Foundation
import SightlineIntegrations

// Sightline                 runs the app with the real engine
// Sightline --mock          runs the app with a mock engine whose gaze follows the mouse
// Sightline --render <dir>  renders every window state and sheet to PNG, creates no windows, exits
// Sightline --selftest [seconds] [--out file.json]  runs the real engine and camera, prints a report, exits

let arguments = CommandLine.arguments

if let i = arguments.firstIndex(of: "--render") {
    let dir = i + 1 < arguments.count ? arguments[i + 1] : "renders"
    MainActor.assumeIsolated { renderAll(to: dir) }
    exit(0)
}

if let test = SelfTestVerdict.parse(arguments) {
    exit(MainActor.assumeIsolated { runSelfTest(seconds: test.seconds, out: test.out) })
}

// Settings saved under the old bundle id (dev.sightline.app) carry over once.
LegacyDefaults.migrateIfNeeded()

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let bundle = makeEngine(mock: arguments.contains("--mock"))
    let model = AppModel(bundle: bundle)
    let delegate = AppDelegate(model: model)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
