import SwiftUI

// Small controls for settings surfaces. Quiet on purpose: the accent is not used here, so a page full of
// switches does not compete with the one live thing.

/// A hairline switch. On = bone knob on the right, off = dim knob on the left.
public struct SLToggleStyle: ToggleStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: SLSpace.sm) {
                configuration.label
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule().fill(configuration.isOn ? SLColor.plate : Color.clear)
                    Capsule().strokeBorder(configuration.isOn ? SLColor.mist : SLColor.hairlineStrong, lineWidth: 1)
                    Circle().fill(configuration.isOn ? SLColor.bone : SLColor.fog).frame(width: 10, height: 10).padding(.horizontal, 3)
                }
                .frame(width: 34, height: 18)
                .animation(.easeOut(duration: 0.12), value: configuration.isOn)
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

/// A row of mutually exclusive choices, drawn as engraved plates.
public struct SLSegmented<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value
    public init(selection: Binding<Value>, options: [(Value, String)]) {
        self._selection = selection; self.options = options
    }
    public var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let on = option.0 == selection
                Button { selection = option.0 } label: {
                    Text(option.1)
                        .font(SLFont.label)
                        .foregroundStyle(on ? SLColor.bone : SLColor.mist)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(on ? SLColor.plate : Color.clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: SLRadius.small))
        .overlay(RoundedRectangle(cornerRadius: SLRadius.small).strokeBorder(SLColor.hairlineStrong, lineWidth: 1))
    }
}

/// A hairline slider with a round knob.
public struct SLSlider: View {
    @Binding var value: Double
    public init(value: Binding<Double>) { self._value = value }
    public var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = CGFloat(min(max(value, 0), 1)) * w
            ZStack(alignment: .leading) {
                Rectangle().fill(SLColor.hairlineStrong).frame(height: 1)
                Rectangle().fill(SLColor.mist).frame(width: x, height: 1)
                Circle().fill(SLColor.bone).frame(width: 12, height: 12).offset(x: x - 6)
            }
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                value = Double(min(max(g.location.x / max(w, 1), 0), 1))
            })
        }
        .frame(height: 20)
        .accessibilityValue(String(format: "%.0f percent", value * 100))
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: value = min(1, value + 0.1)
            case .decrement: value = max(0, value - 0.1)
            @unknown default: break
            }
        }
    }
}
