import COnnxRuntime
import Foundation

public struct OrtError: Error, CustomStringConvertible {
    public let description: String
}

public struct OrtOutput {
    public let name: String
    public let shape: [Int]
    public let data: [Float]
}

/// A CPU ONNX Runtime session for models with a single float32 input tensor. Not thread-safe:
/// use each session from one queue.
public final class OrtSession {
    private let handle: OpaquePointer
    public let inputNames: [String]
    public let outputNames: [String]

    public init(modelURL: URL, threads: Int = 2) throws {
        var err = [CChar](repeating: 0, count: 512)
        guard let h = sl_session_create(modelURL.path, Int32(threads), &err, err.count) else {
            throw OrtError(description: "Failed to load \(modelURL.lastPathComponent): \(String(cString: err))")
        }
        handle = h
        inputNames = (0..<sl_session_input_count(h)).map { String(cString: sl_session_input_name(h, $0)) }
        outputNames = (0..<sl_session_output_count(h)).map { String(cString: sl_session_output_name(h, $0)) }
    }

    deinit { sl_session_destroy(handle) }

    /// Runs the model. `input` must contain `shape.reduce(1, *)` values.
    public func run(input: UnsafeBufferPointer<Float>, shape: [Int]) throws -> [OrtOutput] {
        precondition(input.count == shape.reduce(1, *), "input size does not match shape")
        var err = [CChar](repeating: 0, count: 512)
        let dims = shape.map(Int64.init)
        guard sl_session_run(handle, input.baseAddress, dims, dims.count, &err, err.count) == 0 else {
            throw OrtError(description: "Inference failed: \(String(cString: err))")
        }
        return try outputNames.indices.map { i in
            var count = 0
            var ptr: UnsafePointer<Float>?
            guard sl_session_output_data(handle, i, &ptr, &count, &err, err.count) == 0 else {
                throw OrtError(description: "Reading output \(outputNames[i]) failed: \(String(cString: err))")
            }
            var outDims = [Int64](repeating: 0, count: 8)
            var rank = 0
            guard sl_session_output_shape(handle, i, &outDims, outDims.count, &rank, &err, err.count) == 0 else {
                throw OrtError(description: "Reading the shape of output \(outputNames[i]) failed: \(String(cString: err))")
            }
            guard rank <= outDims.count else {
                throw OrtError(description: "Output \(outputNames[i]) has rank \(rank); at most \(outDims.count) is supported")
            }
            let data = ptr.map { Array(UnsafeBufferPointer(start: $0, count: count)) } ?? []
            return OrtOutput(name: outputNames[i], shape: outDims.prefix(rank).map(Int.init), data: data)
        }
    }

    public func run(input: [Float], shape: [Int]) throws -> [OrtOutput] {
        try input.withUnsafeBufferPointer { try run(input: $0, shape: shape) }
    }
}
