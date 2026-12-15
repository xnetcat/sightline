import SwiftUI
import SightlineUI

/// Heading for a card: serif, light.
let cardTitleFont = Font.system(size: 19, weight: .light, design: .serif)

struct Hairline: View {
    var body: some View { Rectangle().fill(SLColor.hairline).frame(height: 1) }
}

/// A graphite card with a serif title.
struct Card<Content: View, Trailing: View>: View {
    let title: String
    let trailing: Trailing
    let content: Content
    init(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title; self.trailing = trailing(); self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: SLSpace.md) {
            HStack {
                Text(title).font(cardTitleFont).foregroundStyle(SLColor.bone)
                Spacer(minLength: SLSpace.sm)
                trailing
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .slCard(padding: SLSpace.lg)
    }
}

/// Label on the left, tabular value on the right, optional quiet note underneath.
struct ValueRow: View {
    let label: String
    let value: String
    var tone: SLTone? = nil
    var note: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(SLFont.body).foregroundStyle(SLColor.bone)
                Spacer(minLength: SLSpace.sm)
                Text(value).font(SLFont.readout).foregroundStyle(tone?.color ?? SLColor.mist)
            }
            if let note { Text(note).font(SLFont.caption).foregroundStyle(SLColor.fog).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.vertical, 9)
    }
}

/// A feature: title and one-line explanation on the left, the control on the right, details underneath.
struct FeatureRow<Control: View, Detail: View>: View {
    let title: String
    let explanation: String
    let control: Control
    let detail: Detail
    init(_ title: String, _ explanation: String, @ViewBuilder control: () -> Control, @ViewBuilder detail: () -> Detail = { EmptyView() }) {
        self.title = title; self.explanation = explanation; self.control = control(); self.detail = detail()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: SLSpace.sm) {
            HStack(alignment: .top, spacing: SLSpace.md) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(SLFont.headline).foregroundStyle(SLColor.bone)
                    Text(explanation).font(SLFont.caption).foregroundStyle(SLColor.mist)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: SLSpace.sm)
                control
            }
            detail
        }
        .padding(.vertical, SLSpace.md)
    }
}

/// Small outlined button for actions inside cards.
struct SLCompactButtonStyle: ButtonStyle {
    var emphasised = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(SLFont.label)
            .foregroundStyle(emphasised ? SLColor.onAccent : SLColor.bone)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: SLRadius.small).fill(emphasised ? SLColor.accent : .clear))
            .overlay(RoundedRectangle(cornerRadius: SLRadius.small).strokeBorder(emphasised ? .clear : SLColor.hairlineStrong, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// A short sentence with a tone dot: warnings and confirmations.
struct HintLine: View {
    let text: String
    var tone: SLTone = .warn
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(tone.color).frame(width: 5, height: 5).offset(y: -1)
            Text(text).font(SLFont.caption).foregroundStyle(SLColor.bone).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension View {
    /// Disabled look for the design system's primary button, which never dims itself.
    func slDisabled(_ disabled: Bool) -> some View {
        self.disabled(disabled).opacity(disabled ? 0.4 : 1)
    }
}
