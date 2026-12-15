import SwiftUI

/// Full-screen chrome shared by every stage: ink background and a dim 1 pt flow indicator on the bottom edge.
public struct CalibrationScreen<Content: View>: View {
    let flow: Double
    let size: CGSize
    let content: Content
    public init(flow: Double, size: CGSize, @ViewBuilder content: () -> Content) {
        self.flow = flow; self.size = size; self.content = content()
    }
    public var body: some View {
        ZStack {
            SLColor.ink
            content
        }
        .overlay(alignment: .bottom) {
            ZStack(alignment: .leading) {
                Rectangle().fill(SLColor.bone.opacity(0.06))
                Rectangle().fill(SLColor.bone.opacity(0.16)).frame(width: size.width * min(max(flow, 0), 1))
            }
            .frame(height: 1)
        }
        .frame(width: size.width, height: size.height)
        .ignoresSafeArea()
    }
}
