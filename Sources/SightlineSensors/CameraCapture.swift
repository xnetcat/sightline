import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

public struct CameraFormatInfo: Sendable {
    public let width: Int
    public let height: Int
    public let minFPS: Double
    public let maxFPS: Double
}

public enum CameraCaptureError: Error, Sendable {
    /// No built-in camera is available (external cameras and iPhones are never used).
    case noCamera
    case notAuthorized
    case configurationFailed(String)
    case runtime(String)
    case disconnected
    /// The system interrupted the session (another app took the camera, the lid closed, ...).
    case interrupted
}

/// What the device choice needs to know about one camera, so the rule can be tested without hardware.
public struct CameraCandidate: Sendable, Equatable {
    public var uniqueID: String
    /// `AVCaptureDevice.DeviceType` raw value.
    public var deviceType: String
    public var isContinuityCamera: Bool
    public var isConnected: Bool

    public init(uniqueID: String, deviceType: String, isContinuityCamera: Bool, isConnected: Bool) {
        self.uniqueID = uniqueID; self.deviceType = deviceType; self.isContinuityCamera = isContinuityCamera; self.isConnected = isConnected
    }

    /// Only the camera in the lid: the gaze geometry assumes its position above the built-in display. USB webcams
    /// (`.external`), Continuity Camera (an iPhone) and Desk View are rejected.
    public var isBuiltIn: Bool {
        deviceType == AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue && !isContinuityCamera && isConnected
    }

    /// The built-in camera's id among `candidates`, or nil.
    public static func chooseBuiltIn(from candidates: [CameraCandidate]) -> String? {
        candidates.first(where: \.isBuiltIn)?.uniqueID
    }
}

