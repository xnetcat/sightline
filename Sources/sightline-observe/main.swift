import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import SightlineTypes
import SightlineVision

// sightline-observe image <path> [--fov <horizontal degrees> | --fx F --fy F --cx C --cy C] [--models DIR] [--no-gaze]
// sightline-observe batch <list.jsonl> --out <obs.jsonl> [--no-landmarks] [--workers N] [--models DIR] [--no-gaze]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

let usage = """
usage:
  sightline-observe image <path> [--fov <horizontal degrees> | --fx F --fy F --cx C --cy C] [--models DIR] [--no-gaze]
      Prints the FaceObservation as JSON (null if no face). Default intrinsics: 60° horizontal FOV, centred.
  sightline-observe batch <list.jsonl> --out <obs.jsonl> [--no-landmarks] [--workers N] [--models DIR] [--no-gaze]
      Input lines: {"id": "...", "image": "<abs path>", "fx": .., "fy": .., "cx": .., "cy": ..}
      Output lines: {"id": "...", "observation": {...} | null, "irisDepth": mm, "modelDepth": mm}
"""

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, ["image", "batch"].contains(command), args.count >= 2 else { fail(usage) }
args.removeFirst()
let input = args.removeFirst()

var flags: [String: String] = [:]
var switches: Set<String> = []
var i = 0
while i < args.count {
    let a = args[i]
    guard a.hasPrefix("--") else { fail("unexpected argument \(a)\n\(usage)") }
    let key = String(a.dropFirst(2))
    if ["no-landmarks", "no-gaze"].contains(key) {
        switches.insert(key)
        i += 1
    } else {
        guard i + 1 < args.count else { fail("missing value for \(a)") }
        flags[key] = args[i + 1]
        i += 2
    }
}
func number(_ key: String) -> Double? {
    guard let s = flags[key] else { return nil }
    guard let v = Double(s) else { fail("--\(key) expects a number") }
    return v
}

guard let modelDir = flags["models"].map({ URL(fileURLWithPath: $0) }) ?? ModelLocator.defaultDirectory() else {
    fail("Models directory not found (set SIGHTLINE_MODELS or pass --models)")
}

func loadImage(_ path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let src = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
}

func makeEncoder() -> JSONEncoder {
    let e = JSONEncoder()
    e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
    return e
}

func makePipeline(keepLandmarks: Bool, threads: Int) -> FacePipeline {
    var o = FacePipeline.Options()
    o.keepLandmarks = keepLandmarks
    o.runGazeNetwork = !switches.contains("no-gaze")
    o.threads = threads
    do { return try FacePipeline(modelDirectory: modelDir, options: o) } catch { fail("\(error)") }
}

switch command {
case "image":
    guard let cg = loadImage(input), let pb = makePixelBuffer(from: cg) else { fail("cannot read image \(input)") }
    let w = Double(cg.width), h = Double(cg.height)
    let intr: CameraIntrinsics
    if let fx = number("fx") {
        intr = CameraIntrinsics(fx: fx, fy: number("fy") ?? fx, cx: number("cx") ?? w / 2, cy: number("cy") ?? h / 2, width: w, height: h)
    } else {
        intr = CameraIntrinsics(width: w, height: h, horizontalFOVDegrees: number("fov") ?? 60)
    }
    let pipeline = makePipeline(keepLandmarks: !switches.contains("no-landmarks"), threads: 2)
    let obs = pipeline.process(pixelBuffer: pb, timestamp: ProcessInfo.processInfo.systemUptime, intrinsics: intr)
    let enc = makeEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let obs, let data = try? enc.encode(obs) {
        print(String(decoding: data, as: UTF8.self))
    } else {
        print("null")
    }
    let t = pipeline.lastTimings.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.2f", $0.value))" }
    FileHandle.standardError.write("timings ms: \(t.joined(separator: " "))\n".data(using: .utf8)!)

