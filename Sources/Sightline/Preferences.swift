import Foundation
import SightlineIntegrations

enum OverlayStyle: String, CaseIterable {
    case off, ring, spotlight
}

extension CursorMode {
    var title: String {
        switch self {
        case .off: return "Off"
        case .teleportOnHotkey: return "Shortcut"
        case .assistOnMouseMove: return "Assist"
        }
    }
}

/// App-level preferences. Engine settings (smoothing, AirPods, click learning) persist themselves.
/// The window frame is stored by AppKit's frame autosave, which also lives in UserDefaults.
struct AppPreferences {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var overlayStyle: OverlayStyle {
        get { defaults.string(forKey: "overlayStyle").flatMap(OverlayStyle.init) ?? .ring }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "overlayStyle") }
    }
    /// The style the menu bar toggle turns on again.
    var lastVisibleOverlayStyle: OverlayStyle {
        get { defaults.string(forKey: "lastOverlayStyle").flatMap(OverlayStyle.init) ?? .ring }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "lastOverlayStyle") }
    }
    var cursorMode: CursorMode {
        get { defaults.string(forKey: "cursorMode").flatMap(CursorMode.init) ?? .off }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "cursorMode") }
    }
    var streamEnabled: Bool {
        get { defaults.bool(forKey: "streamEnabled") }
        nonmutating set { defaults.set(newValue, forKey: "streamEnabled") }
    }
    var streamPort: Int {
        get { let p = defaults.integer(forKey: "streamPort"); return p == 0 ? Int(GazeServer.defaultPort) : p }
        nonmutating set { defaults.set(newValue, forKey: "streamPort") }
    }
    var originPolicy: GazeServer.OriginPolicy {
        get { defaults.string(forKey: "originPolicy").flatMap(GazeServer.OriginPolicy.init) ?? .localOnly }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "originPolicy") }
    }
    var showLandmarks: Bool {
        get { defaults.bool(forKey: "showLandmarks") }
        nonmutating set { defaults.set(newValue, forKey: "showLandmarks") }
    }
    var introDismissed: Bool {
        get { defaults.bool(forKey: "introDismissed") }
        nonmutating set { defaults.set(newValue, forKey: "introDismissed") }
    }
}