/// AVFoundation capture of the built-in camera as BGRA frames.
/// Thread safety: `start()`/`stop()` may be called from any thread (they hop to an internal serial session queue;
/// `startRunning` never runs on the caller's thread). `onFrame` is called on the dedicated serial queue
/// "sightline.camera.frames"; `onError` on the same queue or the session queue. Set callbacks before start().
public final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    public let session = AVCaptureSession()
    public var onFrame: ((CVPixelBuffer, TimeInterval) -> Void)?
    public var onError: ((CameraCaptureError) -> Void)?

    private let sessionQueue = DispatchQueue(label: "sightline.camera.session")
    private let frameQueue = DispatchQueue(label: "sightline.camera.frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private let lock = NSLock()
    private var _frameSize = CGSize.zero
    private var _isRunning = false
    private var wantsRunning = false
    private var configured = false
    private var observersInstalled = false
    private var device: AVCaptureDevice?
    private let preferredWidth: Int, preferredHeight: Int, fps: Int
    private var observers: [NSObjectProtocol] = []
    private var hostClockConvert: Bool = false

    public static var authorizationStatus: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .video) }
    /// Triggers the system camera prompt when status is notDetermined.
    public static func requestAccess() async -> Bool { await AVCaptureDevice.requestAccess(for: .video) }

    // System video effects (user-controlled from the menu bar; read-only here).
    public static var isCenterStageActive: Bool { AVCaptureDevice.isCenterStageEnabled }
    public static var isPortraitEffectActive: Bool { AVCaptureDevice.isPortraitEffectEnabled }
    public static var isStudioLightActive: Bool { AVCaptureDevice.isStudioLightEnabled }
    public var isCenterStageActive: Bool { Self.isCenterStageActive }
    public var isPortraitEffectActive: Bool { Self.isPortraitEffectActive }
    public var isStudioLightActive: Bool { Self.isStudioLightActive }

    public var frameSize: CGSize { lock.lock(); defer { lock.unlock() }; return _frameSize }
    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return _isRunning }

    /// The built-in camera, or nil when there is none (never an external camera or an iPhone).
    public static func builtInDevice() -> AVCaptureDevice? {
        let ds = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                                  mediaType: .video, position: .unspecified)
        let devices = ds.devices
        let candidates = devices.map {
            CameraCandidate(uniqueID: $0.uniqueID, deviceType: $0.deviceType.rawValue, isContinuityCamera: $0.isContinuityCamera,
                            isConnected: $0.isConnected)
        }
        guard let id = CameraCandidate.chooseBuiltIn(from: candidates) else { return nil }
        return devices.first { $0.uniqueID == id }
    }

    public static func availableFormats(of device: AVCaptureDevice? = builtInDevice()) -> [CameraFormatInfo] {
        guard let device else { return [] }
        return device.formats.map { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let lo = f.videoSupportedFrameRateRanges.map(\.minFrameRate).min() ?? 0
            let hi = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return CameraFormatInfo(width: Int(d.width), height: Int(d.height), minFPS: lo, maxFPS: hi)
        }
    }

    public init(preferredWidth: Int = 1920, preferredHeight: Int = 1080, fps: Int = 30) {
        self.preferredWidth = preferredWidth
        self.preferredHeight = preferredHeight
        self.fps = fps
        super.init()
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    public func start() {
        lock.lock(); wantsRunning = true; lock.unlock()
        sessionQueue.async { [weak self] in self?.startOnQueue() }
    }

    public func stop() {
        lock.lock(); wantsRunning = false; lock.unlock()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            self.lock.lock(); self._isRunning = false; self.lock.unlock()
        }
    }

    /// Session queue only. Also the recovery path: after a disconnect the input is gone and is added again here.
    private func startOnQueue() {
        lock.lock(); let want = wantsRunning; lock.unlock()
        guard want else { return }
        // Installed before the first configuration, so a camera that is missing at start (lid closed) is picked up
        // when it connects.
        if !observersInstalled {
            observersInstalled = true
            installObservers()
        }
        if !configured || device == nil {
            // Center Stage re-crops the image and breaks the camera geometry: take control and turn it off.
            AVCaptureDevice.centerStageControlMode = .app
            AVCaptureDevice.isCenterStageEnabled = false
            do { try configure() } catch let e as CameraCaptureError { onError?(e); return }
            catch { onError?(.configurationFailed("\(error)")); return }
            configured = true
        }
        if !session.isRunning { session.startRunning() }
        lock.lock(); _isRunning = session.isRunning; lock.unlock()
    }

    /// Session queue only: the built-in camera went away. Its input is removed so it can be added again on return.
    private func dropDevice() {
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
        device = nil
        lock.lock(); _isRunning = false; lock.unlock()
    }

    private func configure() throws {
        guard let dev = Self.builtInDevice() else { throw CameraCaptureError.noCamera }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for old in session.inputs { session.removeInput(old) }
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: dev) } catch { throw CameraCaptureError.configurationFailed("input: \(error)") }
        guard session.canAddInput(input) else { throw CameraCaptureError.configurationFailed("cannot add input") }
        session.addInput(input)
        device = dev
        // The output (added once) keeps its settings when the input is replaced after a reconnection.
        guard !session.outputs.contains(output) else {
            configureFormat(dev)
            return
        }

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        guard session.canAddOutput(output) else { throw CameraCaptureError.configurationFailed("cannot add output") }
        session.addOutput(output)
        if let conn = output.connection(with: .video), conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false
        }

        configureFormat(dev)
    }

    /// Session queue only, inside a configuration block.
    private func configureFormat(_ dev: AVCaptureDevice) {
        // A preset is the dependable way to get a given size on macOS: the session otherwise applies
        // its own default preset when it starts and can undo an `activeFormat` chosen here.
        let preset: AVCaptureSession.Preset? = (preferredWidth, preferredHeight) == (1920, 1080) ? .hd1920x1080
            : (preferredWidth, preferredHeight) == (1280, 720) ? .hd1280x720 : nil
        if let preset, session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
            if let conn = output.connection(with: .video), conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = false
            }
            lock.lock(); _frameSize = CGSize(width: preferredWidth, height: preferredHeight); lock.unlock()
            return
        }

        // Format: exact preferred size supporting the fps, else the closest by pixel count that supports it.
        let want = preferredWidth * preferredHeight
        let candidates = dev.formats.filter { f in
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate }
        }
        let best = candidates.min { a, b in
            func score(_ f: AVCaptureDevice.Format) -> Int {
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return abs(Int(d.width) * Int(d.height) - want)
            }
            return score(a) < score(b)
        }
        guard let format = best else { onError?(.configurationFailed("no format supports \(fps) fps")); return }
        do {
            try dev.lockForConfiguration()
            dev.activeFormat = format
            let dur = CMTime(value: 1, timescale: CMTimeScale(fps))
            dev.activeVideoMinFrameDuration = dur
            dev.activeVideoMaxFrameDuration = dur
            dev.unlockForConfiguration()
        } catch { onError?(.configurationFailed("lock: \(error)")); return }
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        lock.lock(); _frameSize = CGSize(width: Int(d.width), height: Int(d.height)); lock.unlock()
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
            guard let self else { return }
            let err = (n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown"
            self.onError?(.runtime(err))
            self.restartIfWanted()
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
            self?.onError?(.interrupted)
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.restartIfWanted()
        })
        // Any device: after a reconnection the built-in camera is a new AVCaptureDevice object.
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] n in
            guard let self, let gone = n.object as? AVCaptureDevice else { return }
            self.sessionQueue.async {
                guard let current = self.device, current.uniqueID == gone.uniqueID else { return }
                self.dropDevice()
                self.onError?(.disconnected)
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] _ in
            self?.restartIfWanted()
        })
    }

    private func restartIfWanted() {
        sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.startOnQueue()
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let px = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // Convert from the session's clock to the host clock if they differ (the host clock == systemUptime).
        if let src = session.synchronizationClock {
            let host = CMClockGetHostTimeClock()
            if !CFEqual(src, host) { pts = CMSyncConvertTime(pts, from: src, to: host) }
        }
        // Report the size actually delivered, whatever was requested.
        let size = CGSize(width: CVPixelBufferGetWidth(px), height: CVPixelBufferGetHeight(px))
        lock.lock(); if _frameSize != size { _frameSize = size }; lock.unlock()
        onFrame?(px, CMTimeGetSeconds(pts))
    }

    public func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {}
}
