import CoreGraphics
import Foundation
import ImageIO
import SightlineTypes
import UniformTypeIdentifiers
import simd

/// The normalised face patch the gaze network saw for one frame: the warped 224×224 RGB pixels before the
/// ImageNet mean/std scaling (bilinear samples rounded to 8 bits), and the normalising rotation that maps the
/// network's (pitch, yaw) back to the camera frame (`FaceObservation.networkGaze`).
public struct GazePatch: Sendable {
    public static let size = FacePipeline.gazeSize

    /// Row-major RGB, `size · size · 3` bytes.
    public var rgb: [UInt8]
    /// Camera → normalised camera.
    public var normalizingRotation: simd_double3x3
    /// The network's output for the frame, (pitch, yaw) in the normalised camera frame, computed on the unrounded
    /// samples (not stored in session files; lets tests separate rounding from the angle convention).
    public var networkOutput: SIMD2<Double>

    public init(rgb: [UInt8], normalizingRotation: simd_double3x3, networkOutput: SIMD2<Double> = .zero) {
        self.rgb = rgb; self.normalizingRotation = normalizingRotation; self.networkOutput = networkOutput
    }

    /// The normalising rotation as 9 numbers, row by row (how session files store it).
    public var normalizationRows: [Double] {
        let r = normalizingRotation.transpose  // columns of the transpose are the rows
        return [r.columns.0, r.columns.1, r.columns.2].flatMap { [$0.x, $0.y, $0.z] }
    }

    public static func rotation(rows m: [Double]) -> simd_double3x3? {
        guard m.count == 9 else { return nil }
        return simd_double3x3(rows: [SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8])])
    }

    /// Network output (normalised camera frame) → gaze angles in the camera frame, as the live pipeline does.
    public static func denormalize(pitch: Double, yaw: Double, normalizingRotation: simd_double3x3) -> GazeAngles {
        FacePipeline.denormalizeGaze(pitch: pitch, yaw: yaw, normalizingRotation: normalizingRotation)
    }

    // MARK: Files

    public enum Format: Sendable {
        case png
        case jpeg(quality: Double)
        public var fileExtension: String {
            switch self {
            case .png: return "png"
            case .jpeg: return "jpg"
            }
        }
    }

    /// Encodes the pixels (sRGB-tagged, no colour conversion).
    public func encoded(as format: Format) -> Data? {
        let n = Self.size
        guard rgb.count == n * n * 3, let provider = CGDataProvider(data: Data(rgb) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: n * 3, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        let type: UTType, options: [CFString: Any]
        switch format {
        case .png: type = .png; options = [:]
        case .jpeg(let quality): type = .jpeg; options = [kCGImageDestinationLossyCompressionQuality: quality]
        }
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// Row-major RGB bytes of a patch file written by `encoded(as:)` (drawn in the file's own colour space, so the
    /// stored values come back unchanged).
    public static func decodeRGB(_ data: Data) -> [UInt8]? {
        let n = size
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == n, image.height == n else { return nil }
        let space = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drawn else { return nil }
        var rgb = [UInt8](repeating: 0, count: n * n * 3)
        for i in 0..<(n * n) {
            rgb[3 * i] = rgba[4 * i]; rgb[3 * i + 1] = rgba[4 * i + 1]; rgb[3 * i + 2] = rgba[4 * i + 2]
        }
        return rgb
    }
}

/// A gaze network (ETH-XGaze interface: `input` [1,3,224,224] ImageNet-normalised RGB → [1,2] pitch, yaw in the
/// normalised camera frame) run on saved patches. Not thread-safe.
public final class GazeNetwork {
    public static let fileName = "gaze_xgaze_resnet18.onnx"
    private let session: OrtSession
    private var input = [Float](repeating: 0, count: 3 * GazePatch.size * GazePatch.size)

    public init(modelDirectory: URL, threads: Int = 2) throws {
        session = try OrtSession(modelURL: modelDirectory.appendingPathComponent(Self.fileName), threads: threads)
    }

    /// (pitch, yaw) in radians, normalised camera frame.
    public func run(rgb: [UInt8]) -> (pitch: Double, yaw: Double)? {
        let n = GazePatch.size
        guard rgb.count == n * n * 3 else { return nil }
        input.withUnsafeMutableBufferPointer { Crops.normalizeGazeInput(rgb: rgb, n: n, into: $0.baseAddress!) }
        guard let out = try? input.withUnsafeBufferPointer({ try session.run(input: $0, shape: [1, 3, n, n]) }),
              let d = out.first?.data, d.count >= 2 else { return nil }
        return (Double(d[0]), Double(d[1]))
    }
}
