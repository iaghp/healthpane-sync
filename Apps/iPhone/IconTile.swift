import SwiftUI

struct IconTile: View {
    let symbol: String
    let color: Color
    var foreground: Color = .white
    @ScaledMetric(relativeTo: .body) private var side = 29.0

    init(_ symbol: String, _ color: Color) {
        self.symbol = symbol
        self.color = color
    }

    static func neutral(_ symbol: String) -> IconTile {
        var tile = IconTile(symbol, Color(.systemGray5))
        tile.foreground = .primary
        return tile
    }

    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.23, style: .continuous)
            .fill(color.gradient)
            .frame(width: side, height: side)
            .overlay {
                // Fitted to a box inside the tile, not drawn at a font size: a wide symbol (a cloud, a server) would
                // otherwise fill the tile edge to edge while a narrow one sat small in it.
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.medium)
                    .frame(width: side * 0.58, height: side * 0.52)
                    .foregroundStyle(foreground)
            }
            .accessibilityHidden(true)
    }
}

extension Label where Title == Text, Icon == IconTile {
    @MainActor init(_ title: LocalizedStringKey, tile symbol: String, _ color: Color) {
        self.init { Text(title) } icon: { IconTile(symbol, color) }
    }
}

struct Disclosure: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}
