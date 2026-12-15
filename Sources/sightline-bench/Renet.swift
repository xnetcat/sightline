import Foundation
import SightlineCore
import SightlineVision

// MARK: - Re-run a gaze network over saved patches (`session <file>… --renet <modelsDir> [--allow-missing]`)

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

/// For each session file in `arguments`, runs the gaze network in `modelDirectory` over every frame's saved patch,
/// puts the result in `observation.networkGaze` (where the live pipeline puts the network's angles, through the
/// frame's stored normalising rotation), prints the paired summary and writes the substituted session to a temporary
/// file. Returns `arguments` with those files swapped in, so every `session` mode runs on the re-inferred angles.
/// Frames without a usable patch stop the run, or with `allowMissing` are dropped from both sides of the comparison.
/// `rawAngles` (the previous model's estimate, used live only to judge steadiness) is left as recorded.
func renetSessions(_ arguments: [String], modelDirectory: URL, allowMissing: Bool, json: Bool) -> [String] {
    let network: GazeNetwork
    do { network = try GazeNetwork(modelDirectory: modelDirectory) } catch { fail("cannot load the gaze network: \(error)") }
    func say(_ line: String) {
        if json { FileHandle.standardError.write(Data("\(line)\n".utf8)) } else { print(line) }
    }
    let fm = FileManager.default
    let outRoot = fm.temporaryDirectory.appendingPathComponent("sightline-renet-\(ProcessInfo.processInfo.processIdentifier)")
    var result: [String] = []
    for (index, path) in arguments.enumerated() {
        guard path.hasSuffix(".json"), fm.fileExists(atPath: path) else { result.append(path); continue }
        let url = URL(fileURLWithPath: path)
        let original: CalibrationSession
        do { original = try CalibrationSession.load(url) } catch { fail("cannot read \(path): \(error)") }
        let patchDir = original.patchDirectory.map { url.deletingLastPathComponent().appendingPathComponent($0) }

        var stored: [CalibrationSession.Frame] = [], substituted: [CalibrationSession.Frame] = []
        var missing = 0, missingKept = 0
        var angleDiff: [Double] = [], pitchDiff: [Double] = [], yawDiff: [Double] = []
        for frame in original.frames {
            guard let patchDir, let file = frame.patchFile, let rows = frame.gazeNormalization,
                  let rotation = GazePatch.rotation(rows: rows),
                  let data = try? Data(contentsOf: patchDir.appendingPathComponent(file)),
                  let rgb = GazePatch.decodeRGB(data), let out = network.run(rgb: rgb) else {
                missing += 1
                if frame.kept { missingKept += 1 }
                continue
            }
            let angles = GazePatch.denormalize(pitch: out.pitch, yaw: out.yaw, normalizingRotation: rotation)
            if let old = frame.observation.networkGaze {
                angleDiff.append(angles.angle(to: old) * 180 / .pi)
                pitchDiff.append(abs(angles.pitch - old.pitch) * 180 / .pi)
                yawDiff.append(abs(angles.yaw - old.yaw) * 180 / .pi)
            }
            var f = frame
            f.observation.networkGaze = angles
            stored.append(frame)
            substituted.append(f)
        }
        let name = url.lastPathComponent
        if missing > 0 && !allowMissing {
            let why = original.patchDirectory == nil ? "the session has no patch directory (patches were not kept)"
                : "patch directory \(patchDir!.path)"
            fail("\(name): \(missing) of \(original.frames.count) frames (\(missingKept) kept) have no usable patch; \(why). "
                 + "Pass --allow-missing to drop those frames from both the stored and re-inferred runs.")
        }
        guard !substituted.isEmpty else { fail("\(name): no frame has a usable patch") }

        var baseline = original, renet = original
        baseline.frames = stored
        renet.frames = substituted
        func mean(_ x: [Double]) -> Double { x.isEmpty ? .nan : x.reduce(0, +) / Double(x.count) }
        func accuracy(_ s: CalibrationSession, visionOnly: Bool) -> String {
            (try? s.replay(visionOnly: visionOnly)).map { String(format: "%.3f°", $0.accuracyDegrees) } ?? "fit failed"
        }
        func change(_ visionOnly: Bool) -> String {
            guard let a = try? baseline.replay(visionOnly: visionOnly).accuracyDegrees,
                  let b = try? renet.replay(visionOnly: visionOnly).accuracyDegrees else { return "" }
            return String(format: " (%+.3f°)", b - a)
        }
        say("== renet \(name): \(substituted.count) frames re-inferred with \(modelDirectory.path)"
            + (missing > 0 ? ", \(missing) without a patch dropped from both runs (\(missingKept) kept)" : ""))
        say(String(format: "   network angles, re-inferred vs stored: mean %.4f°, max %.4f° (|Δpitch| mean %.4f° max %.4f°, |Δyaw| mean %.4f° max %.4f°) over %d frames",
                   mean(angleDiff), angleDiff.max() ?? .nan, mean(pitchDiff), pitchDiff.max() ?? .nan,
                   mean(yawDiff), yawDiff.max() ?? .nan, angleDiff.count))
        say("   validation error (replay), fused head rotation: stored \(accuracy(baseline, visionOnly: false)) -> re-inferred \(accuracy(renet, visionOnly: false))\(change(false))")
        say("   validation error (replay), vision-only:         stored \(accuracy(baseline, visionOnly: true)) -> re-inferred \(accuracy(renet, visionOnly: true))\(change(true))")

        let dir = outRoot.appendingPathComponent("\(index)")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let out = dir.appendingPathComponent(name)
            try renet.encoded().write(to: out, options: .atomic)
            result.append(out.path)
        } catch {
            fail("cannot write the re-inferred session: \(error)")
        }
    }
    return result
}
