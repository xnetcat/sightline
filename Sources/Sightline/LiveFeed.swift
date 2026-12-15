import Foundation
import SightlineKit

/// The latest snapshot at full frame rate, for views that draw themselves (Canvas inside a TimelineView).
/// Deliberately not observable: reading it never invalidates SwiftUI.
@MainActor
final class LiveFeed {
    private(set) var latest = EngineSnapshot()
    func push(_ s: EngineSnapshot) { latest = s }
}

/// The same snapshots, throttled to about 10 Hz, for readouts and text. Status changes pass straight through.
@MainActor
final class LiveModel: ObservableObject {
    @Published var snap = EngineSnapshot()
    /// The last few seconds of head turning speed (AirPods and camera), one point per published snapshot.
    /// Not published on its own: it changes together with `snap`, which is what refreshes the views.
    var airPodsTrace: [AirPodsTracePoint] = []
    private var lastPublish: TimeInterval = 0
    nonisolated static let traceSeconds: TimeInterval = 6

    func offer(_ s: EngineSnapshot) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPublish >= 0.1 || s.status != snap.status || (s.calibration == nil) != (snap.calibration == nil) {
            lastPublish = now
            if let d = s.headphoneDiagnostics {
                airPodsTrace.append(AirPodsTracePoint(time: now, gyro: d.gyroSpeedDegPerSec, camera: d.cameraSpeedDegPerSec))
                airPodsTrace.removeAll { now - $0.time > Self.traceSeconds }
            } else if !airPodsTrace.isEmpty {
                airPodsTrace = []
            }
            snap = s
        }
    }
}

struct AirPodsTracePoint: Equatable {
    var time: TimeInterval
    var gyro: Double
    var camera: Double
}
