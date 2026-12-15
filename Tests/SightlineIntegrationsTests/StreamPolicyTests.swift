import Foundation
import Testing
import SightlineKit
@testable import SightlineIntegrations

/// A stream that cannot start must stay switched on in the user's settings, say why, and retry on request.
struct StreamPolicyTests {
    private struct Taken: LocalizedError { var errorDescription: String? { "Address already in use" } }
    private struct Other: Error {}

    @Test func switchedOffNeverLaunches() {
        var launched = false
        let outcome = StreamPolicy.start(enabled: false, port: 7878) { launched = true }
        #expect(!launched)
        #expect(outcome == StreamOutcome(running: false, error: nil))
    }

    @Test func portTakenReportsNotRunningWithAdvice() {
        let outcome = StreamPolicy.start(enabled: true, port: 7878) { throw Taken() }
        #expect(!outcome.running)
        #expect(outcome.error?.contains("Port 7878 is already in use") == true)
        #expect(outcome.error?.contains("Pick another port") == true)
    }

    @Test func otherFailuresStillProduceAMessage() {
        let outcome = StreamPolicy.start(enabled: true, port: 9000) { throw Other() }
        #expect(!outcome.running)
        #expect(outcome.error?.contains("9000") == true)
    }

    @Test func retryAfterFailureClearsTheError() {
        var free = false
        let launch: () throws -> Void = { if !free { throw Taken() } }
        #expect(StreamPolicy.start(enabled: true, port: 7878, launch: launch).error != nil)
        free = true
        #expect(StreamPolicy.start(enabled: true, port: 7878, launch: launch) == StreamOutcome(running: true, error: nil))
    }

    /// The real server's "port taken" error must be recognised by the message mapping.
    @Test @MainActor func realServerPortClashMapsToThePortMessage() throws {
        let first = GazeServer(engine: FakeEngine(), port: 0)
        try first.start()
        defer { first.stop() }
        let second = GazeServer(engine: FakeEngine(), port: first.port)
        let outcome = StreamPolicy.start(enabled: true, port: Int(first.port)) { try second.start() }
        second.stop()
        #expect(!outcome.running)
        #expect(outcome.error?.contains("already in use") == true)
    }
}

struct SelfTestVerdictTests {
    private func code(engineFailed: Bool = false, granted: Bool = true, needsPermission: Bool = false,
                      unavailable: Bool = false, frames: Int = 270, fps: Double = 30) -> SelfTestExit {
        SelfTestVerdict.exitCode(engineFailed: engineFailed, permissionGranted: granted, sawNeedsPermission: needsPermission,
                                 sawCameraUnavailable: unavailable, framesAfterWarmup: frames, fpsAfterWarmup: fps)
    }

    @Test func exitCodes() {
        #expect(code() == .ok)
        #expect(code(fps: 19.9) == .notSane)
        #expect(code(frames: 0, fps: 0) == .notSane)
        #expect(code(granted: false, frames: 0, fps: 0) == .permission)
        #expect(code(needsPermission: true, frames: 0, fps: 0) == .permission)
        #expect(code(unavailable: true, frames: 0, fps: 0) == .cameraUnavailable)
        #expect(code(engineFailed: true) == .engineFailed)
    }

    @Test func argumentParsing() {
        #expect(SelfTestVerdict.parse(["Sightline"]) == nil)
        #expect(SelfTestVerdict.parse(["Sightline", "--selftest"])?.seconds == 10)
        let full = SelfTestVerdict.parse(["Sightline", "--selftest", "6", "--out", "/tmp/r.json"])
        #expect(full?.seconds == 6)
        #expect(full?.out == "/tmp/r.json")
        #expect(SelfTestVerdict.parse(["Sightline", "--selftest", "99999"])?.seconds == 600)
        #expect(SelfTestVerdict.parse(["Sightline", "--out", "x.json", "--selftest"])?.out == "x.json")
    }
}

/// The stand-in used when the real engine cannot be created must never produce simulated data.
struct InertMockEngineTests {
    @Test @MainActor func inertEngineNeverPublishes() async throws {
        let engine = MockEngine(inert: true)
        var published = 0
        let token = engine.addObserver { _ in published += 1 }
        engine.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(published == 0)
        #expect(engine.snapshot.status == EngineSnapshot().status)
        _ = token
    }
}

// MARK: - Self-test report and user-facing messages

@Test func selfTestHasAHardDeadlineBeyondItsRun() {
    // The requested run, the permission prompt's 30 s, and time to start and stop.
    #expect(SelfTestVerdict.hardDeadline(seconds: 10) == 70)
    #expect(SelfTestVerdict.hardDeadline(seconds: 600) > 600 + 30)
}

@Test func pathsInReportsDoNotNameTheAccount() {
    let home = "/Users/someone"
    #expect(abbreviatingHomeDirectory("/Users/someone/Library/Logs/Sightline/engine.log", home: home) == "~/Library/Logs/Sightline/engine.log")
    #expect(abbreviatingHomeDirectory("/Users/someone", home: home) == "~")
    #expect(abbreviatingHomeDirectory("/Users/someone/", home: home + "/") == "~/")
    // Only whole path components: another account whose name starts the same stays as it is.
    #expect(abbreviatingHomeDirectory("/Users/someoneelse/x", home: home) == "/Users/someoneelse/x")
    #expect(abbreviatingHomeDirectory("/private/tmp/x", home: home) == "/private/tmp/x")
    #expect(abbreviatingHomeDirectory(NSHomeDirectory() + "/a").hasPrefix("~/"))
}

@Test func cameraFailureMessageHidesTheSystemText() {
    let raw = "Error Domain=AVFoundationErrorDomain Code=-11819 \"Cannot Complete Action\""
    let message = CameraIssue.failed(raw).message
    #expect(!message.contains("AVFoundation") && !message.contains("-11819") && !message.contains("("))
    #expect(message.hasPrefix("The camera stopped working."))
}

@Test func profileKeptInPlaceMessageNamesTheFileAndTheWayOut() {
    let issue = ProfileIssue.keptInPlace(fileName: "profile.json", folder: "~/Library/Application Support/Sightline",
                                         recoveryFileName: "profile.recovered.json", recoveryLoaded: false)
    #expect(issue.message.contains("profile.json in ~/Library/Application Support/Sightline"))
    #expect(issue.message.contains("saved to profile.recovered.json"))
    #expect(issue.message.contains("remove profile.json or make it and its folder writable"))
    let loaded = ProfileIssue.keptInPlace(fileName: "profile.json", folder: "~/x", recoveryFileName: "profile.recovered.json", recoveryLoaded: true)
    #expect(loaded.message.contains("loaded from profile.recovered.json"))
}
