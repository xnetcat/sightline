// sightline-bench: measures gaze accuracy on the MPIIFaceGaze subset (laptop-webcam photos with
// on-screen ground truth), simulating a personal calibration with N of a person's samples and
// testing on the rest.
//
// Usage:
//   sightline-bench lists <BenchData/MPIIFaceGaze> <outDir>      write per-person inputs for `sightline-observe batch`
//   sightline-bench mpii  <BenchData/MPIIFaceGaze> <obsDir> [--json out.json] [--splits 10]
//   sightline-bench session <calibration-*.json> [<file2> …] [--json]   replay saved calibration sessions (SessionReplay.swift)
//     … --renet <modelsDir> [--allow-missing]   first re-run that gaze network over the saved patches (Renet.swift)
//
// <obsDir> holds pXX.jsonl files produced by `sightline-observe batch`.

import Foundation
import SightlineCore
import simd

struct BenchSample: Decodable {
    var id: String
    var image: String
    var gazeScreenPx: [Double]
    var faceCenter: [Double]
    var gazeTarget: [Double]
    var fx: Double, fy: Double, cx: Double, cy: Double
}

struct BenchCalibration: Decodable {
    struct Screen: Decodable { var widthPx: Double, heightPx: Double, widthMM: Double, heightMM: Double }
    struct Pose: Decodable { var tvec: [Double]; var R: [[Double]] }
    var screen: Screen
    var monitorPose: Pose
}

struct ObservedLine: Decodable {
    var id: String
    var observation: FaceObservation?
    var irisDepth: Double?
    var modelDepth: Double?
}

struct Item {
    var observation: FaceObservation
    var targetMM: Vec2
    var faceCenter: Vec3
    var gazeTarget: Vec3
}

func readLines<T: Decodable>(_ url: URL, as: T.Type) -> [T] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    let decoder = JSONDecoder()
    return text.split(separator: "\n").compactMap { try? decoder.decode(T.self, from: Data($0.utf8)) }
}

func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
}

func mean(_ values: [Double]) -> Double { values.isEmpty ? .nan : values.reduce(0, +) / Double(values.count) }

