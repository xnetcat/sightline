import AppKit
import AVFoundation
import Foundation
import SightlineIntegrations
import SightlineKit
import SightlineTypes

// `Sightline --selftest [seconds] [--out file.json]`
// Runs the real engine with the real camera for a few seconds, prints what happened and exits.
// It saves no images, sends nothing anywhere, and never touches the saved profile or settings: the engine runs in
// read-only mode (it only appends to its log). A watchdog ends the process if the test overruns its hard deadline.

@MainActor
func runSelfTest(seconds: Double, out: String?) -> Int32 {
    _ = NSApplication.shared
    let wallStart = Date()
    var report: [String: Any] = [:]
    let info = Bundle.main.infoDictionary ?? [:]
    report["appVersion"] = (info["CFBundleShortVersionString"] as? String) ?? "unknown (not run from an app bundle)"
    report["appBuild"] = (info["CFBundleVersion"] as? String) ?? "unknown"
    report["bundleID"] = Bundle.main.bundleIdentifier ?? "unknown (not run from an app bundle)"
    report["requestedSeconds"] = seconds
    report["osVersion"] = ProcessInfo.processInfo.operatingSystemVersionString

    // Hard deadline: whatever the camera or the engine do, the process ends.
    let watchdog = DispatchSource.makeTimerSource(queue: .global())
    let deadline = SelfTestVerdict.hardDeadline(seconds: seconds)
    watchdog.schedule(deadline: .now() + deadline)
    watchdog.setEventHandler { @Sendable in
        let text = "verdict: self-test timed out after \(Int(deadline)) seconds\nexitCode: \(SelfTestExit.notSane.rawValue)\n"
        FileHandle.standardOutput.write(Data(text.utf8))
        if let out, let data = try? JSONSerialization.data(withJSONObject: ["verdict": "self-test timed out", "exitCode": Int(SelfTestExit.notSane.rawValue),
                                                                            "hardDeadlineSeconds": deadline], options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: out), options: .atomic)
        }
        exit(SelfTestExit.notSane.rawValue)
    }
    watchdog.resume()

    func finish(_ code: SelfTestExit) -> Int32 {
        watchdog.cancel()
        report["exitCode"] = Int(code.rawValue)
        report["verdict"] = ["ok", "frame rate too low or no frames", "camera permission not granted",
                             "camera unavailable", "engine could not be created"][Int(code.rawValue)]
        report["wallSeconds"] = Date().timeIntervalSince(wallStart)
        print(summaryText(report))
        if let out {
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                do { try data.write(to: URL(fileURLWithPath: out), options: .atomic); print("report: \(out)") }
                catch { FileHandle.standardError.write(Data("could not write \(out): \(error.localizedDescription)\n".utf8)) }
            }
        }
        return code.rawValue
    }

    // Without the app's Info.plist the system ends the process the moment the engine asks for head motion,
    // before any report could be written. Say so instead of crashing.
    if Bundle.main.object(forInfoDictionaryKey: "NSMotionUsageDescription") == nil {
        report["engineCreated"] = false
        report["note"] = "This program is not inside the Sightline app, so macOS would stop it when it reads head motion. Run Sightline.app/Contents/MacOS/Sightline --selftest instead."
        return finish(.notSane)
    }

    // Real engine only, never the mock; read-only, so the user's calibration, settings and sessions stay as they are.
    let bundle = makeEngine(mock: false, readOnly: true)
    if let failure = bundle.failure {
        report["engineCreated"] = false
        report["engineError"] = failure
        return finish(.engineFailed)
    }
    report["engineCreated"] = true
    // Reports get pasted publicly: no account name in paths.
    if let log = bundle.logURL { report["engineLog"] = abbreviatingHomeDirectory(log.path) }
    let engine = bundle.engine

    // Camera permission: ask if it was never asked, and wait for the answer.
    var auth = AVCaptureDevice.authorizationStatus(for: .video)
    report["cameraPermissionAtLaunch"] = authText(auth)
    report["cameraPermissionRequested"] = false
    if auth == .notDetermined {
        report["cameraPermissionRequested"] = true
        var answered = false
        AVCaptureDevice.requestAccess(for: .video) { _ in DispatchQueue.main.async { answered = true } }
        let deadline = Date().addingTimeInterval(30)
        while !answered && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        auth = AVCaptureDevice.authorizationStatus(for: .video)
    }
    report["cameraPermission"] = authText(auth)
    guard auth == .authorized else {
        report["note"] = auth == .notDetermined ? "no answer to the permission prompt within 30 seconds" : "permission not granted"
        return finish(.permission)
    }

    // Collect one record per processed frame.
    var times: [Double] = [], latencies: [Double] = [], reportedFPS: [Double] = []
    var withFace = 0, withGaze = 0, onScreen = 0, frames = 0
    var transitions: [[String: Any]] = []
    var lastStatus: TrackingStatus?
    var warnings = Set<String>()
    var lid: [Double] = []
    var lastSnap = EngineSnapshot()
    var headphoneStates = Set<String>()
    var format: [String: Any]?
    let t0 = ProcessInfo.processInfo.systemUptime

    let token = engine.addObserver { snap in
        let now = ProcessInfo.processInfo.systemUptime - t0
        lastSnap = snap
        if snap.status != lastStatus {
            transitions.append(["atSeconds": (now * 100).rounded() / 100, "status": snap.status.rawValue])
            lastStatus = snap.status
        }
        snap.warnings.forEach { warnings.insert($0.rawValue) }
        headphoneStates.insert(headphoneText(snap.headphones))
        if let l = snap.lidAngle { lid.append(l) }
        guard snap.status == .searching || snap.status == .tracking || snap.status == .eyesClosed else { return }
        frames += 1
        times.append(now)
        latencies.append(snap.latencyMs)
        reportedFPS.append(snap.fps)
        if snap.faceBox != nil { withFace += 1 }
        if let g = snap.gaze { withGaze += 1; if g.onScreen { onScreen += 1 } }
        if format == nil { format = cameraFormat(engine) }
    }
    engine.start()
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    token.cancel()
    let snapAtEnd = lastSnap
    let elapsed = ProcessInfo.processInfo.systemUptime - t0
    engine.stop()
    // The camera stops on its own queue: wait (briefly) until it has, so the report can say so.
    let stopDeadline = Date().addingTimeInterval(3)
    while engine.captureSession?.isRunning == true && Date() < stopDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    report["cameraStopped"] = engine.captureSession?.isRunning != true

    let warm = times.filter { $0 >= 1 }.count
    let span = max(elapsed - 1, 0.001)
    let fps = Double(warm) / span
    report["camera"] = format ?? ["note": "no frame arrived, so no format was read"]
    report["framesReceived"] = frames
    report["framesAfterFirstSecond"] = warm
    report["averageFPSAfterFirstSecond"] = (fps * 10).rounded() / 10
    report["engineReportedFPSLast"] = reportedFPS.last.map { ($0 * 10).rounded() / 10 } as Any? ?? NSNull()
    // The engine exposes one latency per frame (camera capture to gaze output). It exposes no per-stage timings.
    report["frameLatencyMs"] = latencies.isEmpty ? ["note": "no frames"] as [String: Any]
        : ["median": round1(median(latencies)), "max": round1(latencies.max() ?? 0), "note": "camera capture to gaze output"]
    report["fractionFramesWithFace"] = frames == 0 ? NSNull() : round3(Double(withFace) / Double(frames)) as Any
    report["fractionFramesWithGaze"] = frames == 0 ? NSNull() : round3(Double(withGaze) / Double(frames)) as Any
    report["fractionGazeOnScreen"] = frames == 0 ? NSNull() : round3(Double(onScreen) / Double(frames)) as Any
    if let c = snapAtEnd.calibration {
        report["calibrationLoaded"] = true
        report["calibration"] = ["accuracyDegrees": round3(c.accuracyDegrees), "steadinessDegrees": round3(c.precisionDegrees),
                                 "date": ISO8601DateFormatter().string(from: c.date)]
    } else { report["calibrationLoaded"] = false }
    report["lidAngleDegrees"] = lid.isEmpty ? NSNull() : ["last": round1(lid.last ?? 0), "min": round1(lid.min() ?? 0), "max": round1(lid.max() ?? 0)] as Any
    let g = BuiltInDisplay.geometry
    report["builtInDisplay"] = ["widthPoints": g.sizePoints.x, "heightPoints": g.sizePoints.y,
                                "widthMM": round1(g.sizeMM.x), "heightMM": round1(g.sizeMM.y),
                                "cameraXMM": round1(g.cameraMM.x), "cameraYMM": round1(g.cameraMM.y)]
    report["headphoneMotion"] = headphoneStates.sorted()
    report["statusTransitions"] = transitions
    report["warningsSeen"] = warnings.sorted()
    if let issue = snapAtEnd.cameraIssue { report["cameraIssue"] = issue.message }
    if let issue = snapAtEnd.profileIssue { report["profileIssue"] = issue.message }
    report["distanceMMLast"] = snapAtEnd.distanceMM.map { round1($0) } as Any? ?? NSNull()

    let code = SelfTestVerdict.exitCode(
        engineFailed: false, permissionGranted: true,
        sawNeedsPermission: transitions.contains { $0["status"] as? String == "needsCameraPermission" },
        sawCameraUnavailable: transitions.contains { $0["status"] as? String == "cameraUnavailable" },
        framesAfterWarmup: warm, fpsAfterWarmup: fps)
    return finish(code)
}

