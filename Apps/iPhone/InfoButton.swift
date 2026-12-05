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
            .popover(isPresented: $showing) {
                Text(text)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(idealWidth: 300)
                    .padding()
                    // Without this, iPhone shows the popover as a full sheet.
                    .presentationCompactAdaptation(.popover)
            }
    }
}
