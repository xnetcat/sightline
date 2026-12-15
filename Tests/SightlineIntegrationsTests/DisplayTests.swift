import CoreGraphics
import Testing
import SightlineKit
import SightlineTypes

/// The choice of display and its geometry, without AppKit.
struct BuiltInDisplaySelectionTests {
    let builtIn = DisplayDescription(id: 1, isBuiltIn: true, sizeMM: CGSize(width: 301.8, height: 196), sizePoints: CGSize(width: 1512, height: 982),
                                     safeAreaTop: 32)
    let external = DisplayDescription(id: 2, isBuiltIn: false, sizeMM: CGSize(width: 597, height: 336), sizePoints: CGSize(width: 2560, height: 1440),
                                      safeAreaTop: 0)

    @Test func picksTheBuiltInDisplayWhateverTheOrder() {
        #expect(BuiltInDisplay.select(from: [external, builtIn]) == builtIn)
        #expect(BuiltInDisplay.select(from: [builtIn, external]) == builtIn)
    }

    /// Clamshell mode: only the external display is active. Its geometry must never stand in for the lid's.
    @Test func noBuiltInDisplayMeansNone() {
        #expect(BuiltInDisplay.select(from: [external]) == nil)
        #expect(BuiltInDisplay.select(from: []) == nil)
    }

    @Test func geometryFollowsTheDisplayModeButNotThePanel() {
        let native = BuiltInDisplay.geometry(of: builtIn)
        #expect(native.sizeMM == Vec2(301.8, 196) && native.sizePoints == Vec2(1512, 982))
        // Notch camera: centred, half the notch height into the panel.
        #expect(abs(native.cameraMM.x - 150.9) < 1e-9 && abs(native.cameraMM.y - 32 * 196 / 982 / 2) < 1e-9)

        // "More space": same panel in millimetres, more points; the notch is proportionally fewer points.
        var scaled = builtIn
        scaled.sizePoints = CGSize(width: 1800, height: 1169)
        scaled.safeAreaTop = 32 * 1169 / 982
        let more = BuiltInDisplay.geometry(of: scaled)
        #expect(more.sizeMM == native.sizeMM)
        #expect(more.sizePoints == Vec2(1800, 1169))
        #expect(abs(more.cameraMM.y - native.cameraMM.y) < 1e-6)
        // The same physical spot maps to the new points.
        let spot = Vec2(100, 50)
        #expect(abs(more.points(fromMM: spot).x - 100 * 1800 / 301.8) < 1e-6)
    }

    @Test func unknownPanelSizeFallsBackToTypicalMillimetres() {
        var unknown = builtIn
        unknown.sizeMM = .zero
        let g = BuiltInDisplay.geometry(of: unknown)
        #expect(g.sizeMM == Vec2(301.8, 196) && g.sizePoints == Vec2(1512, 982))
    }
}