func format(_ value: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", value) }

/// A deterministic generator so runs are repeatable.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// Error of a predicted on-screen point as seen from the dataset's true face centre:
/// the angle between the true gaze ray and the ray to the predicted point, plus millimetres on screen.
func error(of predictedMM: Vec2?, item: Item, screen: ScreenGeometry) -> (degrees: Double, mm: Double)? {
    guard let predictedMM else { return nil }
    let predicted = screen.cameraPoint(fromScreenMM: predictedMM)
    let a = simd_normalize(predicted - item.faceCenter), b = simd_normalize(item.gazeTarget - item.faceCenter)
    return (acos(max(-1, min(1, simd_dot(a, b)))) * 180 / .pi, simd_distance(predictedMM, item.targetMM))
}

func evaluate(_ model: GazeModel, on items: [Item], screen: ScreenGeometry) -> (degrees: Double, mm: Double, medianDegrees: Double) {
    let errors = items.compactMap { error(of: model.predictScreenMM($0.observation, screen: screen), item: $0, screen: screen) }
    return (mean(errors.map(\.degrees)), mean(errors.map(\.mm)), median(errors.map(\.degrees)))
}

func loadParticipant(_ directory: URL, observations: URL) -> (items: [Item], screen: ScreenGeometry, total: Int, depthRatio: Double)? {
    guard let calibrationData = try? Data(contentsOf: directory.appendingPathComponent("calibration.json")),
          let calibration = try? JSONDecoder().decode(BenchCalibration.self, from: calibrationData) else { return nil }
    let samples = readLines(directory.appendingPathComponent("samples.jsonl"), as: BenchSample.self)
    let observed = readLines(observations, as: ObservedLine.self)
    let byID = Dictionary(observed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

    let r = calibration.monitorPose.R
    let rotation = simd_double3x3(rows: [Vec3(r[0][0], r[0][1], r[0][2]), Vec3(r[1][0], r[1][1], r[1][2]), Vec3(r[2][0], r[2][1], r[2][2])])
    let t = calibration.monitorPose.tvec
    let screen = ScreenGeometry(sizeMM: Vec2(calibration.screen.widthMM, calibration.screen.heightMM),
                                sizePoints: Vec2(calibration.screen.widthPx, calibration.screen.heightPx),
                                cameraMM: .zero, pose: ScreenPose(rotation: rotation, translation: Vec3(t[0], t[1], t[2])))

    // The live tracker settles on one depth scale per person (iris size vs face-model size). Single
    // photos each carry their own noisy ratio, so apply the person's median ratio to all of them.
    let ratios = observed.compactMap { line -> Double? in
        guard line.observation != nil, let iris = line.irisDepth, let model = line.modelDepth, model > 0, iris > 0 else { return nil }
        return iris / model
    }
    let personRatio = median(ratios)

    var items: [Item] = []
    var depthRatios: [Double] = []
    for sample in samples {
        guard let line = byID[sample.id], var obs = line.observation else { continue }
        if let iris = line.irisDepth, let model = line.modelDepth, model > 0, iris > 0, personRatio.isFinite {
            let k = personRatio / (iris / model)
            obs.headPosition *= k
            obs.eyeLeft *= k
            obs.eyeRight *= k
        }
        let faceCenter = Vec3(sample.faceCenter[0], sample.faceCenter[1], sample.faceCenter[2])
        let targetMM = Vec2(sample.gazeScreenPx[0] * calibration.screen.widthMM / calibration.screen.widthPx,
                            sample.gazeScreenPx[1] * calibration.screen.heightMM / calibration.screen.heightPx)
        items.append(Item(observation: obs, targetMM: targetMM, faceCenter: faceCenter,
                          gazeTarget: Vec3(sample.gazeTarget[0], sample.gazeTarget[1], sample.gazeTarget[2])))
        depthRatios.append(obs.headPosition.z / faceCenter.z)
    }
    return (items, screen, samples.count, median(depthRatios))
}

/// Deterministic k-means of a person's photos by on-screen target position (product-like "dots").
func clusterTargets(_ items: [Item], k: Int) -> [Int] {
    var centres = (0..<k).map { items[$0 * items.count / k].targetMM }
    var assign = [Int](repeating: 0, count: items.count)
    for _ in 0..<30 {
        for (i, item) in items.enumerated() {
            assign[i] = centres.indices.min { simd_distance(centres[$0], item.targetMM) < simd_distance(centres[$1], item.targetMM) }!
        }
        for c in centres.indices {
            let members = items.indices.filter { assign[$0] == c }
            if !members.isEmpty { centres[c] = members.reduce(Vec2.zero) { $0 + items[$1].targetMM } / Double(members.count) }
        }
    }
    return assign
}

func runMPII(data: URL, obsDir: URL, splits: Int, jsonOut: URL?) {
    // --people even|odd|all selects a half of the participants; --groups K switches to the product-like mode in which
    // a person's photos are clustered into K "dots" by target position and whole dots form the calibration set.
    let people = option("--people") ?? "all"
    let groupCount = option("--groups").flatMap(Int.init)
    let calibrationSizes = groupCount != nil ? [5, 9, 12] : [5, 9, 16, 30, 60, 100]
    var report: [[String: Any]] = []
    var totals: [String: [Double]] = [:]
    print("person  found  depth  uncal°  uncal-mm  " + calibrationSizes.map { "N=\($0)°".padding(toLength: 8, withPad: " ", startingAt: 0) }.joined() + " N=30 mm  chosen@30")
    for index in 0..<15 {
        if people == "even" && index % 2 != 0 || people == "odd" && index % 2 != 1 { continue }
        let name = String(format: "p%02d", index)
        guard let (items, screen, total, depthRatio) = loadParticipant(data.appendingPathComponent(name), observations: obsDir.appendingPathComponent("\(name).jsonl")),
              items.count > 120 else {
            print("\(name): no data")
            continue
        }
        let uncalibrated = evaluate(.uncalibrated, on: items, screen: screen)
        var row: [String: Any] = ["person": name, "found": items.count, "total": total, "depthRatio": depthRatio,
                                  "uncalibratedDegrees": uncalibrated.degrees, "uncalibratedMM": uncalibrated.mm]
        var line = "\(name)     \(items.count)    \(format(depthRatio))   \(format(uncalibrated.degrees))    \(format(uncalibrated.mm, 1))     "
        var mmAt30 = Double.nan
        var chosen: [String: Int] = [:]
        for size in calibrationSizes {
            var degrees: [Double] = [], mms: [Double] = []
            for split in 0..<splits {
                var generator = SplitMix(state: UInt64(index * 1000 + size * 17 + split))
                var samples: [CalibrationSample] = [], test: [Item] = []
                if let groupCount {
                    let assign = clusterTargets(items, k: groupCount)
                    let chosen = Set(Array(0..<groupCount).shuffled(using: &generator).prefix(size))
                    for (i, item) in items.enumerated() {
                        if chosen.contains(assign[i]) {
                            samples.append(CalibrationSample(observation: item.observation, targetMM: item.targetMM, targetID: assign[i]))
                        } else { test.append(item) }
                    }
                } else {
                    let order = Array(items.indices).shuffled(using: &generator)
                    test = order.dropFirst(size).map { items[$0] }
                    samples = order.prefix(size).enumerated().map { CalibrationSample(observation: items[$1].observation, targetMM: items[$1].targetMM, targetID: $0) }
                }
                if arguments.contains("--shuffle-labels") {
                    // Garbage session: every calibration photo gets another calibration photo's target.
                    let targets = samples.map(\.targetMM).shuffled(using: &generator)
                    for i in samples.indices { samples[i].targetMM = targets[i] }
                }
                var options = CalibrationOptions()
                options.minSamplesPerTarget = 1 // one photo per target in this dataset
                // Experiment overrides, e.g. SIGHTLINE_OPT_priorScale=0.7.
                let env = ProcessInfo.processInfo.environment
                func knob(_ name: String) -> Double? { env["SIGHTLINE_OPT_" + name].flatMap(Double.init) }
                if let v = knob("priorScale") { options.priorScale = v }
                if let v = knob("priorFloorDegrees") { options.priorFloorDegrees = v }
                if let v = knob("huberThreshold") { options.huberThreshold = v }
                if let v = knob("initialNoiseDegrees") { options.initialNoiseDegrees = v }
                if let v = knob("noiseFloorDegrees") { options.noiseFloorDegrees = v }
                if let v = knob("maxCVToConstantRatio") { options.maxCVToConstantRatio = v }
                if let v = knob("minGroupsForPlausibility") { options.minGroupsForPlausibility = Int(v) }
                if knob("cameraRay") == 0 { options.personalFeatureSet = .personal }
                if let v = knob("cameraRayPriorMean") { options.cameraRayPriorMean.pitch = v }
                if let v = knob("cameraRayPriorSD") { options.cameraRayPriorSD.own = v }
                let fit = GazeCalibrator.fit(samples: samples, screen: screen, options: options)
                if ProcessInfo.processInfo.environment["SIGHTLINE_BENCH_DEBUG"] != nil, split == 0 {
                    let scores = fit.candidates.map { "\($0.featureSet.rawValue)\($0.eligible ? "" : "(x)") \(format($0.cvRMSDegrees))" }.joined(separator: ", ")
                    print("  [\(name) N=\(size)] chosen \(fit.candidate) rejected \(fit.isRejected) cv \(fit.cvErrorDegrees.map { format($0) } ?? "-") cvRMS \(fit.cvRMSDegrees.map { format($0) } ?? "-") uncal \(format(fit.uncalibratedErrorDegrees)) used \(fit.samplesUsed) dropped \(fit.samplesDropped) | \(scores)")
                }
                if ProcessInfo.processInfo.environment["SIGHTLINE_BENCH_COEF"] != nil, size == 100, fit.model.primary.featureSet == .personalCameraRay {
                    let m = fit.model.primary
                    let pos = items.map { GazeAngles(vector: -$0.observation.headPosition) }
                    func sd(_ v: [Double]) -> Double { let mu = mean(v); return (v.map { ($0 - mu) * ($0 - mu) }.reduce(0, +) / Double(v.count)).squareRoot() * 180 / .pi }
                    print(String(format: "  COEF %@ split %d: p<-p %+.2f y<-y %+.2f p<-y %+.2f y<-p %+.2f | cam-dir sd pitch %.1f° yaw %.1f°", name, split,
                                 m.weightsPitch[10] / m.scale[10], m.weightsYaw[11] / m.scale[11], m.weightsPitch[11] / m.scale[11], m.weightsYaw[10] / m.scale[10],
                                 sd(pos.map(\.pitch)), sd(pos.map(\.yaw))))
                }
                let result = evaluate(fit.model, on: test, screen: screen)
                degrees.append(result.degrees)
                mms.append(result.mm)
                totals["rej\(size)", default: []].append(fit.isRejected ? 1 : 0)
                if size == (groupCount != nil ? 9 : 30) { chosen[fit.isRejected ? "rejected" : fit.candidate, default: 0] += 1 }
            }
            row["calibrated\(size)Degrees"] = mean(degrees)
            row["calibrated\(size)MM"] = mean(mms)
            totals["N\(size)", default: []].append(mean(degrees))
            totals["N\(size)mm", default: []].append(mean(mms))
            if size == 30 { mmAt30 = mean(mms) }
            line += format(mean(degrees)).padding(toLength: 8, withPad: " ", startingAt: 0)
        }
        totals["uncal", default: []].append(uncalibrated.degrees)
        totals["uncalmm", default: []].append(uncalibrated.mm)
        totals["found", default: []].append(Double(items.count) / Double(total))
        line += " \(format(mmAt30, 1))     \(chosen.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))"
        print(line)
        report.append(row)
    }
    print("\nMEAN over \(report.count) people (\(people)\(groupCount.map { ", product-like: \($0) dots, N = dots" } ?? "")): face found \(format(mean(totals["found"] ?? []) * 100, 1))%, uncalibrated \(format(mean(totals["uncal"] ?? [])))° / \(format(mean(totals["uncalmm"] ?? []), 1)) mm")
    for size in calibrationSizes {
        print("  calibrated with \(size) \(groupCount != nil ? "dots" : "samples"): \(format(mean(totals["N\(size)"] ?? [])))° / \(format(mean(totals["N\(size)mm"] ?? []), 1)) mm  (rejected \(format(mean(totals["rej\(size)"] ?? []) * 100, 0))%)")
    }
    if let jsonOut, let data = try? JSONSerialization.data(withJSONObject: ["people": report], options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: jsonOut)
    }
}

/// One CSV row per photo with the quantities the calibrator sees, for offline analysis.
func dumpFeatures(data: URL, obsDir: URL, out: URL) {
    var lines = ["person,labelPitch,labelYaw,netPitch,netYaw,irisLx,irisLy,irisRx,irisRy,headYaw,headPitch,headRoll,posX,posY,posZ,openL,openR,luma,targetX,targetY"]
    for index in 0..<15 {
        let name = String(format: "p%02d", index)
        guard let (items, screen, _, _) = loadParticipant(data.appendingPathComponent(name), observations: obsDir.appendingPathComponent("\(name).jsonl")) else { continue }
        for item in items {
            let o = item.observation
            guard let n = o.networkGaze else { continue }
            let l = screen.angles(from: o.headPosition, toScreenMM: item.targetMM)
            let h = o.headYawPitchRoll
            let values: [Double] = [l.pitch, l.yaw, n.pitch, n.yaw, o.irisLeft.x, o.irisLeft.y, o.irisRight.x, o.irisRight.y,
                                    h.x, h.y, h.z, o.headPosition.x, o.headPosition.y, o.headPosition.z,
                                    o.opennessLeft, o.opennessRight, o.meanLuma, item.targetMM.x, item.targetMM.y]
            lines.append("\(index)," + values.map { String($0) }.joined(separator: ","))
        }
    }
    try? lines.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
    print("wrote \(lines.count - 1) rows to \(out.path)")
}

func writeLists(data: URL, out: URL) {
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    for index in 0..<15 {
        let name = String(format: "p%02d", index)
        let samples = readLines(data.appendingPathComponent("\(name)/samples.jsonl"), as: BenchSample.self)
        let lines = samples.compactMap { s -> String? in
            let object: [String: Any] = ["id": s.id, "image": s.image, "fx": s.fx, "fy": s.fy, "cx": s.cx, "cy": s.cy]
            return (try? JSONSerialization.data(withJSONObject: object)).flatMap { String(data: $0, encoding: .utf8) }
        }
        try? lines.joined(separator: "\n").write(to: out.appendingPathComponent("\(name).list.jsonl"), atomically: true, encoding: .utf8)
    }
    print("wrote 15 lists to \(out.path)")
}

let arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}
if arguments.count >= 2, arguments[0] == "session" {
    var paths = arguments.dropFirst().filter { $0 != "--json" }
    let json = arguments.contains("--json")
    if let i = paths.firstIndex(of: "--renet") {
        guard i + 1 < paths.count else { print("--renet needs a models directory"); exit(2) }
        let models = URL(fileURLWithPath: paths[i + 1])
        paths.removeSubrange(i...(i + 1))
        let allowMissing = paths.contains("--allow-missing")
        paths.removeAll { $0 == "--allow-missing" }
        paths = renetSessions(paths, modelDirectory: models, allowMissing: allowMissing, json: json)
    }
    runSessions(paths: paths, json: json)
} else if arguments.count >= 2, arguments[0] == "sweep" {
    runSweepReplay(path: arguments[1])
} else if arguments.count >= 4, arguments[0] == "dump" {
    dumpFeatures(data: URL(fileURLWithPath: arguments[1]), obsDir: URL(fileURLWithPath: arguments[2]), out: URL(fileURLWithPath: arguments[3]))
} else if arguments.count >= 3, arguments[0] == "lists" {
    writeLists(data: URL(fileURLWithPath: arguments[1]), out: URL(fileURLWithPath: arguments[2]))
} else if arguments.count >= 3, arguments[0] == "mpii" {
    runMPII(data: URL(fileURLWithPath: arguments[1]), obsDir: URL(fileURLWithPath: arguments[2]),
            splits: option("--splits").flatMap(Int.init) ?? 10, jsonOut: option("--json").map(URL.init(fileURLWithPath:)))
} else {
    print("usage: sightline-bench lists <data> <outDir> | mpii <data> <obsDir> [--json out.json] [--splits 10] | session <file>... [--json] [--renet <modelsDir> [--allow-missing]] | sweep <lid-sweep.csv>")
    exit(2)
}
