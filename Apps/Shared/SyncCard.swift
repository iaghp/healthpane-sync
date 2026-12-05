import HealthPaneSync
import SwiftUI

/// Turns the two arrows round while a sync runs. Still under Reduce Motion, and before iOS 18 and macOS 15, which
/// have no such effect.
struct Turning: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.symbolEffect(.rotate, options: .repeat(.continuous), isActive: active && !reduceMotion)
        } else {
            content
        }
    }
}

struct DashedLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        }
    }
}

struct ShareSummary: View {
    let shares: [CategoryShare]
    var isOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Data categories").font(.headline)
                Spacer()
                Text("\(shares.reduce(0) { $0 + $1.samples }.formatted(.number.notation(.compactName).precision(.significantDigits(3)))) samples")
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            ShareBar(shares: shares)
            ViewThatFits(in: .horizontal) {
                ShareLegend(shares: shares, named: 3)
                ShareLegend(shares: shares, named: 2)
                ShareLegend(shares: shares, named: 1)
            }
        }
        .contentShape(Rectangle())
    }
}

struct ShareLegend: View {
    let shares: [CategoryShare]
    let named: Int

    var body: some View {
        HStack(spacing: 12) {
            ForEach(shares.prefix(named), id: \.category) { share in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(share.category.tint).frame(width: 9, height: 9)
                    Text("\(share.category.title) \(share.share.formatted(.percent.precision(.fractionLength(0))))")
                }
            }
            if shares.count > named {
                Text("\(shares.count - named) more")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// The categories side by side, each as wide as its share. Tiny ones still get a sliver.
struct ShareBar: View {
    let shares: [CategoryShare]

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 2) {
                ForEach(shares, id: \.category) { share in
                    share.category.tint
                        .frame(width: max(3, (geometry.size.width - 2 * CGFloat(shares.count - 1)) * share.share))
                }
            }
        }
        .frame(height: 12)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}
