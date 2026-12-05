import HealthPaneSecurity
import HealthPaneSync
import SwiftUI

struct DevicesSettingsView: View {
    let model: MacModel
    @State private var removing: UUID?
    @State private var address = ""

    var body: some View {
        Form {
            Section("Paired iPhones") {
                if model.pairedPhones.isEmpty {
                    LabeledContent {
                        Button("Pair iPhone…") { model.showPairingCode() }
                            .disabled(!model.canPair)
                    } label: {
                        Label { Text("No iPhone paired") } icon: { SettingsIcon(symbol: "iphone.slash", color: .gray) }
                    }
                }
                ForEach(model.pairedPhones, id: \.self) { phoneID in
                    LabeledContent {
                        Button("Remove…", role: .destructive) { removing = phoneID }
                    } label: {
                        Label {
                            Text("iPhone")
                            Text(phoneID.uuidString.prefix(8)).monospaced()
                        } icon: {
                            SettingsIcon(symbol: "iphone", color: .pink)
                        }
                    }
                    .accessibilityLabel("iPhone \(phoneID.uuidString.prefix(8))")
                }
                if !model.pendingRevocations.isEmpty {
                    LabeledContent {
                        InfoButton("Until your relay confirms, it still accepts uploads from a removed iPhone, though this Mac won't open them. HealthPane asks again whenever it reaches the relay.")
                    } label: {
                        Label("Relay hasn't confirmed ^[\(model.pendingRevocations.count) removal](inflect: true) yet",
                              systemImage: "clock.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                    }
                }
                if let problem = model.deviceProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            if model.removedByPhone || !model.otherDevices.isEmpty {
                Section {
                    if model.removedByPhone {
                        Label("Your iPhone removed this Mac. Nothing it sends from now on can be opened here; what arrived before stays.",
                              systemImage: "minus.circle").foregroundStyle(.secondary)
                    }
                    if let copying = model.copyingText {
                        Label(copying, systemImage: model.seedProblem == nil ? "square.and.arrow.down" : "exclamationmark.triangle.fill")
                            .foregroundStyle(model.seedProblem == nil ? Color.secondary : Color.orange)
                    }
                    ForEach(model.otherDevices, id: \.id) { device in
                        Label {
                            Text(device.name)
                        } icon: {
                            SettingsIcon(symbol: "laptopcomputer", color: .gray)
                        }
                    }
                } header: {
                    InfoHeader(title: "Also receiving your iPhone's data",
                               info: "Your iPhone sends the same data to each of these devices. You add or forget them in HealthPane on your iPhone, in Settings › Devices.")
                }
            }
            Section {
                // Verbatim, or the name in the prompt is drawn as a link.
                TextField("Address", text: $address, prompt: Text(verbatim: "my-mac.example.ts.net"))
                    .onSubmit { model.setDirectHost(address) }
                if let problem = model.directProblem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else if model.directHost != nil, model.listening, model.directPort == nil {
                    Label("Port \(String(model.addressPort)) is in use on this Mac, so your iPhone can't reach it at an address until HealthPane is reopened with the port free.",
                          systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else if model.isPaired, model.directHost != nil {
                    Label("Pair your iPhone again so it learns this address.", systemImage: "qrcode").foregroundStyle(.secondary)
                }
                HStack {
                    if model.directHost != nil {
                        Button("Remove Address", role: .destructive) {
                            address = ""
                            model.setDirectHost("")
                        }
                    }
                    Spacer()
                    Button("Save") { model.setDirectHost(address) }
                        .disabled(address.trimmingCharacters(in: .whitespaces) == (model.directHost ?? ""))
                }
                .disabled(model.isDemo)
            } header: {
                InfoHeader(title: "Away from your network",
                           info: "If your iPhone can reach this Mac at a name or IP address when it isn't on the same Wi-Fi, for example its name on a Tailscale network, enter it here. Your iPhone then sends straight to this Mac there too, on port \(String(model.addressPort)). The data is encrypted as always, and your iPhone only trusts replies signed by this Mac, whatever answers at the address.")
            }
            WakeSection(model: model)
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.width)
        .onAppear { address = model.directHost ?? "" }
        .alert("Remove this iPhone?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { phoneID in
            Button("Remove", role: .destructive) {
                Task { await model.removePhone(phoneID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(model.pairedPhones.count == 1
                 ? "It stops sending to this Mac, here or through your relay; what it sent stays. It's the only paired iPhone, so the pairing code shows again."
                 : "It stops sending to this Mac, here or through your relay; what it sent stays.")
        }
    }
}

private struct WakeSection: View {
    let model: MacModel

    var body: some View {
        Section {
            ForEach(WakePath.allCases, id: \.self) { path in
                Toggle(isOn: isOn(path)) {
                    Label {
                        Text(path == .iCloud ? "Through iCloud" : "Through your relay")
                        status(path)
                    } icon: {
                        SettingsIcon(symbol: path == .iCloud ? "icloud.fill" : "server.rack",
                                     color: path == .iCloud ? .blue : .indigo)
                    }
                }
                .disabled(model.isDemo)
            }
        } header: {
            InfoHeader(title: "Wake iPhone",
                       info: "When HealthPane comes to the front, it wakes your iPhone so it sends what's new, each way at most once every 10 minutes: iOS stops delivering these silent wake-ups to apps that send too many. iCloud needs both devices on the same Apple Account; the relay needs an Apple push key.")
        }
    }

    private func isOn(_ path: WakePath) -> Binding<Bool> {
        Binding {
            !model.wakePathsOff.contains(path)
        } set: { on in
            if on { model.wakePathsOff.remove(path) } else { model.wakePathsOff.insert(path) }
        }
    }

    private func status(_ path: WakePath) -> Text {
        if model.isDemo { return Text("Not used with demo data") }
        if path == .relay, model.relayURL == nil { return Text("No relay set up") }
        if model.wakesInFlight.contains(path) { return Text("Waking…") }
        guard let attempt = model.wakeAttempts[path] else {
            return Text("Not tried yet")
        }
        let when = attempt.date.formatted(.relative(presentation: .named))
        return switch attempt.outcome {
        case .sent: Text("Sent \(when)")
        case .skipped: Text("Skipped \(when): the relay had just woken it")
        case .unavailable(let reason): Text(reason)
        case .failed(let reason): Text("Failed \(when): \(reason)")
        }
    }
}
