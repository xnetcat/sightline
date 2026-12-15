import AppKit
import Accelerate
import Foundation
import SightlineTypes

public struct RecordedSample: Codable, Equatable, Sendable {
    /// Seconds since the recording started.
    public var t: Double
    public var x: Double
    public var y: Double
    public var rawX: Double
    public var rawY: Double
    public var confidence: Double
    public var fixation: Bool
    public var onScreen: Bool

    public init(t: Double, x: Double, y: Double, rawX: Double, rawY: Double, confidence: Double, fixation: Bool, onScreen: Bool = true) {
        self.t = t; self.x = x; self.y = y; self.rawX = rawX; self.rawY = rawY
        self.confidence = confidence; self.fixation = fixation; self.onScreen = onScreen
    }
}

public struct RecordedFixation: Codable, Equatable, Sendable {
    public var start: Double
    public var duration: Double
    public var x: Double
    public var y: Double
}

public struct RecordedSession: Codable, Equatable, Sendable {
    public var samples: [RecordedSample]
    public var fixations: [RecordedFixation]
    public var duration: Double
    public var screenWidth: Double
    public var screenHeight: Double

    public init(samples: [RecordedSample], fixations: [RecordedFixation]? = nil, duration: Double? = nil,
                screenWidth: Double, screenHeight: Double) {
        self.samples = samples
        self.fixations = fixations ?? Self.detectFixations(in: samples)
        self.duration = duration ?? (samples.last?.t ?? 0)
        self.screenWidth = screenWidth; self.screenHeight = screenHeight
    }

    /// Runs of consecutive fixation-flagged samples that stay within `radius` points of their centroid.
    public static func detectFixations(in samples: [RecordedSample], minDuration: Double = 0.1,
                                       maxGap: Double = 0.2, radius: Double = 60) -> [RecordedFixation] {
        var out: [RecordedFixation] = []
        var run: [RecordedSample] = []
        func flush() {
            if let first = run.first, let last = run.last, last.t - first.t >= minDuration {
                let n = Double(run.count)
                out.append(RecordedFixation(start: first.t, duration: last.t - first.t,
                                            x: run.reduce(0) { $0 + $1.x } / n, y: run.reduce(0) { $0 + $1.y } / n))
            }
            run = []
        }
        for s in samples {
            guard s.fixation else { flush(); continue }
            if let last = run.last {
                let n = Double(run.count)
                let cx = run.reduce(0) { $0 + $1.x } / n, cy = run.reduce(0) { $0 + $1.y } / n
                if s.t - last.t > maxGap || hypot(s.x - cx, s.y - cy) > radius { flush() }
            }
            run.append(s)
        }
        flush()
        return out
    }

    // MARK: Export

    public func exportCSV(to url: URL) throws {
        var s = "t,x,y,rawX,rawY,confidence,fixation,onScreen\n"
        s.reserveCapacity(samples.count * 64)
        for p in samples {
            s += "\(p.t),\(p.x),\(p.y),\(p.rawX),\(p.rawY),\(p.confidence),\(p.fixation ? 1 : 0),\(p.onScreen ? 1 : 0)\n"
        }
        try s.write(to: url, atomically: true, encoding: .utf8)
    }

