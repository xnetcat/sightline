import Foundation
import SightlineKit
import SightlineTypes

/// Records every gaze sample the engine publishes while `isRecording`.
@MainActor
public final class SessionRecorder {
    public private(set) var isRecording = false
    public private(set) var sampleCount = 0

    private let engine: any GazeEngine
    private var token: ObserverToken?
    private var samples: [RecordedSample] = []
    private var t0: TimeInterval?
    private var lastStamp: TimeInterval?

    public init(engine: any GazeEngine) {
        self.engine = engine
        token = engine.addObserver { [weak self] snap in
            guard let self, self.isRecording, let g = snap.gaze, snap.status == .tracking else { return }
            self.append(g)
        }
    }

    public func start() {
        samples = []; sampleCount = 0; t0 = nil; lastStamp = nil
        samples.reserveCapacity(40_000)
        isRecording = true
    }

    public func stop() -> RecordedSession {
        isRecording = false
        let screen = engine.screen.sizePoints
        let session = RecordedSession(samples: samples, screenWidth: screen.x, screenHeight: screen.y)
        samples = []
        return session
    }

    func append(_ g: GazeSample) {
        // Observers also fire for frames with no new estimate; record each estimate once.
        guard g.timestamp != lastStamp else { return }
        lastStamp = g.timestamp
        let start = t0 ?? g.timestamp
        t0 = start
        samples.append(RecordedSample(t: g.timestamp - start, x: g.point.x, y: g.point.y, rawX: g.rawPoint.x, rawY: g.rawPoint.y,
                                      confidence: g.confidence, fixation: g.isFixation, onScreen: g.onScreen))
        sampleCount = samples.count
    }
}
