import CoreGraphics
import CoreVideo
import Foundation
import simd

/// BGRA (kCVPixelFormatType_32BGRA) pixel buffer drawn from a CGImage, for tests and CLIs.
/// Pixel values are copied without colour conversion when the image is RGB.
public func makePixelBuffer(from image: CGImage) -> CVPixelBuffer? {
    let w = image.width, h = image.height
    guard w > 0, h > 0 else { return nil }
    var out: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
    ]
    guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &out) == kCVReturnSuccess,
          let buffer = out else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let space = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    ctx.interpolationQuality = .none
    ctx.setBlendMode(.copy)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buffer
}

/// Read-only view of a locked BGRA buffer. Pixel centres are at integer coordinates (OpenCV convention).
struct BGRAImage {
    let base: UnsafePointer<UInt8>
    let width: Int
    let height: Int
    let stride: Int

    /// Bilinear sample with replicated border (MediaPipe ImageToTensor default). Returns RGB in 0…255.
    @inline(__always)
    func sampleClamped(_ x: Float, _ y: Float) -> SIMD3<Float> {
        let xf = x.rounded(.down), yf = y.rounded(.down)
        let ax = x - xf, ay = y - yf
        var x0 = Int(xf), y0 = Int(yf)
        var x1 = x0 + 1, y1 = y0 + 1
        x0 = min(max(x0, 0), width - 1); x1 = min(max(x1, 0), width - 1)
        y0 = min(max(y0, 0), height - 1); y1 = min(max(y1, 0), height - 1)
        let r0 = base + y0 * stride, r1 = base + y1 * stride
        let p00 = px(r0 + x0 * 4), p10 = px(r0 + x1 * 4), p01 = px(r1 + x0 * 4), p11 = px(r1 + x1 * 4)
        let top = p00 + (p10 - p00) * ax
        let bot = p01 + (p11 - p01) * ax
        return top + (bot - top) * ay
    }

    /// Bilinear sample with a constant zero border (cv2.warpPerspective default). Returns RGB in 0…255.
    @inline(__always)
    func sampleZero(_ x: Float, _ y: Float) -> SIMD3<Float> {
        let xf = x.rounded(.down), yf = y.rounded(.down)
        let ax = x - xf, ay = y - yf
        let x0 = Int(xf), y0 = Int(yf)
        if x0 >= 0, y0 >= 0, x0 + 1 < width, y0 + 1 < height {
            let r0 = base + y0 * stride + x0 * 4, r1 = r0 + stride
            let p00 = px(r0), p10 = px(r0 + 4), p01 = px(r1), p11 = px(r1 + 4)
            let top = p00 + (p10 - p00) * ax
            let bot = p01 + (p11 - p01) * ax
            return top + (bot - top) * ay
        }
        if x0 < -1 || y0 < -1 || x0 >= width || y0 >= height { return .zero }
        func at(_ xi: Int, _ yi: Int) -> SIMD3<Float> {
            (xi >= 0 && yi >= 0 && xi < width && yi < height) ? px(base + yi * stride + xi * 4) : .zero
        }
        let top = at(x0, y0) * (1 - ax) + at(x0 + 1, y0) * ax
        let bot = at(x0, y0 + 1) * (1 - ax) + at(x0 + 1, y0 + 1) * ax
        return top * (1 - ay) + bot * ay
    }

    @inline(__always)
    private func px(_ p: UnsafePointer<UInt8>) -> SIMD3<Float> {
        SIMD3<Float>(Float(p[2]), Float(p[1]), Float(p[0]))  // BGRA -> RGB
    }
}

/// A rotated square region of interest in image pixels (MediaPipe NormalizedRect, de-normalised).
struct FaceROI: Equatable {
    var center: SIMD2<Double>
    var size: Double
    /// Radians; positive rotates the ROI's +x axis toward image +y (clockwise on screen).
    var rotation: Double

    /// Image position of a point given as a fraction (0…1) of the ROI, before rotation.
    func imagePoint(u: Double, v: Double) -> SIMD2<Double> {
        let dx = (u - 0.5) * size, dy = (v - 0.5) * size
        let c = cos(rotation), s = sin(rotation)
        return center + SIMD2(c * dx - s * dy, s * dx + c * dy)
    }
}

