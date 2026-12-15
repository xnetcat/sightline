import Foundation
import simd

// MARK: - Coordinate conventions (read this first)
//
// CAMERA FRAME (C), millimetres. Origin at the camera's optical centre.
//   +x = right in the un-mirrored camera image  (this is the USER'S LEFT when they face the screen)
//   +y = down in the image
//   +z = out of the camera, toward the user
//   The screen is modelled as the plane z = 0 (the camera sits in the display panel).
//
// SCREEN FRAME (S). Origin at the top-left corner of the built-in display panel as the user sees it.
//   +x = right, +y = down. Expressed either in millimetres ("MM") or in logical points ("points").
//   Because the camera looks back at the user, screen +x is camera -x.
//
// HEAD FRAME (H). Origin at the cyclopean eye (midpoint between the two eyeball centres).
//   When the user faces the camera squarely the head axes coincide with the camera axes, so
//   +x = toward the user's left ear, +y = toward the chin, +z = toward the back of the head.
//   `headRotation` rotates head-frame vectors into the camera frame.
//
// GAZE ANGLES. pitch/yaw in radians describing a unit direction g in the camera frame:
//   g = (-cos(pitch)·sin(yaw), -sin(pitch), -cos(pitch)·cos(yaw))
//   pitch > 0 looks up, yaw > 0 looks toward camera -x (the user's right / screen +x).
//   (0, 0) looks straight into the camera. This matches the ETH-XGaze / MPIIGaze convention.
//
// "Left"/"right" eye always means the USER'S anatomical left/right.
//
// TIME. All timestamps are seconds on the ProcessInfo.processInfo.systemUptime clock.

public typealias Vec2 = SIMD2<Double>
public typealias Vec3 = SIMD3<Double>

public struct GazeAngles: Codable, Sendable, Equatable {
    public var pitch: Double
    public var yaw: Double

    public init(pitch: Double, yaw: Double) {
        self.pitch = pitch
        self.yaw = yaw
    }

    /// Angles of a (not necessarily unit) direction vector in the camera frame.
    public init(vector v: Vec3) {
        let n = simd_normalize(v)
        pitch = asin(max(-1, min(1, -n.y)))
        yaw = atan2(-n.x, -n.z)
    }

    public var vector: Vec3 {
        Vec3(-cos(pitch) * sin(yaw), -sin(pitch), -cos(pitch) * cos(yaw))
    }

    /// Angle in radians between two gaze directions.
    public func angle(to other: GazeAngles) -> Double {
        acos(max(-1, min(1, simd_dot(vector, other.vector))))
    }
}

/// Pinhole model of the camera stream being processed.
public struct CameraIntrinsics: Codable, Sendable, Equatable {
    public var fx: Double
    public var fy: Double
    public var cx: Double
    public var cy: Double
    public var width: Double
    public var height: Double

    public init(fx: Double, fy: Double, cx: Double, cy: Double, width: Double, height: Double) {
        self.fx = fx; self.fy = fy; self.cx = cx; self.cy = cy; self.width = width; self.height = height
    }

    public init(width: Double, height: Double, horizontalFOVDegrees: Double) {
        let f = (width / 2) / tan(horizontalFOVDegrees * .pi / 360)
        self.init(fx: f, fy: f, cx: width / 2, cy: height / 2, width: width, height: height)
    }

    public var horizontalFOVDegrees: Double { 2 * atan((width / 2) / fx) * 180 / .pi }

    /// Direction (x/z, y/z, 1) of the ray through an image pixel (top-left origin).
    public func ray(_ px: Vec2) -> Vec3 { Vec3((px.x - cx) / fx, (px.y - cy) / fy, 1) }

    public func project(_ p: Vec3) -> Vec2 { Vec2(fx * p.x / p.z + cx, fy * p.y / p.z + cy) }
}

/// Rigid pose of a screen in the camera frame: screen millimetres (x right, y down, z = 0) to camera millimetres.
public struct ScreenPose: Codable, Sendable, Equatable {
    public var rotation: simd_double3x3
    public var translation: Vec3

