import CoreVideo
import Foundation
import SightlineTypes
import simd

/// Camera frame → FaceObservation: face mesh with iris (MediaPipe face mesh v2), rigid head pose, metric eye
/// positions, iris features, eyelid openness and the ETH-XGaze appearance network.
/// Not thread-safe by design; use one serial queue.
public final class FacePipeline {
    public struct Options {
        public var runGazeNetwork = true
        public var keepLandmarks = true
        public var threads = 2
        public init() {}
    }

    /// Multiplier applied to the face-model depth so it agrees with the iris-size depth.
    public private(set) var depthScale: Double = 1
    /// When set, used instead of the adaptive `depthScale`.
    public var fixedDepthScale: Double?
    /// Milliseconds spent in the last `process` call, by stage.
    public private(set) var lastTimings: [String: Double] = [:]
    /// Per-frame depth cues of the last processed frame (mm): `fx · 11.7 / irisDiameterPx` and the eye depth of
    /// the rigidly fitted, average-size face model before scaling.
    public private(set) var lastIrisDepth: Double?
    public private(set) var lastModelDepth: Double?
    /// When on, `process` keeps the gaze network's input patch of the frame in `lastPatch` (one 150 KB copy per
    /// frame). Off: no extra work.
    public var capturePatch = false
    /// The last processed frame's gaze patch (nil unless `capturePatch`, or when the network did not run).
    public private(set) var lastPatch: GazePatch?

    public let options: Options

    // Models
    private let mesh: OrtSession
    private let gaze: OrtSession?
    private let canonical: CanonicalFace
    private let detector = FaceDetector()

    // Buffers
    static let meshSize = 256, gazeSize = 224
    private var meshInput = [Float](repeating: 0, count: 256 * 256 * 3)
    private var gazeInput = [Float](repeating: 0, count: 3 * 224 * 224)

    // Tracking state
    private var trackedROI: FaceROI?
    private var depthSamples = 0
    private var lastDepthTime: TimeInterval?

    /// Presence score below which the tracked face is considered lost.
    static let presenceThreshold = 0.5
    /// Maximum extra mesh passes on an acquisition frame (each on the ROI from the previous pass's landmarks).
    static let acquisitionRefinements = 4
    static let allMeshPoints = Array(0..<468)
    /// Time constant (s) of the running depth-scale estimate.
    static let depthTimeConstant = 3.0

    public init(modelDirectory: URL, options: Options = .init()) throws {
        self.options = options
        mesh = try OrtSession(modelURL: modelDirectory.appendingPathComponent("face_landmarks.onnx"), threads: options.threads)
        gaze = options.runGazeNetwork
            ? try OrtSession(modelURL: modelDirectory.appendingPathComponent("gaze_xgaze_resnet18.onnx"), threads: options.threads)
            : nil
        canonical = try CanonicalFace(url: modelDirectory.appendingPathComponent("canonical_face.json"))
    }

    /// Forget tracking state (next frame re-detects the face). Call between unrelated images.
    public func reset() {
        trackedROI = nil
        depthSamples = 0
        lastDepthTime = nil
        depthScale = 1
    }

    // MARK: - Processing

    struct MeshResult {
        var landmarks: [SIMD3<Double>]  // pixels; z in the same pixel scale
        var presence: Double
        var meanLuma: Double
    }

    /// BGRA (kCVPixelFormatType_32BGRA) frame, un-mirrored. Returns nil when no face is found.
    public func process(pixelBuffer: CVPixelBuffer, timestamp: TimeInterval, intrinsics: CameraIntrinsics) -> FaceObservation? {
        var timings: [String: Double] = [:]
        let tStart = Self.now()
        defer {
            timings["total"] = Self.ms(since: tStart)
            lastTimings = timings
        }
        lastIrisDepth = nil
        lastModelDepth = nil
        if capturePatch { lastPatch = nil }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let img = BGRAImage(base: UnsafePointer(base.assumingMemoryBound(to: UInt8.self)),
                            width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer),
                            stride: CVPixelBufferGetBytesPerRow(pixelBuffer))

