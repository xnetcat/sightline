import AppKit
import AVFoundation
import SwiftUI

/// Mirrored live camera preview (like a mirror). Overlays drawn on top must flip x to match.
public struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    /// Called once with what the preview connection reports after mirroring was applied (diagnostics).
    var onMirroringApplied: ((String) -> Void)?

    public init(session: AVCaptureSession, onMirroringApplied: ((String) -> Void)? = nil) {
        self.session = session
        self.onMirroringApplied = onMirroringApplied
    }

    public func makeNSView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.wantsLayer = true
        v.onMirroringApplied = onMirroringApplied
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        v.startMirroring()
        return v
    }

    public func updateNSView(_ v: PreviewView, context: Context) { v.startMirroring() }

    public static func dismantleNSView(_ v: PreviewView, coordinator: ()) { v.stopMirroring() }

    public final class PreviewView: NSView {
        public override func makeBackingLayer() -> CALayer { AVCaptureVideoPreviewLayer() }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onMirroringApplied: ((String) -> Void)?
        private var timer: Timer?
        private var applied = false

        /// The layer's connection only exists once the session has its camera input, which can be well
        /// after this view is created (the camera starts asynchronously). Setting mirroring once at
        /// creation therefore silently does nothing, so keep trying until it sticks, and keep checking:
        /// a session that is reconfigured gets a new connection with mirroring off again.
        func startMirroring() {
            applyMirroring()
            guard timer == nil else { return }
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyMirroring() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func stopMirroring() { timer?.invalidate(); timer = nil }

        private func applyMirroring() {
            guard let c = previewLayer.connection else { applied = false; return }
            guard c.isVideoMirroringSupported else {
                if !applied { applied = true; onMirroringApplied?("preview mirroring not supported by the connection") }
                return
            }
            if c.automaticallyAdjustsVideoMirroring { c.automaticallyAdjustsVideoMirroring = false }
            if !c.isVideoMirrored { c.isVideoMirrored = true; applied = false }
            if !applied {
                applied = true
                onMirroringApplied?("preview mirrored: \(c.isVideoMirrored), automatic \(c.automaticallyAdjustsVideoMirroring)")
            }
        }
    }
}
