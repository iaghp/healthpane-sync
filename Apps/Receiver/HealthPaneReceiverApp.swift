import HealthPaneSecurity
import SwiftUI

@main
struct HealthPaneReceiverApp: App {
    /// Created once `MacModel.settleLocation()` finishes, which may take a while if a pending folder move runs.
    @State private var model: MacModel?

    var body: some Scene {
        Window("HealthPane Receiver", id: "main") {
            Group {
                if let model {
                    ReceiverScreen(model: model)
                } else {
                    OpeningView(isMoving: MacModel.hasMoveWaiting)
                        .frame(width: SettingsView.width, height: 560)
                }
            }
            .defaultAppStorage(MacModel.viewDefaults)
            .task { await open() }
        }
        .defaultSize(width: SettingsView.width, height: 760)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Pair iPhone…") { model?.showPairingCode() }
                    .disabled(model?.canPair != true || model?.pairing != nil)
            }
        }

        Settings {
            if let model {
                SettingsView(model: model)
                    .defaultAppStorage(MacModel.viewDefaults)
            }
        }
    }

    private func open() async {
        guard model == nil else { return }
        await MacModel.settleLocation()
        // Another window open may have initialized the model while location settling was in progress.
        guard model == nil else { return }
        // Distinguish from HealthPane for Mac on the same machine both by display name on the iPhone and by port.
        model = MacModel(nameSuffix: " (Receiver)", addressPort: DirectAddress.defaultPort + 1,
                         demoData: { try await ReceiverDemo.seed($0) })
    }
}
