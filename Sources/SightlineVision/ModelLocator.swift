import Foundation

public enum ModelLocator {
    /// File that marks a usable model directory.
    static let marker = "face_landmarks.onnx"

    /// Checks SIGHTLINE_MODELS env var, then Bundle.main Resources/Models, then a `Models` dir found by walking up
    /// from the executable and from the current directory.
    public static func defaultDirectory() -> URL? {
        let fm = FileManager.default
        func ok(_ url: URL) -> Bool { fm.fileExists(atPath: url.appendingPathComponent(marker).path) }

        if let env = ProcessInfo.processInfo.environment["SIGHTLINE_MODELS"], !env.isEmpty {
            let url = URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
            if ok(url) { return url }
        }
        if let res = Bundle.main.resourceURL?.appendingPathComponent("Models"), ok(res) { return res }

        var starts: [URL] = []
        if let exe = Bundle.main.executableURL { starts.append(exe.resolvingSymlinksInPath().deletingLastPathComponent()) }
        starts.append(URL(fileURLWithPath: fm.currentDirectoryPath))
        for start in starts {
            var dir = start.standardizedFileURL.path
            while true {
                let candidate = URL(fileURLWithPath: dir).appendingPathComponent("Models")
                if ok(candidate) { return candidate }
                let parent = (dir as NSString).deletingLastPathComponent
                if parent.isEmpty || parent == dir { break }
                dir = parent
            }
        }
        return nil
    }
}