    public init(rotation: simd_double3x3, translation: Vec3) {
        self.rotation = rotation; self.translation = translation
    }

    private enum CodingKeys: String, CodingKey { case rotation, translation }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let columns = try c.decode([Vec3].self, forKey: .rotation)
        guard columns.count == 3 else {
            throw DecodingError.dataCorruptedError(forKey: .rotation, in: c, debugDescription: "expected 3 columns")
        }
        rotation = simd_double3x3(columns[0], columns[1], columns[2])
        translation = try c.decode(Vec3.self, forKey: .translation)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode([rotation.columns.0, rotation.columns.1, rotation.columns.2], forKey: .rotation)
        try c.encode(translation, forKey: .translation)
    }
}

/// Physical layout of the built-in display relative to the camera.
public struct ScreenGeometry: Codable, Sendable, Equatable {
    /// Physical size of the display panel in millimetres.
    public var sizeMM: Vec2
    /// Size of the display in logical points.
    public var sizePoints: Vec2
    /// Camera optical centre in screen millimetres (y is negative when the camera is above the panel).
    public var cameraMM: Vec2
    /// Optional measured pose of the screen relative to the camera, for displays that do not follow
    /// the MacBook layout (camera in the screen plane, looking straight out). When set it replaces
    /// the `cameraMM` model: X_camera = rotation · (x_mm, y_mm, 0) + translation.
    public var pose: ScreenPose?

    public init(sizeMM: Vec2, sizePoints: Vec2, cameraMM: Vec2, pose: ScreenPose? = nil) {
        self.sizeMM = sizeMM; self.sizePoints = sizePoints; self.cameraMM = cameraMM; self.pose = pose
    }

    /// 14-inch MacBook Pro (notched): used by tests and as a fallback.
    public static let macBookPro14 = ScreenGeometry(sizeMM: Vec2(301.8, 196.0), sizePoints: Vec2(1512, 982), cameraMM: Vec2(150.9, 3.0))

    public var pointsPerMM: Vec2 { sizePoints / sizeMM }
    public func points(fromMM p: Vec2) -> Vec2 { p * pointsPerMM }
    public func mm(fromPoints p: Vec2) -> Vec2 { p / pointsPerMM }

    /// Camera-frame position of a point on the screen.
    public func cameraPoint(fromScreenMM p: Vec2) -> Vec3 {
        if let pose { return pose.rotation * Vec3(p.x, p.y, 0) + pose.translation }
        return Vec3(cameraMM.x - p.x, p.y - cameraMM.y, 0)
    }

    /// Screen position of a camera-frame point lying on the screen plane.
    public func screenMM(fromCameraPlanePoint c: Vec3) -> Vec2 {
        if let pose {
            let s = pose.rotation.transpose * (c - pose.translation)
            return Vec2(s.x, s.y)
        }
        return Vec2(cameraMM.x - c.x, cameraMM.y + c.y)
    }

    /// Where a ray (camera frame) hits the screen plane, in screen millimetres. Nil if it points away from the screen.
    public func intersect(origin: Vec3, direction: Vec3) -> Vec2? {
        if let pose {
            let normal = pose.rotation.columns.2
            let denominator = simd_dot(normal, direction)
            guard abs(denominator) > 1e-9 else { return nil }
            let t = simd_dot(normal, pose.translation - origin) / denominator
            guard t > 0 else { return nil }
            return screenMM(fromCameraPlanePoint: origin + t * direction)
        }
        guard direction.z < -1e-6, origin.z > 0 else { return nil }
        let t = -origin.z / direction.z
        return screenMM(fromCameraPlanePoint: origin + t * direction)
    }

    /// Gaze angles of the direction from `eye` (camera frame, mm) to a screen point.
    public func angles(from eye: Vec3, toScreenMM p: Vec2) -> GazeAngles {
        GazeAngles(vector: cameraPoint(fromScreenMM: p) - eye)
    }