case "batch":
    guard let outPath = flags["out"] else { fail("batch needs --out <obs.jsonl>") }
    guard let text = try? String(contentsOfFile: input, encoding: .utf8) else { fail("cannot read \(input)") }
    let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    guard FileManager.default.createFile(atPath: outPath, contents: nil), let out = FileHandle(forWritingAtPath: outPath) else {
        fail("cannot write \(outPath)")
    }
    struct Job: Decodable { let id: String; let image: String; let fx: Double; let fy: Double; let cx: Double; let cy: Double }
    struct Row: Encodable {
        let id: String; let observation: FaceObservation?; let irisDepth: Double?; let modelDepth: Double?; let error: String?
        enum K: String, CodingKey { case id, observation, irisDepth, modelDepth, error }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: K.self)
            try c.encode(id, forKey: .id)
            if let observation { try c.encode(observation, forKey: .observation) } else { try c.encodeNil(forKey: .observation) }
            if let irisDepth { try c.encode(irisDepth, forKey: .irisDepth) } else { try c.encodeNil(forKey: .irisDepth) }
            if let modelDepth { try c.encode(modelDepth, forKey: .modelDepth) } else { try c.encodeNil(forKey: .modelDepth) }
            try c.encodeIfPresent(error, forKey: .error)
        }
    }

    let workers = max(1, Int(number("workers") ?? Double(min(6, max(1, ProcessInfo.processInfo.activeProcessorCount / 2)))))
    let keep = !switches.contains("no-landmarks")
    let pipelines = (0..<workers).map { _ in makePipeline(keepLandmarks: keep, threads: 1) }
    let lock = NSLock()
    var next = 0, nextToWrite = 0, found = 0
    var pending: [Int: Data] = [:]
    let started = Date()

    DispatchQueue.concurrentPerform(iterations: workers) { w in
        let pipeline = pipelines[w]
        let enc = makeEncoder()
        while true {
            lock.lock()
            let k = next
            next += 1
            lock.unlock()
            if k >= lines.count { break }
            let row: Row
            if let job = try? JSONDecoder().decode(Job.self, from: Data(lines[k].utf8)) {
                row = autoreleasepool { () -> Row in
                    if let cg = loadImage(job.image), let pb = makePixelBuffer(from: cg) {
                        let intr = CameraIntrinsics(fx: job.fx, fy: job.fy, cx: job.cx, cy: job.cy,
                                                    width: Double(cg.width), height: Double(cg.height))
                        pipeline.reset()
                        let obs = pipeline.process(pixelBuffer: pb, timestamp: 0, intrinsics: intr)
                        return Row(id: job.id, observation: obs, irisDepth: obs == nil ? nil : pipeline.lastIrisDepth,
                                  modelDepth: obs == nil ? nil : pipeline.lastModelDepth, error: obs == nil ? "no face" : nil)
                    } else {
                        return Row(id: job.id, observation: nil, irisDepth: nil, modelDepth: nil, error: "unreadable image")
                    }
                }
            } else {
                let id = (try? JSONSerialization.jsonObject(with: Data(lines[k].utf8)) as? [String: Any])?["id"] as? String ?? "line\(k + 1)"
                row = Row(id: id, observation: nil, irisDepth: nil, modelDepth: nil, error: "bad input line")
            }
            var data = (try? enc.encode(row)) ?? Data("{\"id\":null,\"observation\":null}".utf8)
            data.append(0x0A)
            lock.lock()
            if row.observation != nil { found += 1 }
            pending[k] = data
            while let d = pending.removeValue(forKey: nextToWrite) {
                out.write(d)
                nextToWrite += 1
                if nextToWrite % 200 == 0 {
                    let rate = Double(nextToWrite) / Date().timeIntervalSince(started)
                    FileHandle.standardError.write("\(nextToWrite)/\(lines.count) (\(String(format: "%.1f", rate)) img/s)\n".data(using: .utf8)!)
                }
            }
            lock.unlock()
        }
    }
    try? out.close()
    let secs = Date().timeIntervalSince(started)
    FileHandle.standardError.write("done: \(lines.count) images, \(found) with a face, \(String(format: "%.1f", secs)) s, \(workers) workers\n".data(using: .utf8)!)

default:
    fail(usage)
}
