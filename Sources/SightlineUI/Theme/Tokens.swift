import SwiftUI

// MARK: - Sightline design system
//
// Direction: a precision optical instrument. Dark, calm, exact. Thin strokes, rangefinder
// reticles and lens markings, generous negative space, one luminous accent used sparingly.
//
// Rules of use
//  - Surfaces are near-black with a cool cast (`ink` < `graphite` < `plate`). Never pure black, never grey cards.
//  - Structure is drawn with 1 pt hairlines (`hairline`, `hairlineStrong`), not with shadows or fills.
//  - `accent` (rangefinder gold) marks exactly one thing per screen: the thing that is live or the
//    action to take next (progress arc, the emphasised primary button, a measured result).
//  - Status colours are quiet: `ok` sage, `warn` coral. They colour a glyph or a dot, never a surface.
//  - Words are set in the system sans; the single serif (New York) is reserved for display words
//    (screen titles, a grade). Live numbers are always tabular (`SLFont.numeral`, `SLFont.readout`).
//  - Corner radii are small (`SLRadius`), as on a lens barrel's engraved plates.

public enum SLColor {
    /// Screen background. Constant across every calibration dot stage (pupil size depends on it).
    public static let ink = Color(slHex: 0x07090B)
    /// Raised area on ink (cards, map interiors).
    public static let graphite = Color(slHex: 0x0D1114)
    /// A step above graphite (pressed states, gauge bands).
    public static let plate = Color(slHex: 0x151B20)
    /// 1 pt structural line.
    public static let hairline = Color(slHex: 0x222C33)
    /// 1 pt line that must read at a glance (outlines of controls, frames).
    public static let hairlineStrong = Color(slHex: 0x384650)

    /// Primary text and the calibration dot centre.
    public static let bone = Color(slHex: 0xE6EAE7)
    /// Secondary text.
    public static let mist = Color(slHex: 0x93A0A6)
    /// Tertiary text, disabled, scale marks.
    public static let fog = Color(slHex: 0x5C6870)

    /// The one luminous accent: rangefinder-patch gold.
    public static let accent = Color(slHex: 0xF0B955)
    /// Text/glyphs on top of `accent`.
    public static let onAccent = Color(slHex: 0x15110A)
    /// Passing check.
    public static let ok = Color(slHex: 0x86B9A6)
    /// Failing check, poor result.
    public static let warn = Color(slHex: 0xE8765A)
}

public enum SLFont {
    /// Screen titles and the grade word. Serif, light.
    public static func display(_ size: CGFloat = 40) -> Font { .system(size: size, weight: .light, design: .serif) }
    public static let title = Font.system(size: 26, weight: .regular, design: .serif)
    public static let headline = Font.system(size: 15, weight: .medium)
    public static let body = Font.system(size: 15)
    public static let caption = Font.system(size: 12)
    public static let label = Font.system(size: 12, weight: .medium)
    /// Big live number (thin, tabular). Use sizes 40…120.
    public static func numeral(_ size: CGFloat) -> Font { .system(size: size, weight: .thin).monospacedDigit() }
    /// Small live value inside a row.
    public static let readout = Font.system(size: 13, weight: .regular, design: .monospaced)
}

/// 4 pt spacing scale.
public enum SLSpace {
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 8
    public static let sm: CGFloat = 12
    public static let md: CGFloat = 16
    public static let lg: CGFloat = 24
    public static let xl: CGFloat = 40
    public static let xxl: CGFloat = 64
}

public enum SLRadius {
    public static let small: CGFloat = 3
    public static let card: CGFloat = 6
}

extension Color {
    init(slHex hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}
