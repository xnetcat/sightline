// swiftc -O tools/unigaze_coreml_bench.swift -o <out> ; <out> model.mlpackage patch0.f32 [ALL|CPU_AND_NE|CPU_AND_GPU]
import CoreML
import Foundation
let a = CommandLine.arguments
let pkg = URL(fileURLWithPath: a[1]); let data = try! Data(contentsOf: URL(fileURLWithPath: a[2]))
let cu: MLComputeUnits = a.count > 3 ? (a[3] == "CPU_AND_NE" ? .cpuAndNeuralEngine : a[3] == "CPU_AND_GPU" ? .cpuAndGPU : .all) : .all
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
var t0 = now()
let compiled = try! MLModel.compileModel(at: pkg)
let tCompile = now() - t0
let cfg = MLModelConfiguration(); cfg.computeUnits = cu
t0 = now(); let model = try! MLModel(contentsOf: compiled, configuration: cfg); let tLoad = now() - t0
let arr = try! MLMultiArray(shape: [1, 3, 224, 224], dataType: .float32)
data.withUnsafeBytes { raw in memcpy(arr.dataPointer, raw.baseAddress!, 3 * 224 * 224 * 4) }
let inp = try! MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: arr)])
for _ in 0..<20 { _ = try! model.prediction(from: inp) }
var ts = [Double](); var last: MLMultiArray!
for _ in 0..<200 { let s = now(); let o = try! model.prediction(from: inp); ts.append(now() - s); last = o.featureValue(for: "gaze")!.multiArrayValue! }
ts.sort()
let p = last[0].doubleValue * 180 / .pi, y = last[1].doubleValue * 180 / .pi
print(String(format: "swift %@: compile %.0f ms, load %.0f ms, median %.2f ms, p95 %.2f ms, gaze pitch/yaw deg = %.4f %.4f", a.count > 3 ? a[3] : "ALL", tCompile, tLoad, ts[100], ts[190], p, y))
