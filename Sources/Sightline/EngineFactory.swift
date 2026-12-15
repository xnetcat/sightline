import Foundation
import SightlineKit
#if canImport(SightlineEngine)
import SightlineEngine
#endif

struct EngineBundle {
    var engine: any GazeEngine
    var isMock: Bool
    /// Set when the real engine could not be created (models missing, etc.).
    var failure: String?
    var logURL: URL?
}

/// - Parameter readOnly: the engine only reads the saved profile and changes nothing on disk except appending to its
///   log (the self-test).
@MainActor
func makeEngine(mock: Bool, readOnly: Bool = false) -> EngineBundle {
    if mock { return EngineBundle(engine: MockEngine(), isMock: true, failure: nil, logURL: nil) }
    #if canImport(SightlineEngine)
    do {
        let e = try TrackingEngine(persistence: readOnly ? .readOnly : .readWrite)
        return EngineBundle(engine: e, isMock: false, failure: nil, logURL: e.logURL)
    } catch {
        let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return EngineBundle(engine: MockEngine(inert: true), isMock: false, failure: text, logURL: nil)
    }
    #else
    return EngineBundle(engine: MockEngine(inert: true), isMock: false,
                        failure: "This build does not include the tracking engine. Run it with --mock to try the interface.", logURL: nil)
    #endif
}
