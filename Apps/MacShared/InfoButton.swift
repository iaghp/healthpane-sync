import SwiftUI

struct InfoButton: View {
    let text: String
    @State private var showing = false

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Button("More information", systemImage: "info.circle") { showing = true }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 280, alignment: .leading)
                    .padding(14)
            }
    }
}
