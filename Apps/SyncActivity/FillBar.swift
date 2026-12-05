import SwiftUI

struct FillBar: View {
    let fraction: Double
    let tint: Color
    let height: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Capsule()
            .fill(.quaternary)
            .overlay(alignment: .leading) {
                GeometryReader { geometry in
                    Capsule()
                        .fill(tint)
                        .frame(width: fraction > 0 ? max(height, geometry.size.width * min(fraction, 1)) : 0)
                }
            }
            .frame(height: height)
            .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: fraction)
            .accessibilityHidden(true)
    }
}