    public func contains(mm p: Vec2, marginMM: Double = 0) -> Bool {
        p.x >= -marginMM && p.y >= -marginMM && p.x <= sizeMM.x + marginMM && p.y <= sizeMM.y + marginMM
    }
}

/// Everything the vision pipeline extracts from one camera frame of one face.
public struct FaceObservation: Sendable {
    /// Capture time of the frame.
    public var timestamp: TimeInterval
    /// Size in pixels of the image the observation was computed from.
    public var imageSize: Vec2
    /// Face bounding box, normalised 0…1 with a top-left origin: (x, y, width, height).
    public var faceBox: SIMD4<Double>
    /// The 478 face-mesh landmarks in image pixels (top-left origin). May be empty when not requested.
    public var landmarks: [SIMD2<Float>]
    /// Rotation taking head-frame vectors into the camera frame.
    public var headRotation: simd_quatd
    /// Cyclopean eye (midpoint between the eyes) in the camera frame, mm.
    public var headPosition: Vec3
    /// Eye centres in the camera frame, mm (user's anatomical left / right).
    public var eyeLeft: Vec3
    public var eyeRight: Vec3
    /// Iris centre offset from the midpoint between the eye corners, measured in the head frame and
    /// divided by the eye width. +x = head +x (user's left), +y = head +y (down). Roughly -0.3…0.3.
    public var irisLeft: Vec2
    public var irisRight: Vec2
    /// Eyelid opening divided by eye width. About 0.25–0.4 when open, below ~0.12 when closed.
    public var opennessLeft: Double
    public var opennessRight: Double
    /// Gaze direction from the appearance network, camera frame. Nil if the network did not run.
    public var networkGaze: GazeAngles?
    /// Mean iris diameter in pixels (the metric depth cue: a human iris is 11.7 mm wide).
    public var irisDiameterPx: Double
    /// Face presence score 0…1.
    public var confidence: Double
    /// Mean brightness of the face region, 0…1.
    public var meanLuma: Double

    public init(timestamp: TimeInterval, imageSize: Vec2, faceBox: SIMD4<Double>, landmarks: [SIMD2<Float>],
                headRotation: simd_quatd, headPosition: Vec3, eyeLeft: Vec3, eyeRight: Vec3,
                irisLeft: Vec2, irisRight: Vec2, opennessLeft: Double, opennessRight: Double,
                networkGaze: GazeAngles?, irisDiameterPx: Double, confidence: Double, meanLuma: Double) {
        self.timestamp = timestamp; self.imageSize = imageSize; self.faceBox = faceBox; self.landmarks = landmarks
        self.headRotation = headRotation; self.headPosition = headPosition; self.eyeLeft = eyeLeft; self.eyeRight = eyeRight
        self.irisLeft = irisLeft; self.irisRight = irisRight; self.opennessLeft = opennessLeft; self.opennessRight = opennessRight
        self.networkGaze = networkGaze; self.irisDiameterPx = irisDiameterPx; self.confidence = confidence; self.meanLuma = meanLuma
    }

    /// Head orientation as intrinsic angles in radians: yaw (+ = turned toward the user's right),
    /// pitch (+ = chin up), roll (+ = head tilted toward the user's left shoulder). All zero when facing the camera.
    public var headYawPitchRoll: Vec3 {
        let m = simd_double3x3(headRotation)
        // Head +z axis (back of head) expressed in the camera frame.
        let z = m.columns.2
        let yaw = atan2(z.x, z.z)
        let pitch = asin(max(-1, min(1, z.y)))
        let x = m.columns.0
        let roll = atan2(x.y, x.x)
        return Vec3(yaw, pitch, roll)
    }

    public var eyesClosed: Bool { (opennessLeft + opennessRight) / 2 < FaceObservation.closedThreshold }
    public static let closedThreshold = 0.12
}

