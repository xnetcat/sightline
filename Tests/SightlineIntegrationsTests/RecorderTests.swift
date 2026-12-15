import AppKit
import Foundation
import Testing
@testable import SightlineIntegrations

@MainActor
struct SessionRecorderTests {
    /// Dense cluster at (400,300), lighter cluster at (1100,700), a few strays.
    static func syntheticSession(seconds: Double = 600) -> RecordedSession {
        var samples: [RecordedSample] = []
        var rng = SystemRandomNumberGenerator()
        var t = 0.0
        while t < seconds {
            let phase = Int(t / 2) % 4
            let (cx, cy): (Double, Double) = phase < 2 ? (400, 300) : (phase == 2 ? (1100, 700) : (Double.random(in: 100...1400, using: &rng), Double.random(in: 100...900, using: &rng)))
            let x = cx + Double.random(in: -25...25, using: &rng), y = cy + Double.random(in: -25...25, using: &rng)
            samples.append(RecordedSample(t: t, x: x, y: y, rawX: x + 4, rawY: y - 3, confidence: 0.9, fixation: phase < 3))
            t += 1.0 / 30
        }
        return RecordedSession(samples: samples, screenWidth: 1512, screenHeight: 982)
    }

    @Test func recorderCollectsSamples() {
        let engine = FakeEngine()
        let rec = SessionRecorder(engine: engine)
        engine.push(snapshot(gaze(at: CGPoint(x: 1, y: 1), t: 5)))   // before start: ignored
        rec.start()
        for i in 0..<10 {
            let s = snapshot(gaze(at: CGPoint(x: Double(i) * 10, y: 50), t: 100 + Double(i) / 30))
            engine.push(s); engine.push(s)   // duplicate frame
        }
        engine.push(snapshot(nil, status: .searching))
        let session = rec.stop()
        #expect(!rec.isRecording)
        #expect(session.samples.count == 10)
        #expect(session.samples[0].t == 0)
        #expect(abs(session.duration - 9.0 / 30) < 1e-9)
        #expect(session.screenWidth == 1512)
    }

    @Test func exportsRoundTrip() throws {
        let session = Self.syntheticSession(seconds: 30)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let json = dir.appendingPathComponent("s.json"), csv = dir.appendingPathComponent("s.csv")
        try session.exportJSON(to: json)
        #expect(try RecordedSession.loadJSON(from: json) == session)
        try session.exportCSV(to: csv)
        let lines = try String(contentsOf: csv, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == session.samples.count + 1)
        #expect(lines[0] == "t,x,y,rawX,rawY,confidence,fixation,onScreen")
        let f = lines[1].split(separator: ",")
        #expect(f.count == 8 && Double(f[1]) == session.samples[0].x)
    }

    @Test func detectsFixations() {
        let s = Self.syntheticSession(seconds: 20)
        #expect(!s.fixations.isEmpty)
        let first = s.fixations[0]
        #expect(abs(first.x - 400) < 30 && abs(first.y - 300) < 30)
        #expect(first.duration > 3)   // 4 s dwell
    }

    @Test func heatmapPeaksAtDensestCluster() {
        let session = Self.syntheticSession()
        let grid = session.densityGrid()
        let idx = grid.cells.indices.max { grid.cells[$0] < grid.cells[$1] }!
        let px = (Double(idx % grid.width) + 0.5) / Double(grid.width) * 1512
        let py = (Double(idx / grid.width) + 0.5) / Double(grid.height) * 982
        #expect(abs(px - 400) < 40 && abs(py - 300) < 40)

        let (w, h) = (756, 491)
        let pixels = session.heatmapPixels(width: w, height: h)
        var best = 0, bestA = -1
        for i in 0..<(w * h) where Int(pixels[i * 4 + 3]) + Int(pixels[i * 4]) > bestA { bestA = Int(pixels[i * 4 + 3]) + Int(pixels[i * 4]); best = i }
        #expect(abs(Double(best % w) / Double(w) * 1512 - 400) < 50 && abs(Double(best / w) / Double(h) * 982 - 300) < 50)
        // Empty corner is transparent.
        #expect(pixels[3] == 0)
    }

    /// Cost guard without a wall-clock limit (which fails on a loaded machine): the density grid has a fixed size
    /// whatever the output size, and rendering costs about as much as a plain per-pixel pass over the same image,
    /// timed alongside it in this process (interleaved, fastest of several runs, so load slows both alike).
    @Test func heatmapCostStaysProportionalToItsWork() {
        let session = Self.syntheticSession()
        #expect(session.densityGrid().width == 320)
        let (w, h) = (756, 491)
        // Reference: one bilinear lookup and a little arithmetic per output pixel, single-threaded.
        let grid = [Float](repeating: 0.5, count: 320 * 208)
        func reference() -> [UInt8] {
            var out = [UInt8](repeating: 0, count: w * h * 4)
            for py in 0..<h {
                let fy = Float(py) / Float(h) * 207, y0 = Int(fy), ty = fy - Float(y0)
                for px in 0..<w {
                    let fx = Float(px) / Float(w) * 319, x0 = Int(fx), tx = fx - Float(x0)
                    let v = (grid[y0 * 320 + x0] * (1 - tx) + grid[y0 * 320 + x0 + 1] * tx) * (1 - ty) + grid[(y0 + 1) * 320 + x0] * ty
                    out[(py * w + px) * 4 + 3] = UInt8(min(max(v * 255, 0), 255))
                }
            }
            return out
        }
        var heat: [Double] = [], ref: [Double] = []
        for _ in 0..<5 {
            var t = Date()
            _ = session.heatmapPixels(width: w, height: h)
            heat.append(Date().timeIntervalSince(t))
            t = Date()
            _ = reference()
            ref.append(Date().timeIntervalSince(t))
        }
        let ratio = heat.min()! / ref.min()!
        print("[speed] heatmap \(w)x\(h): fastest \(String(format: "%.3f", heat.min()!)) s, reference pass \(String(format: "%.3f", ref.min()!)) s, ratio \(String(format: "%.2f", ratio))")
        // Measured about 3-12 (more when load leaves the parallel rows little room); a grid tied to the output size or
        // a blur per output pixel costs one to two orders of magnitude more.
        #expect(ratio < 40)
    }

    @Test func heatmapRendersToPNG() throws {
        let img = Self.syntheticSession().heatmapImage(size: CGSize(width: 756, height: 491))
        let rep = NSBitmapImageRep(cgImage: img.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
        let png = rep.representation(using: .png, properties: [:])!
        #expect(png.count > 1000)
        if let path = ProcessInfo.processInfo.environment["HEATMAP_PNG"] {
            // Composite on a dark canvas so the result is easy to inspect.
            let canvas = NSImage(size: img.size)
            canvas.lockFocus()
            NSColor(white: 0.1, alpha: 1).setFill(); NSRect(origin: .zero, size: img.size).fill()
            img.draw(in: NSRect(origin: .zero, size: img.size))
            canvas.unlockFocus()
            let r = NSBitmapImageRep(data: canvas.tiffRepresentation!)!
            try r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        }
    }
}
