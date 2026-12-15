import Foundation
import simd

/// Raw record of one calibration: every frame offered while a dot was up, with what the collector did with it, so
/// the fit can be re-run offline (`sightline-bench session`). Written next to the profile in `sessions/`.
public struct CalibrationSession: Codable, Sendable {
    public static let currentVersion = 1

    public struct Target: Codable, Sendable, Equatable {
        public var id: Int
        /// Position when the dot first appeared, display points.
        public var point: Vec2
        public var kind: CalibrationDotKind
        /// 0-based order of appearance.
        public var order: Int
        public init(id: Int, point: Vec2, kind: CalibrationDotKind, order: Int) {
            self.id = id; self.point = point; self.kind = kind; self.order = order
        }
    }

    public struct Frame: Codable, Sendable {
        public var targetID: Int
        /// Dot position at the frame's capture time (interpolated for moving dots), display points.
        public var targetPoint: Vec2
        /// What the engine used, landmarks stripped. `headRotation` is the AirPods-fused rotation when fusion was on.
        public var observation: FaceObservation
        /// Head rotation from the camera alone, quaternion (ix, iy, iz, r).
        public var visionHeadRotation: SIMD4<Double>
        /// Gaze estimate from the model in use before this calibration (the collector's steadiness input).
        public var rawAngles: GazeAngles
        /// Head angular speed, degrees per second.
        public var headSpeed: Double
        public var headStill: Bool
        public var kept: Bool
        /// Why the collector dropped the frame (nil when kept).
        public var dropReason: String?
        /// Lid angle (degrees) when the frame was processed (nil in older files or without a lid sensor).
        public var lidAngle: Double?
        /// File name, inside the session's `patchDirectory`, of the gaze network's input patch for this frame (nil when
        /// patches were not kept).
        public var patchFile: String?
        /// Normalising rotation (camera → normalised camera, 9 numbers row by row) that turned the network output for
        /// `patchFile` into `observation.networkGaze`. Present with `patchFile`.
        public var gazeNormalization: [Double]?

        public init(targetID: Int, targetPoint: Vec2, observation: FaceObservation, visionHeadRotation: simd_quatd,
                    rawAngles: GazeAngles, headSpeed: Double, headStill: Bool, kept: Bool, dropReason: String?,
                    lidAngle: Double? = nil, patchFile: String? = nil, gazeNormalization: [Double]? = nil) {
            var observation = observation
            observation.landmarks = []
            self.targetID = targetID; self.targetPoint = targetPoint; self.observation = observation
            self.visionHeadRotation = visionHeadRotation.vector; self.rawAngles = rawAngles
            self.headSpeed = headSpeed; self.headStill = headStill; self.kept = kept; self.dropReason = dropReason
            self.lidAngle = lidAngle; self.patchFile = patchFile; self.gazeNormalization = gazeNormalization
        }

        /// The observation with the camera-only head rotation in place of the fused one.
        public var visionObservation: FaceObservation {
            var o = observation
            o.headRotation = simd_quatd(vector: visionHeadRotation)
            return o
        }
    }

    public struct HeadphoneFusion: Codable, Sendable, Equatable {
        /// The setting was on.
        public var enabled: Bool
        /// Gyro data was streaming at the end of the calibration.
        public var active: Bool
        /// The gyro was aligned with vision and contributing to head rotation.
        public var aligned: Bool
        public init(enabled: Bool, active: Bool, aligned: Bool) { self.enabled = enabled; self.active = active; self.aligned = aligned }
    }

    /// What the engine got from this session.
    public struct Outcome: Codable, Sendable, Equatable {
        public var accuracyDegrees: Double?
        public var accuracyMM: Double?
        public var precisionDegrees: Double?
        public var detail: String?
        public var error: String?
        public init(accuracyDegrees: Double? = nil, accuracyMM: Double? = nil, precisionDegrees: Double? = nil,
                    detail: String? = nil, error: String? = nil) {
            self.accuracyDegrees = accuracyDegrees; self.accuracyMM = accuracyMM; self.precisionDegrees = precisionDegrees
            self.detail = detail; self.error = error
        }
    }

    public var version = CalibrationSession.currentVersion
    public var date: Date
    public var screen: ScreenGeometry
    public var cameraFOVDegrees: Double
    /// "assumed" or "measured".
    public var cameraFOVSource: String
    public var lidAngle: Double?
    public var headphoneFusion: HeadphoneFusion
    /// The model in use when the calibration started (kept for a verify-only run).
    public var previousModel: GazeModel
    public var targets: [Target]
    public var frames: [Frame]
    public var outcome: Outcome?
    /// The model this session produced (nil for sessions written before this was recorded, and for failed fits).
    /// Lets the engine find the session behind its current model to continue it in a refinement.
    public var resultModel: GazeModel?
    /// Ids of the targets added by interactive refinement on top of the original calibration (nil when none).
    public var refinedTargetIDs: [Int]?
    /// Directory (a sibling of the session file) holding the frames' gaze patches (nil when none were kept).
    public var patchDirectory: String?

    /// The few top-level fields needed to pick a session, decoded without the frames.
    public struct Header: Decodable, Sendable {
        public var date: Date
        public var outcome: Outcome?
        public var resultModel: GazeModel?
        public var patchDirectory: String?

        public static func load(_ url: URL) throws -> Header {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(Header.self, from: Data(contentsOf: url))
        }
    }

