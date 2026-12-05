import SwiftUI

struct RelaySettingsView: View {
    let model: MacModel
    @State private var address = ""
    @State private var setupToken = ""

    var body: some View {
        Form {
            Section {
                // Verbatim, or the address in the prompt is drawn as a link.
                TextField("Address", text: $address, prompt: Text(verbatim: "https://relay.example.com"))
                SecureField("Setup token", text: $setupToken, prompt: Text("Only needed once"))
                if model.relayURL != nil || model.relayProblem != nil {
                    LabeledContent("Status") { status }
                }
                HStack {
                    if model.relayURL != nil { Button("Stop Using Relay", role: .destructive) { model.removeRelay() } }
                    Spacer()
                    Button("Connect") { model.configureRelay(address: address, setupToken: setupToken) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(address.isEmpty)
                }
            } header: {
                InfoHeader(title: "Your relay",
                           info: "A relay you host passes your iPhone's encrypted data to this Mac when they aren't on the same Wi-Fi. It can't read it. The setup token is the one you chose when starting the relay; it's only needed once.")
            }
            if model.isPaired && model.relayURL != nil {
                Label("Pair your iPhone again so it learns this address.", systemImage: "qrcode")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.width)
        .onAppear { address = model.relayURL?.absoluteString ?? "" }
    }

    @ViewBuilder private var status: some View {
        if let problem = model.relayProblem {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .multilineTextAlignment(.trailing)
        } else if model.relayConnected {
            Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        } else {
            Label("Connecting…", systemImage: "clock").foregroundStyle(.secondary)
        }
    }
}
