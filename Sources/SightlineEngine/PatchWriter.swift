import Foundation
import SightlineCore
import SightlineVision

/// Encodes calibration gaze patches to files and prunes patch directories, in order, on one background serial
/// queue: never on the capture thread or under the engine lock.
final class PatchWriter: @unchecked Sendable {
    let format: GazePatch.Format
    /// Patch directories kept (newest calibration runs that have them).
    let keepRuns: Int
    private let queue = DispatchQueue(label: "sightline.patches", qos: .utility)

    /// JPEG at quality 0.95 by default: lossless PNG patches average ~78 KB, ~200 MB for a full calibration's
    /// ~2,600 frames (×3 runs kept), over the ~150 MB budget.
    init(format: GazePatch.Format = .jpeg(quality: 0.95), keepRuns: Int = 3) {
        self.format = format
        self.keepRuns = keepRuns
    }

    func write(_ patch: GazePatch, to url: URL) {
        queue.async { [format] in
            guard let data = patch.encoded(as: format) else { return }
            if (try? data.write(to: url)) == nil {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url)
            }
        }
    }

    /// Runs after every patch already queued, so a directory is never pruned under a pending write. `protecting` is
    /// evaluated on the queue right before pruning, so it names the directories in use at that moment (a run started
    /// after this call included).
    func prune(_ sessionDirectory: URL, protecting: @escaping @Sendable () -> Set<String>) {
        queue.async { [keepRuns] in
            CalibrationSession.prunePatchDirectories(in: sessionDirectory, keepRuns: keepRuns, protecting: protecting())
        }
    }

    /// Waits for everything queued so far (tests).
    func flush() { queue.sync {} }
}