    /// The same session described on `screen` (the same panel in another display mode). Target points are carried
    /// over through millimetres, which is what a calibration is anchored to, so fits on the result stay consistent.
    public func described(on screen: ScreenGeometry) -> CalibrationSession {
        guard screen != self.screen else { return self }
        let old = self.screen
        func convert(_ p: Vec2) -> Vec2 { screen.points(fromMM: old.mm(fromPoints: p)) }
        var s = self
        s.targets = targets.map { var t = $0; t.point = convert(t.point); return t }
        s.frames = frames.map { var f = $0; f.targetPoint = convert(f.targetPoint); return f }
        s.screen = screen
        return s
    }

    /// True when some kept frame belongs to a fit or head-sweep target (the session can produce a model).
    public var hasFitFrames: Bool { samples().contains { $0.kind != .validation } }

    public init(date: Date, screen: ScreenGeometry, cameraFOVDegrees: Double, cameraFOVSource: String, lidAngle: Double?,
                headphoneFusion: HeadphoneFusion, previousModel: GazeModel, targets: [Target], frames: [Frame], outcome: Outcome? = nil) {
        self.date = date; self.screen = screen; self.cameraFOVDegrees = cameraFOVDegrees; self.cameraFOVSource = cameraFOVSource
        self.lidAngle = lidAngle; self.headphoneFusion = headphoneFusion; self.previousModel = previousModel
        self.targets = targets; self.frames = frames; self.outcome = outcome
    }

    /// The kept frames as the fit consumes them, in collection order. `visionOnly` swaps in the camera-only head rotation.
    /// Frames of `refinedTargetIDs` are marked taught (the fit lands the model on them).
    public func samples(visionOnly: Bool = false) -> [CalibrationRunSample] {
        let kinds = Dictionary(targets.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        let taught = Set(refinedTargetIDs ?? [])
        return frames.filter(\.kept).compactMap { f in
            guard let kind = kinds[f.targetID] else { return nil }
            return CalibrationRunSample(observation: visionOnly ? f.visionObservation : f.observation,
                                        targetPoint: f.targetPoint, targetID: f.targetID, kind: kind,
                                        taught: taught.contains(f.targetID))
        }
    }

    /// Re-runs the engine's fit on the recorded frames.
    public func replay(visionOnly: Bool = false) throws -> CalibrationRunResult {
        try CalibrationRun.run(samples: samples(visionOnly: visionOnly), currentModel: previousModel, screen: screen)
    }

    // MARK: Files

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> CalibrationSession {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CalibrationSession.self, from: data)
    }

    public static func load(_ url: URL) throws -> CalibrationSession { try decode(Data(contentsOf: url)) }

    /// The file name a session dated `date` is written under: `calibration-<yyyyMMdd-HHmmss>.json` (local time).
    public static func fileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "calibration-\(formatter.string(from: date)).json"
    }

    /// Writes `<directory>/calibration-<yyyyMMdd-HHmmss>.json` and deletes all but the newest `keep` session files.
    /// Older files named in `protecting`, or whose `resultModel` is `protectingModel` (the live model, which "Refine
    /// calibration" needs the session of), are never deleted. `replacing` names a file this session supersedes: it is
    /// deleted only once the new file is on disk (so a failed write keeps it) and is not counted against `keep`.
    @discardableResult
    public func write(to directory: URL, keep: Int = 20, protecting: Set<String> = [], protectingModel: GazeModel? = nil,
                      replacing: String? = nil) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(Self.fileName(for: date))
        try encoded().write(to: url, options: .atomic)
        guard fm.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteUnknown) }
        // Same second as the superseded file: the write above already replaced it.
        if let replacing, replacing != url.lastPathComponent {
            try? fm.removeItem(at: directory.appendingPathComponent(replacing))
        }
        let existing = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        let sessions = existing.filter { $0.hasPrefix("calibration-") && $0.hasSuffix(".json") && ($0 != replacing || $0 == url.lastPathComponent) }.sorted()
        for name in sessions.dropLast(keep) where !protecting.contains(name) && name != url.lastPathComponent {
            let old = directory.appendingPathComponent(name)
            if let protectingModel, let header = try? Header.load(old), header.resultModel == protectingModel { continue }
            try? FileManager.default.removeItem(at: old)
        }
        return url
    }

    /// Suffix of patch directory names (`calibration-<stamp>.patches`).
    public static let patchDirectorySuffix = ".patches"

    /// Deletes patch directories in `directory` that no session file references, and those of all but the newest
    /// `keepRuns` referenced ones (by name, which starts with the run's start time). Session files are kept.
    /// `protecting` names directories in use by a collection in progress.
    public static func prunePatchDirectories(in directory: URL, keepRuns: Int = 3, protecting: Set<String> = []) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        let patchDirectories = names.filter { $0.hasSuffix(patchDirectorySuffix) }
        guard !patchDirectories.isEmpty else { return }
        var referenced = Set<String>()
        for name in names where name.hasPrefix("calibration-") && name.hasSuffix(".json") {
            if let header = try? Header.load(directory.appendingPathComponent(name)), let patches = header.patchDirectory {
                referenced.insert(patches)
            }
        }
        let keep = Set(patchDirectories.filter(referenced.contains).sorted(by: >).prefix(keepRuns)).union(protecting)
        for name in patchDirectories where !keep.contains(name) {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
