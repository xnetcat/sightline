import Foundation
import AVFoundation
import CoreMotion
import SightlineSensors

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let cmd = args.count > 1 ? args[1] : "help"
let secs = args.count > 2 ? (Double(args[2]) ?? 5) : 5

func authName(_ s: AVAuthorizationStatus) -> String {
    switch s { case .notDetermined: "notDetermined"; case .restricted: "restricted"; case .denied: "denied"; case .authorized: "authorized"; @unknown default: "unknown" }
}
func cmAuthName(_ s: CMAuthorizationStatus) -> String {
    switch s { case .notDetermined: "notDetermined"; case .restricted: "restricted"; case .denied: "denied"; case .authorized: "authorized"; @unknown default: "unknown" }
}

final class FrameStats: @unchecked Sendable {
    private let l = NSLock(); private var n = 0, first = 0.0, last = 0.0
    func add(_ t: Double) { l.lock(); if n == 0 { first = t }; n += 1; last = t; l.unlock() }
    func snapshot() -> (Int, Double, Double) { l.lock(); defer { l.unlock() }; return (n, first, last) }
}

switch cmd {
case "lid":
    let lid = LidAngleSensor()
    guard lid.isAvailable else { print("lid angle sensor: not available"); exit(1) }
    for i in 1...10 {
        if let a = lid.readNow() { print(String(format: "%2d  lid angle %.0f deg", i, a)) } else { print("\(i)  read failed") }
        Thread.sleep(forTimeInterval: 0.2)
    }
case "info":
    let lid = LidAngleSensor()
    print("lid sensor: \(lid.isAvailable ? "present" : "absent")")
    print("camera authorization: \(authName(CameraCapture.authorizationStatus))")
    if let d = CameraCapture.builtInDevice() {
        print("camera: \(d.localizedName) [\(d.uniqueID)] continuity=\(d.isContinuityCamera)")
        for f in CameraCapture.availableFormats(of: d) { print("  \(f.width)x\(f.height) \(f.minFPS)-\(f.maxFPS) fps") }
        print("controls: custom exposure=\(d.isExposureModeSupported(.custom)) locked=\(d.isExposureModeSupported(.locked)) continuous=\(d.isExposureModeSupported(.continuousAutoExposure)) pointOfInterest=\(d.isExposurePointOfInterestSupported)")
    } else { print("camera: none") }
    print("center stage active: \(CameraCapture.isCenterStageActive)  portrait: \(CameraCapture.isPortraitEffectActive)  studio light: \(CameraCapture.isStudioLightActive)")
    let hm = HeadphoneMotion()
    print("headphone motion: state=\(hm.state) authorization=\(cmAuthName(HeadphoneMotion.authorizationStatus)) deviceMotionAvailable=\(CMHeadphoneMotionManager().isDeviceMotionAvailable)")
case "camera":
    Task {
        guard await CameraCapture.requestAccess() else { print("camera access denied"); exit(1) }
        let cam = CameraCapture()
        let st = FrameStats()
        cam.onFrame = { _, t in st.add(t) }
        cam.onError = { print("error: \($0)") }
        cam.start()
        for s in 1...max(1, Int(secs)) {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let (c, first, last) = st.snapshot(); let span = last - first
            print("t=\(s)s frames=\(c) size=\(cam.frameSize) pts-fps=\(span > 0 ? String(format: "%.1f", Double(c - 1) / span) : "-") lag=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - last))s")
        }
        cam.stop(); exit(0)
    }
    dispatchMain()
case "airpods":
    let hm = HeadphoneMotion()
    var count = 0
    let lk = NSLock()
    hm.onStateChange = { print("state: \($0)") }
    hm.onSample = { s in lk.lock(); count += 1; let c = count; lk.unlock()
        if c % 25 == 1 { print(String(format: "sample %d rate=%.0fHz rot=(%.2f %.2f %.2f) q=(%.3f %.3f %.3f %.3f)", c, hm.sampleRate, s.rotationRate.x, s.rotationRate.y, s.rotationRate.z, s.attitude.imag.x, s.attitude.imag.y, s.attitude.imag.z, s.attitude.real)) } }
    hm.start()
    DispatchQueue.global().asyncAfter(deadline: .now() + secs) { hm.stop(); print("done, samples=\(count)"); exit(0) }
    dispatchMain()
default:
    print("usage: sightline-sensors lid | info | camera [seconds] | airpods [seconds]")
}
