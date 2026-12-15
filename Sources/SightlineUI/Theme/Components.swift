import SwiftUI

// MARK: - Components

public enum SLTone: Sendable {
    case ok, warn, neutral, accent
    public var color: Color {
        switch self {
        case .ok: return SLColor.ok
        case .warn: return SLColor.warn
        case .neutral: return SLColor.fog
        case .accent: return SLColor.accent
        }
    }
}

/// A hairline capsule with a tone dot and a short word: "Tracking", "Too close".
public struct SLStatusPill: View {
    let text: String
    let tone: SLTone
    public init(_ text: String, tone: SLTone = .neutral) { self.text = text; self.tone = tone }
    public var body: some View {
        HStack(spacing: 7) {
            Circle().fill(tone.color).frame(width: 5, height: 5)
            Text(text).font(SLFont.label).foregroundStyle(SLColor.bone)
        }
        .padding(.horizontal, 11).padding(.vertical, 5)
        .overlay(Capsule().strokeBorder(SLColor.hairlineStrong, lineWidth: 1))
    }
}

/// A labelled live number: thin tabular numerals with a small unit.
public struct SLMetricReadout: View {
    public enum Size { case regular, large, hero }
    let label: String
    let value: String
    let unit: String?
    let tone: SLTone?
    let size: Size
    public init(_ label: String, value: String, unit: String? = nil, tone: SLTone? = nil, size: Size = .regular) {
        self.label = label; self.value = value; self.unit = unit; self.tone = tone; self.size = size
    }
    private var numeralSize: CGFloat { switch size { case .regular: return 34; case .large: return 56; case .hero: return 112 } }
    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(SLFont.caption).foregroundStyle(SLColor.mist)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(SLFont.numeral(numeralSize)).foregroundStyle(SLColor.bone)
                if let unit {
                    Text(unit).font(SLFont.numeral(numeralSize * 0.4)).foregroundStyle(tone?.color ?? SLColor.mist)
                }
            }
        }
    }
}

/// The main action. `emphasised` fills it with the accent (use when the next step is ready);
/// otherwise it is an outlined bone button. Never disabled by the design system itself.
public struct SLPrimaryButtonStyle: ButtonStyle {
    let emphasised: Bool
    public init(emphasised: Bool = true) { self.emphasised = emphasised }
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(SLFont.headline)
            .foregroundStyle(emphasised ? SLColor.onAccent : SLColor.bone)
            .padding(.horizontal, 26).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: SLRadius.small).fill(emphasised ? SLColor.accent : .clear))
            .overlay(RoundedRectangle(cornerRadius: SLRadius.small)
                .strokeBorder(emphasised ? Color.clear : SLColor.hairlineStrong, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

/// A quiet text button with a hairline underline on press.
public struct SLSecondaryButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(SLFont.body)
            .foregroundStyle(configuration.isPressed ? SLColor.bone : SLColor.mist)
            .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

/// Graphite plate with a hairline border.
public struct SLCardSurface: ViewModifier {
    let padding: CGFloat
    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(RoundedRectangle(cornerRadius: SLRadius.card).fill(SLColor.graphite))
            .overlay(RoundedRectangle(cornerRadius: SLRadius.card).strokeBorder(SLColor.hairline, lineWidth: 1))
    }
}

public extension View {
    func slCard(padding: CGFloat = SLSpace.lg) -> some View { modifier(SLCardSurface(padding: padding)) }
}

/// L-shaped registration ticks at the four corners of a rect, like a viewfinder frame.
public struct ReticleCorners: Shape {
    public var arm: CGFloat
    public init(arm: CGFloat = 14) { self.arm = arm }
    public func path(in r: CGRect) -> Path {
        var p = Path()
        for (cx, sx) in [(r.minX, CGFloat(1)), (r.maxX, -1)] {
            for (cy, sy) in [(r.minY, CGFloat(1)), (r.maxY, -1)] {
                p.move(to: CGPoint(x: cx + sx * arm, y: cy))
                p.addLine(to: CGPoint(x: cx, y: cy))
                p.addLine(to: CGPoint(x: cx, y: cy + sy * arm))
            }
        }
        return p
    }
}
