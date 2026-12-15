// swift-tools-version: 6.0
import PackageDescription

// ONNX Runtime is vendored as a prebuilt dylib (scripts/fetch-deps.sh puts it in Vendor/onnxruntime).
let ortLib = "\(Context.packageDirectory)/Vendor/onnxruntime/lib"

// SIGHTLINE_FOCUS=<group> builds only one slice of the package, so work on one module is not
// blocked by compile errors in another. Unset = everything.
let focus = Context.environment["SIGHTLINE_FOCUS"]
// The "app" slice builds the app shell against the mock engine only (`#if canImport(SightlineEngine)`).
let appDependencies: [Target.Dependency] = focus == "app"
    ? ["SightlineKit", "SightlineUI", "SightlineIntegrations"]
    : ["SightlineEngine", "SightlineKit", "SightlineUI", "SightlineIntegrations"]

var targets: [Target] = [
    .target(
        name: "COnnxRuntime",
        linkerSettings: [
            .unsafeFlags(["-L", ortLib, "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                          "-Xlinker", "-rpath", "-Xlinker", ortLib]),
            .linkedLibrary("onnxruntime"),
        ]
    ),
    // Shared vocabulary: coordinate conventions, FaceObservation, GazeSample, screen geometry.
    .target(name: "SightlineTypes"),
    // Pure math: calibration, filtering, sensor fusion. No camera, ML or UI dependencies.
    .target(name: "SightlineCore", dependencies: ["SightlineTypes"]),
    // Camera frame -> FaceObservation (face mesh, head pose, gaze network).
    .target(name: "SightlineVision", dependencies: ["SightlineTypes", "COnnxRuntime"]),
    // Hardware: camera capture, lid angle sensor, AirPods head motion.
    .target(name: "SightlineSensors", dependencies: ["SightlineTypes"]),
    // The engine contract the UI programs against, plus a mock engine.
    .target(name: "SightlineKit", dependencies: ["SightlineTypes"]),
    // The real engine: sensors -> vision -> fusion -> calibration -> filtered gaze output.
    .target(name: "SightlineEngine", dependencies: ["SightlineKit", "SightlineCore", "SightlineVision", "SightlineSensors"]),
    // Design tokens and the full-screen calibration experience.
    .target(name: "SightlineUI", dependencies: ["SightlineKit", "SightlineTypes"]),
    // Cursor control, local WebSocket stream, session recording, click refinement.
    .target(name: "SightlineIntegrations", dependencies: ["SightlineKit", "SightlineTypes"]),
    .executableTarget(name: "Sightline", dependencies: appDependencies),
    // Dev tools.
    // Measures accuracy on recorded data (observations pre-computed by sightline-observe).
    .executableTarget(name: "sightline-bench", dependencies: ["SightlineCore", "SightlineVision"]),
    // Prints the FaceObservation for image files (vision debugging and dataset pre-processing).
    .executableTarget(name: "sightline-observe", dependencies: ["SightlineVision"]),
    .executableTarget(name: "sightline-sensors", dependencies: ["SightlineSensors"]),
    .executableTarget(name: "sightline-calibration-demo", dependencies: ["SightlineUI", "SightlineKit"]),
    .testTarget(name: "SightlineCoreTests", dependencies: ["SightlineCore"]),
    .testTarget(name: "SightlineVisionTests", dependencies: ["SightlineVision"], exclude: ["Fixtures"]),
    // Replays benchmark photos through the whole engine (skipped when BenchData is absent).
    .testTarget(name: "SightlineEngineTests", dependencies: ["SightlineEngine", "SightlineVision"]),
    .testTarget(name: "SightlineIntegrationsTests", dependencies: ["SightlineIntegrations", "SightlineKit"]),
]

let focusGroups: [String: Set<String>] = [
    "core": ["SightlineTypes", "SightlineCore", "SightlineCoreTests", "sightline-bench", "COnnxRuntime", "SightlineVision"],
    "vision": ["COnnxRuntime", "SightlineTypes", "SightlineVision", "SightlineVisionTests", "sightline-observe"],
    "sensors": ["SightlineTypes", "SightlineSensors", "sightline-sensors"],
    "ui": ["SightlineTypes", "SightlineKit", "SightlineUI", "sightline-calibration-demo"],
    "app": ["SightlineTypes", "SightlineKit", "SightlineUI", "SightlineIntegrations", "Sightline"],
    "integrations": ["SightlineTypes", "SightlineKit", "SightlineIntegrations", "SightlineIntegrationsTests"],
]
if let focus, let keep = focusGroups[focus] {
    targets = targets.filter { keep.contains($0.name) }
}

let package = Package(
    name: "Sightline",
    platforms: [.macOS(.v14)],
    targets: targets,
    swiftLanguageModes: [.v5]
)