        // 1. Face mesh: tracked ROI, or acquisition (detect → mesh → ROI from mesh → mesh).
        var result: MeshResult?
        if let roi = trackedROI {
            result = runMesh(img, roi: roi, timings: &timings)
            if let r = result, r.presence < Self.presenceThreshold { result = nil }
        }
        if result == nil {
            trackedROI = nil
            let t0 = Self.now()
            let det = detector.detect(pixelBuffer)
            timings["detect"] = Self.ms(since: t0)
            guard let det else { return nil }
            let roi0 = FaceROI(center: SIMD2(Double(det.rect.midX), Double(det.rect.midY)),
                               size: Double(max(det.rect.width, det.rect.height)) * 1.5, rotation: det.roll ?? 0)
            guard var current = runMesh(img, roi: roi0, timings: &timings), current.presence >= Self.presenceThreshold
            else { return nil }
            // Re-run the mesh on the ROI derived from its own landmarks (what tracking does on the next frame of a
            // still face) until the ROI settles, so single images get tracked-quality landmarks.
            var roi = Self.roi(from: current.landmarks, imageWidth: img.width, imageHeight: img.height)
            for _ in 0..<Self.acquisitionRefinements {
                guard let next = runMesh(img, roi: roi, timings: &timings), next.presence >= Self.presenceThreshold else { break }
                current = next
                let nextROI = Self.roi(from: next.landmarks, imageWidth: img.width, imageHeight: img.height)
                let settled = simd_distance(nextROI.center, roi.center) < 0.25 && abs(nextROI.size - roi.size) < 0.5
                roi = nextROI
                if settled { break }
            }
            result = current
        }
        guard let mesh = result else { return nil }
        let lm = mesh.landmarks
        trackedROI = Self.roi(from: lm, imageWidth: img.width, imageHeight: img.height)

        // 2. Head pose and metric depth.
        var t0 = Self.now()
        let pose = PoseSolver.fit(model: canonical.vertices, landmarks: lm, indices: MeshIndex.rigid, intrinsics: intrinsics)
        let model = { (i: Int) in pose.apply(self.canonical.vertices[i]) }
        let eyeR = (model(MeshIndex.rightEyeOuter) + model(MeshIndex.rightEyeInner)) / 2
        let eyeL = (model(MeshIndex.leftEyeOuter) + model(MeshIndex.leftEyeInner)) / 2
        let modelDepth = (eyeR.z + eyeL.z) / 2

        let irisR = Self.irisDiameter(lm, center: MeshIndex.rightIris)
        let irisL = Self.irisDiameter(lm, center: MeshIndex.leftIris)
        let irisPx = (irisR + irisL) / 2
        let irisDepth = intrinsics.fx * Anthropometry.irisDiameterMM / irisPx
        updateDepthScale(ratio: irisDepth / modelDepth, timestamp: timestamp)
        let scale = fixedDepthScale ?? depthScale
        lastIrisDepth = irisDepth
        lastModelDepth = modelDepth
        timings["pose"] = Self.ms(since: t0)