enum Crops {
    /// Warps `roi` to an n×n NHWC RGB tensor in [0,1] (replicated border), like MediaPipe's CPU ImageToTensor:
    /// output pixel (i, j) samples the image at roi(i/n, j/n). Returns the mean Rec.601 luma (0…1) of the
    /// central 2/3 of the crop (the face box before the ×1.5 expansion).
    static func meshInput(_ img: BGRAImage, roi: FaceROI, n: Int, into out: UnsafeMutablePointer<Float>) -> Double {
        let o = roi.imagePoint(u: 0, v: 0)
        let du = (roi.imagePoint(u: 1, v: 0) - o) / Double(n)
        let dv = (roi.imagePoint(u: 0, v: 1) - o) / Double(n)
        let ox = Float(o.x), oy = Float(o.y)
        let dux = Float(du.x), duy = Float(du.y), dvx = Float(dv.x), dvy = Float(dv.y)
        let scale: Float = 1 / 255
        let lo = n / 6, hi = n - n / 6
        var lumaSum: Float = 0
        for j in 0..<n {
            let fj = Float(j)
            var x = ox + dvx * fj, y = oy + dvy * fj
            var p = out + j * n * 3
            let inBand = j >= lo && j < hi
            for i in 0..<n {
                let c = img.sampleClamped(x, y) * scale
                p[0] = c.x; p[1] = c.y; p[2] = c.z
                if inBand && i >= lo && i < hi { lumaSum += 0.299 * c.x + 0.587 * c.y + 0.114 * c.z }
                p += 3
                x += dux; y += duy
            }
        }
        let count = Float((hi - lo) * (hi - lo))
        return Double(lumaSum / count)
    }

    /// Perspective warp to an n×n NCHW tensor normalised with ImageNet mean/std (RGB), zero border, like
    /// cv2.warpPerspective(image, H, (n, n)) followed by ptgaze's ETH-XGaze transform. `inverse` maps output
    /// pixels to image pixels.
    static func gazeInput(_ img: BGRAImage, inverse h: simd_double3x3, n: Int, into out: UnsafeMutablePointer<Float>) {
        let mean = SIMD3<Float>(0.485, 0.456, 0.406) * 255
        let invStd = 1 / (SIMD3<Float>(0.229, 0.224, 0.225) * 255)
        let plane = n * n
        for j in 0..<n {
            for i in 0..<n {
                let q = h * SIMD3<Double>(Double(i), Double(j), 1)
                let c: SIMD3<Float>
                if q.z > 1e-9 {
                    c = img.sampleZero(Float(q.x / q.z), Float(q.y / q.z))
                } else {
                    c = .zero
                }
                let v = (c - mean) * invStd
                let k = j * n + i
                out[k] = v.x; out[plane + k] = v.y; out[2 * plane + k] = v.z
            }
        }
    }

    /// `gazeInput`'s scaling, for patch replay.
    static let gazeMean = SIMD3<Float>(0.485, 0.456, 0.406) * 255
    static let gazeStd = SIMD3<Float>(0.229, 0.224, 0.225) * 255

    /// The 8-bit row-major RGB patch behind a `gazeInput` tensor (its pixel values, rounded).
    static func gazePatchBytes(fromInput t: UnsafePointer<Float>, n: Int) -> [UInt8] {
        let plane = n * n
        var rgb = [UInt8](repeating: 0, count: plane * 3)
        rgb.withUnsafeMutableBufferPointer { out in
            for k in 0..<plane {
                let c = SIMD3<Float>(t[k], t[plane + k], t[2 * plane + k]) * gazeStd + gazeMean
                let q = c.rounded(.toNearestOrAwayFromZero).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
                out[3 * k] = UInt8(q.x); out[3 * k + 1] = UInt8(q.y); out[3 * k + 2] = UInt8(q.z)
            }
        }
        return rgb
    }

    /// Row-major RGB patch → NCHW tensor with `gazeInput`'s normalisation.
    static func normalizeGazeInput(rgb: [UInt8], n: Int, into out: UnsafeMutablePointer<Float>) {
        let invStd = 1 / gazeStd
        let plane = n * n
        for k in 0..<plane {
            let v = (SIMD3<Float>(Float(rgb[3 * k]), Float(rgb[3 * k + 1]), Float(rgb[3 * k + 2])) - gazeMean) * invStd
            out[k] = v.x; out[plane + k] = v.y; out[2 * plane + k] = v.z
        }
    }
}