private func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
private func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
private func median(_ v: [Double]) -> Double {
    let s = v.sorted()
    guard !s.isEmpty else { return 0 }
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}
private func authText(_ s: AVAuthorizationStatus) -> String {
    switch s {
    case .authorized: return "granted"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "not determined"
    @unknown default: return "unknown"
    }
}
private func headphoneText(_ h: HeadphoneState) -> String {
    switch h {
    case .unsupported: return "unsupported"
    case .permissionDenied: return "permission denied"
    case .disconnected: return "no AirPods delivering motion"
    case .connected(let fused): return fused ? "connected, fused into head pose" : "connected, not yet aligned"
    }
}
@MainActor
private func cameraFormat(_ engine: any GazeEngine) -> [String: Any]? {
    guard let input = engine.captureSession?.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).first else { return nil }
    let d = input.device
    let dims = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
    var f: [String: Any] = ["name": d.localizedName, "width": Int(dims.width), "height": Int(dims.height)]
    let dur = d.activeVideoMinFrameDuration
    if dur.isValid, dur.seconds > 0 { f["maxFPS"] = round1(1 / dur.seconds) }
    return f
}

private func summaryText(_ r: [String: Any]) -> String {
    func line(_ k: String) -> String { "\(k): \(describe(r[k]))" }
    let keys = ["verdict", "exitCode", "appVersion", "appBuild", "bundleID", "osVersion", "requestedSeconds", "wallSeconds",
                "engineCreated", "engineError", "engineLog", "cameraPermissionAtLaunch", "cameraPermissionRequested", "cameraPermission", "note",
                "camera", "framesReceived", "framesAfterFirstSecond", "averageFPSAfterFirstSecond", "engineReportedFPSLast",
                "frameLatencyMs", "fractionFramesWithFace", "fractionFramesWithGaze", "fractionGazeOnScreen",
                "calibrationLoaded", "calibration", "lidAngleDegrees", "builtInDisplay", "headphoneMotion", "distanceMMLast",
                "warningsSeen", "cameraIssue", "profileIssue", "cameraStopped", "statusTransitions"]
    return keys.filter { r[$0] != nil }.map(line).joined(separator: "\n")
}
private func describe(_ v: Any?) -> String {
    switch v {
    case nil, is NSNull: return "none"
    case let d as [String: Any]: return d.keys.sorted().map { "\($0)=\(describe(d[$0]))" }.joined(separator: ", ")
    case let a as [[String: Any]]: return a.isEmpty ? "none" : a.map(describe).joined(separator: "; ")
    case let a as [String]: return a.isEmpty ? "none" : a.joined(separator: ", ")
    case let b as Bool: return b ? "yes" : "no"
    default: return "\(v!)"
    }
}
