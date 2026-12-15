import AppKit
import SightlineTypes

/// What the engine needs to know about one connected display, read from AppKit/Quartz by `BuiltInDisplay.displays`.
/// Separate from the AppKit calls so the choice of display and its geometry can be tested.
public struct DisplayDescription: Sendable, Equatable {
    public var id: UInt32
    public var isBuiltIn: Bool
    /// Physical panel size reported by the display (zero when unknown).
    public var sizeMM: CGSize
    /// Size in points of the current display mode.
    public var sizePoints: CGSize
    /// Height of the camera housing (notch) at the top, points; 0 without a notch.
    public var safeAreaTop: Double

    public init(id: UInt32, isBuiltIn: Bool, sizeMM: CGSize, sizePoints: CGSize, safeAreaTop: Double) {
        self.id = id; self.isBuiltIn = isBuiltIn; self.sizeMM = sizeMM; self.sizePoints = sizePoints; self.safeAreaTop = safeAreaTop
    }
}

/// The MacBook's own display: the only screen whose position relative to the camera is known. Never another display:
/// with the lid closed (or the built-in display off) there is none, and callers must say so rather than map gaze onto
/// an external monitor.
@MainActor
public enum BuiltInDisplay {
    /// The built-in screen; nil when it is not active (lid closed, external displays only).
    public static var screen: NSScreen? {
        NSScreen.screens.first { CGDisplayIsBuiltin(displayID(of: $0)) != 0 }
    }

    public static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    /// Every active display, as seen now.
    public static var displays: [DisplayDescription] {
        NSScreen.screens.map { screen in
            let id = displayID(of: screen)
            return DisplayDescription(id: id, isBuiltIn: CGDisplayIsBuiltin(id) != 0, sizeMM: CGDisplayScreenSize(id),
                                      sizePoints: screen.frame.size, safeAreaTop: Double(screen.safeAreaInsets.top))
        }
    }

    /// The built-in display among `displays`, if it is active.
    public nonisolated static func select(from displays: [DisplayDescription]) -> DisplayDescription? {
        displays.first { $0.isBuiltIn }
    }

    /// Physical geometry of a built-in display and where the camera sits relative to it. The millimetre size is the
    /// panel's, whatever the display mode; the point size follows the mode, so a calibration (stored in angles and
    /// millimetres) keeps working when the resolution changes.
    public nonisolated static func geometry(of display: DisplayDescription) -> ScreenGeometry {
        let size = display.sizePoints, mm = display.sizeMM
        guard mm.width > 0, mm.height > 0, size.height > 0 else {
            return ScreenGeometry(sizeMM: .init(301.8, 196.0), sizePoints: .init(size.width, size.height), cameraMM: .init(150.9, 3.0))
        }
        let mmPerPoint = Double(mm.height) / Double(size.height)
        // Notched displays house the camera inside the panel, in the middle of the notch.
        // Older designs put it in the bezel, roughly 8 mm above the panel.
        let notch = display.safeAreaTop
        let cameraY = notch > 0 ? notch * mmPerPoint / 2 : -8.0
        return ScreenGeometry(sizeMM: .init(Double(mm.width), Double(mm.height)),
                              sizePoints: .init(Double(size.width), Double(size.height)),
                              cameraMM: .init(Double(mm.width) / 2, cameraY))
    }

    /// Geometry of the built-in display, or nil when it is not active.
    public static var currentGeometry: ScreenGeometry? { select(from: displays).map(geometry(of:)) }

    /// Geometry of the built-in display; a typical 14-inch MacBook Pro when it is not active (for previews and tools;
    /// the engine uses `currentGeometry` and reports the display as unavailable instead).
    public static var geometry: ScreenGeometry { currentGeometry ?? .macBookPro14 }

    /// Converts a point on the built-in display (points, top-left origin) to global AppKit
    /// coordinates (bottom-left origin of the primary screen).
    public static func appKitPoint(fromDisplayPoint p: CGPoint) -> CGPoint {
        guard let f = screen?.frame else { return p }
        return CGPoint(x: f.minX + p.x, y: f.maxY - p.y)
    }

    /// Converts a global AppKit point to built-in display points with a top-left origin.
    public static func displayPoint(fromAppKit p: CGPoint) -> CGPoint {
        guard let f = screen?.frame else { return p }
        return CGPoint(x: p.x - f.minX, y: f.maxY - p.y)
    }

    /// Converts a point on the built-in display to global Quartz coordinates (top-left origin of the
    /// primary screen), as used by CGWarpMouseCursorPosition and CGEvent.
    public static func quartzPoint(fromDisplayPoint p: CGPoint) -> CGPoint {
        guard let screen else { return p }
        let b = CGDisplayBounds(displayID(of: screen))
        return CGPoint(x: b.minX + p.x, y: b.minY + p.y)
    }
}