/// One gaze estimate delivered to consumers.
public struct GazeSample: Codable, Sendable, Equatable {
    public var timestamp: TimeInterval
    /// Smoothed gaze position on the built-in display, logical points, top-left origin.
    public var point: Vec2
    /// Unsmoothed estimate for the same frame.
    public var rawPoint: Vec2
    /// Smoothed position in screen millimetres.
    public var pointMM: Vec2
    /// 0…1. Drops when the face is turned, eyes are half closed, or the estimate is off-screen.
    public var confidence: Double
    /// True while the eye is holding still on one spot.
    public var isFixation: Bool
    /// How long the current fixation has lasted, seconds (0 when not fixating).
    public var fixationDuration: Double
    /// True when the estimate lies within the display bounds.
    public var onScreen: Bool

    public init(timestamp: TimeInterval, point: Vec2, rawPoint: Vec2, pointMM: Vec2, confidence: Double,
                isFixation: Bool, fixationDuration: Double, onScreen: Bool) {
        self.timestamp = timestamp; self.point = point; self.rawPoint = rawPoint; self.pointMM = pointMM
        self.confidence = confidence; self.isFixation = isFixation; self.fixationDuration = fixationDuration; self.onScreen = onScreen
    }
}

extension FaceObservation: Codable {
    private enum CodingKeys: String, CodingKey {
        case timestamp, imageSize, faceBox, landmarks, headRotation, headPosition, eyeLeft, eyeRight, irisLeft, irisRight
        case opennessLeft, opennessRight, networkGaze, irisDiameterPx, confidence, meanLuma
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The quaternion is stored as (ix, iy, iz, r).
        let q = try c.decode(SIMD4<Double>.self, forKey: .headRotation)
        self.init(timestamp: try c.decode(TimeInterval.self, forKey: .timestamp),
                  imageSize: try c.decode(Vec2.self, forKey: .imageSize),
                  faceBox: try c.decode(SIMD4<Double>.self, forKey: .faceBox),
                  landmarks: try c.decodeIfPresent([SIMD2<Float>].self, forKey: .landmarks) ?? [],
                  headRotation: simd_quatd(vector: q),
                  headPosition: try c.decode(Vec3.self, forKey: .headPosition),
                  eyeLeft: try c.decode(Vec3.self, forKey: .eyeLeft),
                  eyeRight: try c.decode(Vec3.self, forKey: .eyeRight),
                  irisLeft: try c.decode(Vec2.self, forKey: .irisLeft),
                  irisRight: try c.decode(Vec2.self, forKey: .irisRight),
                  opennessLeft: try c.decode(Double.self, forKey: .opennessLeft),
                  opennessRight: try c.decode(Double.self, forKey: .opennessRight),
                  networkGaze: try c.decodeIfPresent(GazeAngles.self, forKey: .networkGaze),
                  irisDiameterPx: try c.decode(Double.self, forKey: .irisDiameterPx),
                  confidence: try c.decode(Double.self, forKey: .confidence),
                  meanLuma: try c.decode(Double.self, forKey: .meanLuma))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(imageSize, forKey: .imageSize)
        try c.encode(faceBox, forKey: .faceBox)
        if !landmarks.isEmpty { try c.encode(landmarks, forKey: .landmarks) }
        try c.encode(headRotation.vector, forKey: .headRotation)
        try c.encode(headPosition, forKey: .headPosition)
        try c.encode(eyeLeft, forKey: .eyeLeft)
        try c.encode(eyeRight, forKey: .eyeRight)
        try c.encode(irisLeft, forKey: .irisLeft)
        try c.encode(irisRight, forKey: .irisRight)
        try c.encode(opennessLeft, forKey: .opennessLeft)
        try c.encode(opennessRight, forKey: .opennessRight)
        try c.encodeIfPresent(networkGaze, forKey: .networkGaze)
        try c.encode(irisDiameterPx, forKey: .irisDiameterPx)
        try c.encode(confidence, forKey: .confidence)
        try c.encode(meanLuma, forKey: .meanLuma)
    }
}

public enum Anthropometry {
    /// Horizontal visible iris diameter, remarkably constant across adults.
    public static let irisDiameterMM = 11.7
}
