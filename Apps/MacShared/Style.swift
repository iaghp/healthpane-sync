import SwiftUI

extension View {
    func panel(cornerRadius: CGFloat = 20, tint: Color? = nil) -> some View {
        modifier(Panel(cornerRadius: cornerRadius, tint: tint))
    }

    /// A pointing hand while `active`, over something a click opens. Only from macOS 15, where SwiftUI has it.
    @ViewBuilder
    func linkPointer(_ active: Bool) -> some View {
        if #available(macOS 15, *) { pointerStyle(active ? .link : nil) } else { self }
    }

    func tintedBackground(_ tint: Color) -> some View {
        background {
            LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.06), .clear],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
    }
}

private struct Panel: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26, *) {
            content.glassEffect(tint.map { .regular.tint($0.opacity(0.18)) } ?? .regular, in: shape)
        } else {
            content
                .background {
                    shape.fill(.regularMaterial)
                    if let tint { shape.fill(tint.opacity(0.10)) }
                }
                .overlay(shape.strokeBorder(.primary.opacity(0.06)))
        }
    }
}

struct ValueText: View {
    let parts: (number: String, unit: String)
    var size: CGFloat = 34

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: parts.unit == "%" ? 1 : 4) {
            Text(parts.number)
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .monospacedDigit()
            if !parts.unit.isEmpty {
                Text(parts.unit)
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}
