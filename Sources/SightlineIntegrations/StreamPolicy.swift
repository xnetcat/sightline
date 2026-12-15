import Foundation

/// What happened when the gaze stream was asked to start. Kept free of UI and of the server type
/// so the decision can be checked without a window.
public struct StreamOutcome: Equatable, Sendable {
    public var running: Bool
    public var error: String?
    public init(running: Bool, error: String?) { self.running = running; self.error = error }
}

public enum StreamPolicy {
    /// Runs `launch` when the stream is switched on. A failure never changes the saved
    /// preference: the switch stays on, the stream is reported as not running, and the
    /// message says what to do. Calling this again retries.
    public static func start(enabled: Bool, port: Int, launch: () throws -> Void) -> StreamOutcome {
        guard enabled else { return StreamOutcome(running: false, error: nil) }
        do {
            try launch()
            return StreamOutcome(running: true, error: nil)
        } catch {
            return StreamOutcome(running: false, error: message(for: error, port: port))
        }
    }

    public static func message(for error: Error, port: Int) -> String {
        let text = ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription).lowercased()
        if text.contains("already in use") || text.contains("address in use") {
            return "Port \(port) is already in use, so the stream is not running. Pick another port, or quit the program that uses it."
        }
        return "The stream could not start on port \(port). Pick another port, or switch the stream off and on to try again."
    }
}
