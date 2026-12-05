import SwiftUI

struct OpeningView: View {
    let isMoving: Bool

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(isMoving ? "Moving your Health data…" : "Opening your Health data…")
                .font(.title3.weight(.semibold))
            if isMoving {
                Text("Onto another disk this can take a few minutes. Your iPhone keeps what it would send meanwhile.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
