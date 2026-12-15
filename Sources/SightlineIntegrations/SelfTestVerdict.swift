import Foundation

// Exit codes and the pass/fail decision of `Sightline --selftest`, kept apart from the hardware so they can be tested.

public enum SelfTestExit: Int32, Sendable {
    case ok = 0, notSane = 1, permission = 2, cameraUnavailable = 3, engineFailed = 4
}

/// The pass/fail decision, separate from the hardware so it can be checked on its own.
public enum SelfTestVerdict {
    public static let minimumFPS = 20.0

    public static func exitCode(engineFailed: Bool, permissionGranted: Bool, sawNeedsPermission: Bool,
                         sawCameraUnavailable: Bool, framesAfterWarmup: Int, fpsAfterWarmup: Double) -> SelfTestExit {
        if engineFailed { return .engineFailed }
        if !permissionGranted || (framesAfterWarmup == 0 && sawNeedsPermission) { return .permission }
        if framesAfterWarmup == 0 && sawCameraUnavailable { return .cameraUnavailable }
        return fpsAfterWarmup >= minimumFPS ? .ok : .notSane
    }

    /// Seconds after which the self-test process ends whatever state it is in: the requested run, up to 30 s for the
    /// camera permission prompt, and 30 s for starting and stopping the engine.
    public static func hardDeadline(seconds: Double) -> Double { seconds + 30 + 30 }

    /// Parses the arguments after `--selftest`: an optional number of seconds, then optionally `--out <file>`.
    public static func parse(_ args: [String]) -> (seconds: Double, out: String?)? {
        guard let i = args.firstIndex(of: "--selftest") else { return nil }
        var seconds = 10.0, out: String?
        var j = i + 1
        if j < args.count, let s = Double(args[j]), s > 0 { seconds = min(s, 600); j += 1 }
        if j + 1 < args.count, args[j] == "--out" { out = args[j + 1] }
        else if let k = args.firstIndex(of: "--out"), k + 1 < args.count { out = args[k + 1] }
        return (seconds, out)
    }
}
