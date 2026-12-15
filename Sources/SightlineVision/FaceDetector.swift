import CoreVideo
import Foundation
import Vision

/// Face acquisition with Apple's Vision framework (only used when no face is being tracked).
final class FaceDetector {
    struct Detection {
        /// Face box in image pixels, top-left origin.
        var rect: CGRect
        /// In-plane rotation, radians, positive = clockwise on screen (MediaPipe ROI convention). Nil if unknown.
        var roll: Double?
    }

    private let request: VNDetectFaceRectanglesRequest = {
        let r = VNDetectFaceRectanglesRequest()
        r.revision = VNDetectFaceRectanglesRequestRevision3
        return r
    }()

    /// The largest face in the frame, or nil.
    func detect(_ buffer: CVPixelBuffer) -> Detection? {
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let faces = request.results, !faces.isEmpty else { return nil }
        let best = faces.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }!
        let w = Double(CVPixelBufferGetWidth(buffer)), h = Double(CVPixelBufferGetHeight(buffer))
        let b = best.boundingBox  // normalised, bottom-left origin
        let rect = CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h)
        // Vision's roll is counter-clockwise-positive in its bottom-left-origin frame, i.e. clockwise on screen
        // corresponds to negative roll.
        let roll = best.roll.map { -$0.doubleValue }
        return Detection(rect: rect, roll: roll)
    }
}