        // 3. Eye features (image plane, eye-axis aligned).
        t0 = Self.now()
        let p2 = { (i: Int) in SIMD2(lm[i].x, lm[i].y) }
        // Eye axis points toward the user's left (head +x): right eye outer → inner, left eye inner → outer.
        let (irisFeatR, openR) = Self.eyeFeatures(towardUserLeftFrom: p2(MeshIndex.rightEyeOuter), to: p2(MeshIndex.rightEyeInner),
                                                  iris: p2(MeshIndex.rightIris),
                                                  lidUpper: p2(MeshIndex.rightLidUpper), lidLower: p2(MeshIndex.rightLidLower))
        let (irisFeatL, openL) = Self.eyeFeatures(towardUserLeftFrom: p2(MeshIndex.leftEyeInner), to: p2(MeshIndex.leftEyeOuter),
                                                  iris: p2(MeshIndex.leftIris),
                                                  lidUpper: p2(MeshIndex.leftLidUpper), lidLower: p2(MeshIndex.leftLidLower))
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for p in lm { minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y) }
        let w = Double(img.width), h = Double(img.height)
        let x0 = max(0, minX), y0 = max(0, minY), x1 = min(w, maxX), y1 = min(h, maxY)
        let faceBox = SIMD4(x0 / w, y0 / h, max(0, x1 - x0) / w, max(0, y1 - y0) / h)
        timings["features"] = Self.ms(since: t0)

        // 4. Appearance network. ETH-XGaze normalisation exactly as ptgaze feeds these weights: the pose comes from a
        // fit to all 468 mesh points (ptgaze's solvePnP; the rigid-subset pose above differs by up to ~4° on
        // expressive faces, which moves the gaze ~1.5°), at the unscaled average-face depth.
        var networkGaze: GazeAngles?
        if let gaze {
            t0 = Self.now()
            let fullPose = PoseSolver.fit(model: canonical.vertices, landmarks: lm, indices: Self.allMeshPoints, intrinsics: intrinsics)
            let center = MeshIndex.ethFaceCenter.map { fullPose.apply(canonical.vertices[$0]) }.reduce(.zero, +)
                / Double(MeshIndex.ethFaceCenter.count)
            timings["pose", default: 0] += Self.ms(since: t0)
            networkGaze = runGaze(gaze, img, rotation: fullPose.rotation, faceCenter: center, intrinsics: intrinsics, timings: &timings)
        }

        return FaceObservation(
            timestamp: timestamp, imageSize: SIMD2(w, h), faceBox: faceBox,
            landmarks: options.keepLandmarks ? lm.map { SIMD2(Float($0.x), Float($0.y)) } : [],
            headRotation: simd_quatd(pose.rotation),
            headPosition: (eyeL + eyeR) / 2 * scale,
            eyeLeft: eyeL * scale, eyeRight: eyeR * scale,
            irisLeft: irisFeatL, irisRight: irisFeatR, opennessLeft: openL, opennessRight: openR,
            networkGaze: networkGaze, irisDiameterPx: irisPx, confidence: mesh.presence, meanLuma: mesh.meanLuma)
    }

    // MARK: - Stages

    private func runMesh(_ img: BGRAImage, roi: FaceROI, timings: inout [String: Double]) -> MeshResult? {
        let n = Self.meshSize
        var t0 = Self.now()
        let luma = meshInput.withUnsafeMutableBufferPointer { Crops.meshInput(img, roi: roi, n: n, into: $0.baseAddress!) }
        timings["crop", default: 0] += Self.ms(since: t0)
        t0 = Self.now()
        let outputs: [OrtOutput]
        do { outputs = try meshInput.withUnsafeBufferPointer { try mesh.run(input: $0, shape: [1, n, n, 3]) } } catch { return nil }
        timings["mesh", default: 0] += Self.ms(since: t0)
        guard let raw = outputs.first(where: { $0.name == "landmarks" }), raw.data.count >= 478 * 3,
              let presence = outputs.first(where: { $0.name == "presence" })?.data.first else { return nil }
        let inv = 1 / Double(n)
        let c = cos(roi.rotation), s = sin(roi.rotation)
        var lm = [SIMD3<Double>](repeating: .zero, count: 478)
        raw.data.withUnsafeBufferPointer { d in
            for k in 0..<478 {
                let dx = (Double(d[3 * k]) * inv - 0.5) * roi.size
                let dy = (Double(d[3 * k + 1]) * inv - 0.5) * roi.size
                lm[k] = SIMD3(roi.center.x + c * dx - s * dy, roi.center.y + s * dx + c * dy, Double(d[3 * k + 2]) * inv * roi.size)
            }
        }
        return MeshResult(landmarks: lm, presence: 1 / (1 + exp(-Double(presence))), meanLuma: luma)
    }

    private func runGaze(_ session: OrtSession, _ img: BGRAImage, rotation: simd_double3x3, faceCenter: SIMD3<Double>,
                         intrinsics k: CameraIntrinsics, timings: inout [String: Double]) -> GazeAngles? {
        let norm = Self.normalizingRotation(faceCenter: faceCenter, headRotation: rotation)
        let warp = Self.normalizationWarp(normalizingRotation: norm, faceCenter: faceCenter, intrinsics: k)
        guard let (pitch, yaw) = runGazeNetwork(session, img, warp: warp, timings: &timings) else { return nil }
        if capturePatch {
            let t0 = Self.now()
            let rgb = gazeInput.withUnsafeBufferPointer { Crops.gazePatchBytes(fromInput: $0.baseAddress!, n: Self.gazeSize) }
            lastPatch = GazePatch(rgb: rgb, normalizingRotation: norm, networkOutput: SIMD2(pitch, yaw))
            timings["patch"] = Self.ms(since: t0)
        }
        return Self.denormalizeGaze(pitch: pitch, yaw: yaw, normalizingRotation: norm)
    }

    /// (pitch, yaw) in the normalised camera frame for the patch defined by the image → patch homography `warp`.
    private func runGazeNetwork(_ session: OrtSession, _ img: BGRAImage, warp: simd_double3x3,
                                timings: inout [String: Double]) -> (Double, Double)? {
        var t0 = Self.now()
        let n = Self.gazeSize
        gazeInput.withUnsafeMutableBufferPointer { Crops.gazeInput(img, inverse: warp.inverse, n: n, into: $0.baseAddress!) }
        timings["gazeWarp"] = Self.ms(since: t0)
        t0 = Self.now()
        defer { timings["gaze"] = Self.ms(since: t0) }
        guard let out = try? gazeInput.withUnsafeBufferPointer({ try session.run(input: $0, shape: [1, 3, n, n]) }),
              let d = out.first?.data, d.count >= 2 else { return nil }
        return (Double(d[0]), Double(d[1]))
    }

    // MARK: - Test hooks

    private static func withImage<T>(_ pb: CVPixelBuffer, _ body: (BGRAImage) -> T?) -> T? {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        return body(BGRAImage(base: UnsafePointer(base.assumingMemoryBound(to: UInt8.self)), width: CVPixelBufferGetWidth(pb),
                              height: CVPixelBufferGetHeight(pb), stride: CVPixelBufferGetBytesPerRow(pb)))
    }

    /// One mesh pass on a given ROI (no tracking state change).
    func meshPass(pixelBuffer: CVPixelBuffer, roi: FaceROI) -> (landmarks: [SIMD3<Double>], presence: Double)? {
        var t: [String: Double] = [:]
        return Self.withImage(pixelBuffer) { img in runMesh(img, roi: roi, timings: &t).map { ($0.landmarks, $0.presence) } }
    }

    /// Gaze network output (pitch, yaw) for a given image → patch homography.
    func gazePass(pixelBuffer: CVPixelBuffer, warp: simd_double3x3) -> (Double, Double)? {
        guard let gaze else { return nil }
        var t: [String: Double] = [:]
        return Self.withImage(pixelBuffer) { img in runGazeNetwork(gaze, img, warp: warp, timings: &t) }
    }

    /// Acquisition only (Vision detection), for tests.
    func detectFace(pixelBuffer: CVPixelBuffer) -> FaceDetector.Detection? { detector.detect(pixelBuffer) }

    // MARK: - Geometry helpers (static so tests can use them)

    static let normalizedFocal = 960.0, normalizedDistance = 600.0

    /// ptgaze HeadPoseNormalizer._compute_normalizing_rotation; returned matrix maps camera → normalised camera.
    static func normalizingRotation(faceCenter c: SIMD3<Double>, headRotation r: simd_double3x3) -> simd_double3x3 {
        let z = simd_normalize(c)
        let y = simd_normalize(simd_cross(z, r.columns.0))
        let x = simd_normalize(simd_cross(y, z))
        return simd_double3x3(rows: [x, y, z])
    }

    /// Image → normalised-patch homography K_n · diag(1, 1, d_n/|c|) · R_n · K⁻¹.
    static func normalizationWarp(normalizingRotation rn: simd_double3x3, faceCenter c: SIMD3<Double>,
                                  intrinsics k: CameraIntrinsics) -> simd_double3x3 {
        let half = Double(gazeSize) / 2
        let kn = simd_double3x3(rows: [SIMD3(normalizedFocal, 0, half), SIMD3(0, normalizedFocal, half), SIMD3(0, 0, 1)])
        let kc = simd_double3x3(rows: [SIMD3(k.fx, 0, k.cx), SIMD3(0, k.fy, k.cy), SIMD3(0, 0, 1)])
        let s = simd_double3x3(diagonal: SIMD3(1, 1, normalizedDistance / simd_length(c)))
        return kn * s * rn * kc.inverse
    }

    static func denormalizeGaze(pitch: Double, yaw: Double, normalizingRotation rn: simd_double3x3) -> GazeAngles {
        let v = GazeAngles(pitch: pitch, yaw: yaw).vector  // same formula as ptgaze gaze_angles_to_vector
        return GazeAngles(vector: rn.transpose * v)
    }

    /// MediaPipe FaceLandmarksToRoi: axis-aligned landmark bbox, rotation from 33 → 263 (target 0), ×1.5, square long side.
    static func roi(from lm: [SIMD3<Double>], imageWidth: Int, imageHeight: Int) -> FaceROI {
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for p in lm { minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y) }
        let a = lm[MeshIndex.rightEyeOuter], b = lm[MeshIndex.leftEyeOuter]
        let rotation = -atan2(-(b.y - a.y), b.x - a.x)
        let side = max(maxX - minX, maxY - minY) * 1.5
        return FaceROI(center: SIMD2((minX + maxX) / 2, (minY + maxY) / 2), size: side, rotation: rotation)
    }

    /// Mean of the horizontal (469–471) and vertical (470–472) iris diameters (offsets from the centre index).
    static func irisDiameter(_ lm: [SIMD3<Double>], center c: Int) -> Double {
        let p = { (i: Int) in SIMD2(lm[i].x, lm[i].y) }
        return (simd_distance(p(c + 1), p(c + 3)) + simd_distance(p(c + 2), p(c + 4))) / 2
    }

    /// Iris offset in eye-axis coordinates (x toward the user's left, y toward the chin) over eye width, and openness.
    static func eyeFeatures(towardUserLeftFrom a: SIMD2<Double>, to b: SIMD2<Double>, iris: SIMD2<Double>,
                            lidUpper: SIMD2<Double>, lidLower: SIMD2<Double>) -> (Vec2, Double) {
        let width = simd_distance(a, b)
        guard width > 1e-6 else { return (.zero, 0) }
        let ex = (b - a) / width
        let ey = SIMD2(-ex.y, ex.x)  // image +x → +y: toward the chin for an upright face
        let d = iris - (a + b) / 2
        return (Vec2(simd_dot(d, ex), simd_dot(d, ey)) / width, simd_distance(lidUpper, lidLower) / width)
    }

    /// Robust running estimate of z_iris / z_model in the log domain: exact on the first frame after reset, then a
    /// running mean that turns into an exponential filter with time constant `depthTimeConstant`; outliers clipped.
    private func updateDepthScale(ratio: Double, timestamp: TimeInterval) {
        guard ratio.isFinite, ratio > 0 else { return }
        let x = log(ratio)
        if depthSamples == 0 {
            depthScale = ratio
        } else {
            let dt = lastDepthTime.map { min(max(timestamp - $0, 0), 0.5) } ?? 1 / 30
            let alpha = max(1 / Double(depthSamples + 1), 1 - exp(-dt / Self.depthTimeConstant))
            let maxStep = depthSamples < 10 ? 0.25 : 0.08  // clip the innovation (log units)
            let innovation = min(max(x - log(depthScale), -maxStep), maxStep)
            depthScale = exp(log(depthScale) + alpha * innovation)
        }
        depthSamples += 1
        lastDepthTime = timestamp
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func ms(since t: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 }
}
