import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingView: View {
    let link: String
    let canCancel: Bool
    /// Replaces the code with a new one, so the old one stops working at once.
    let renew: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Text("Pair your iPhone")
                .font(.largeTitle.bold())
            Text("Scan it with HealthPane on your iPhone. Works once, for 5 minutes.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 380)
            if let image = QRCode.image(for: link) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 240, height: 240)
                    .padding(16)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityLabel("Pairing code")
            }
            HStack {
                Button("Copy code") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    // The code carries a secret: clipboard managers keep no history of what is marked concealed.
                    NSPasteboard.general.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                }
                Button("New code", systemImage: "arrow.clockwise", action: renew)
                    .help("Stops this code working and shows a new one")
                if canCancel { Button("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tintedBackground(.pink)
    }
}

enum QRCode {
    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