    public func exportJSON(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    public static func loadJSON(from url: URL) throws -> RecordedSession {
        try JSONDecoder().decode(RecordedSession.self, from: Data(contentsOf: url))
    }

    // MARK: Heatmap

    /// Dwell-weighted density on a coarse grid (about 320 cells wide), blurred and normalised to 0…1.
    /// Internal resolution is independent of the output size, so cost does not grow with the image.
    func densityGrid() -> (cells: [Float], width: Int, height: Int) {
        let gw = 320
        let gh = max(Int((Double(gw) * screenHeight / max(screenWidth, 1)).rounded()), 1)
        var grid = [Float](repeating: 0, count: gw * gh)
        guard screenWidth > 0, screenHeight > 0 else { return (grid, gw, gh) }
        for i in samples.indices {
            let s = samples[i]
            guard s.onScreen, s.confidence >= 0.3, s.x >= 0, s.y >= 0, s.x < screenWidth, s.y < screenHeight else { continue }
            let dt = i + 1 < samples.count ? samples[i + 1].t - s.t : 1.0 / 30
            let w = Float(min(max(dt, 0), 0.25))
            let gx = Int(s.x / screenWidth * Double(gw)), gy = Int(s.y / screenHeight * Double(gh))
            grid[min(gy, gh - 1) * gw + min(gx, gw - 1)] += w
        }
        // Separable gaussian blur, sigma about 3.5% of the width.
        let sigma = Float(gw) * 0.035
        let r = Int(ceil(sigma * 3))
        var kernel = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let ksum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / ksum }
        var tmp = [Float](repeating: 0, count: gw * gh)
        for y in 0..<gh {
            for x in 0..<gw {
                let v = grid[y * gw + x]
                if v == 0 { continue }
                for k in -r...r where x + k >= 0 && x + k < gw { tmp[y * gw + x + k] += v * kernel[k + r] }
            }
        }
        var out = [Float](repeating: 0, count: gw * gh)
        for y in 0..<gh {
            for x in 0..<gw {
                let v = tmp[y * gw + x]
                if v == 0 { continue }
                for k in -r...r where y + k >= 0 && y + k < gh { out[(y + k) * gw + x] += v * kernel[k + r] }
            }
        }
        var maxV: Float = 0
        vDSP_maxv(out, 1, &maxV, vDSP_Length(out.count))
        if maxV > 0 { var inv = 1 / maxV; vDSP_vsmul(out, 1, &inv, &out, 1, vDSP_Length(out.count)) }
        return (out, gw, gh)
    }

    private static let ramp: [(v: Float, r: Float, g: Float, b: Float)] = [
        (0.0, 0.001, 0.000, 0.014), (0.2, 0.258, 0.039, 0.406), (0.4, 0.578, 0.148, 0.404),
        (0.6, 0.865, 0.317, 0.226), (0.8, 0.987, 0.645, 0.040), (1.0, 0.988, 0.998, 0.645),
    ]

    /// RGBA (premultiplied) bytes, `width * height * 4`, top row first.
    func heatmapPixels(width: Int, height: Int) -> [UInt8] {
        let (grid, gw, gh) = densityGrid()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ramp = Self.ramp
        pixels.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            let ptr = UnsafeMutableRawPointer(base)
            DispatchQueue.concurrentPerform(iterations: height) { py in
                let row = ptr.advanced(by: py * width * 4).assumingMemoryBound(to: UInt8.self)
                let fy = min(max((Float(py) + 0.5) / Float(height) * Float(gh) - 0.5, 0), Float(gh - 1))
                let y0 = Int(fy), y1 = min(y0 + 1, gh - 1), ty = fy - Float(y0)
                for px in 0..<width {
                    let fx = min(max((Float(px) + 0.5) / Float(width) * Float(gw) - 0.5, 0), Float(gw - 1))
                    let x0 = Int(fx), x1 = min(x0 + 1, gw - 1), tx = fx - Float(x0)
                    let top = grid[y0 * gw + x0] * (1 - tx) + grid[y0 * gw + x1] * tx
                    let bot = grid[y1 * gw + x0] * (1 - tx) + grid[y1 * gw + x1] * tx
                    let v = top * (1 - ty) + bot * ty
                    guard v > 0.01 else { continue }
                    var seg = 0
                    while seg < ramp.count - 2 && v > ramp[seg + 1].v { seg += 1 }
                    let a = ramp[seg], b = ramp[seg + 1]
                    let u = min(max((v - a.v) / (b.v - a.v), 0), 1)
                    let t = min(max((v - 0.02) / 0.33, 0), 1)
                    let alpha = t * t * (3 - 2 * t) * 0.92
                    let o = px * 4
                    row[o] = UInt8(((a.r + (b.r - a.r) * u) * alpha * 255).rounded())
                    row[o + 1] = UInt8(((a.g + (b.g - a.g) * u) * alpha * 255).rounded())
                    row[o + 2] = UInt8(((a.b + (b.b - a.b) * u) * alpha * 255).rounded())
                    row[o + 3] = UInt8((alpha * 255).rounded())
                }
            }
        }
        return pixels
    }

    /// A transparent image with the gaze density drawn through an inferno-like colour ramp
    /// (alpha grows with density), ready to lay over a screenshot or a dark canvas.
    public func heatmapImage(size: CGSize) -> NSImage {
        let w = max(Int(size.width), 1), h = max(Int(size.height), 1)
        var pixels = heatmapPixels(width: w, height: h)
        let image: CGImage? = pixels.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        guard let image else { return NSImage(size: size) }
        return NSImage(cgImage: image, size: size)
    }
}
