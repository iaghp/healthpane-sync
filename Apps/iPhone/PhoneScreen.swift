import HealthPaneSecurity
import HealthPaneSync
import SwiftUI

struct PhoneScreen: View {
    let model: PhoneModel
    @State private var scanning = false
    @State private var pasting = false
    @State private var pastedCode = ""
    @State private var offeredCode: String?
    /// Sheets of the Sync tab, held here so rows changing under them can't close them.
    @State private var choosingResend = false
    @State private var showingShares = false
    @State private var tab = PhoneScreen.opened == nil || PhoneScreen.opened == "sync" ? "sync" : "settings"

    /// Debug launch argument (`-open sync|settings|sources|wakeups|access|date|device`) to open directly on a specific screen.
    private static let opened: String? = {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-open"), index + 1 < arguments.count { return arguments[index + 1] }
        #endif
        return nil
    }()

    @ViewBuilder private var settings: some View {
        switch Self.opened {
        case "sources": SourcesPage(model: model)
        case "wakeups": RecentWakeUps(entries: model.wakeLog.entries)
        case "access": DataAccessPage(model: model)
        case "date": DataBackToSheet(model: model)
        case "device": if let device = model.devices.devices.first { DeviceDetail(model: model, device: device) }
        default: PhoneSettings(model: model)
        }
    }

    var body: some View {
        Group {
            if model.isReady {
                TabView(selection: $tab) {
                    NavigationStack { dashboard }
                        .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                        .tag("sync")
                    NavigationStack { settings }
                        .tabItem { Label("Settings", systemImage: "gearshape") }
                        .tag("settings")
                }
            } else {
                NavigationStack { setup }
            }
        }
        // External pairing links (web pages, messages, Camera QR scans) always require explicit confirmation because
        // pairing grants access to the Health dataset. Codes scanned or pasted directly inside the app proceed immediately.
        .onOpenURL { offeredCode = $0.absoluteString }
        .alert("Pair with this Mac?", isPresented: Binding(get: { offeredCode != nil }, set: { if !$0 { offeredCode = nil } }),
               presenting: offeredCode) { code in
            Button("Pair") { model.pair(withCode: code) }
            Button("Cancel", role: .cancel) {}
        } message: { code in
            // A link can name any device and any host, so what it names is shown before anything is sent there.
            let invitation = try? PairingInvitation(link: code.trimmingCharacters(in: .whitespacesAndNewlines))
            let device = invitation.map { "“\($0.name)”" } ?? "the Mac that made it"
            let hosts = invitation?.destinations ?? []
            let through = hosts.isEmpty ? "" : " It names \(hosts.formatted(.list(type: .and))) as where to reach it."
            Text(model.devices.devices.isEmpty
                 ? "A pairing link opened HealthPane. Your Health data will be sent to \(device).\(through) Only pair if the link came from HealthPane on your own Mac."
                 : "A pairing link opened HealthPane. Your Health data will also be sent to \(device), as well as to your other devices.\(through) Only pair if the link came from HealthPane on your own Mac.")
        }
        .sheet(isPresented: $scanning) {
            CodeScannerSheet { code in
                scanning = false
                model.pair(withCode: code)
            }
        }
        .alert("Paste pairing code", isPresented: $pasting) {
            TextField("healthpane://pair/…", text: $pastedCode)
            Button("Pair") { model.pair(withCode: pastedCode) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Copy the code from HealthPane on your Mac.")
        }
    }

    // MARK: Dashboard

    private var dashboard: some View {
        List {
            if let problem = model.problem { ProblemRow(problem: problem) }
            SyncSection(model: model)
            CategoriesSection(model: model, showShares: { showingShares = true })
            VerifySection(model: model, sendAgain: { choosingResend = true })
        }
        .listSectionSpacing(.compact)
        .navigationTitle("HealthPane")
        .sheet(isPresented: $choosingResend) { ResendSheet(model: model) }
        .sheet(isPresented: $showingShares) { CategoryShares(model: model) }
    }

    // MARK: Setup

    private var setup: some View {
        SetupView(model: model, scan: { scanning = true }, paste: {
            pastedCode = UIPasteboard.general.string ?? ""
            pasting = true
        })
    }
}

private struct PhoneSettings: View {
    let model: PhoneModel
    @Environment(\.openURL) private var openURL
    @State private var addingDevice = false
    @State private var scanning = false
    @State private var pasting = false
    @State private var pastedCode = ""
    /// Shown by the list, so rows changing under it can't close it.
    @State private var choosingDataDate = false

    var body: some View {
        List {
            if let problem = model.problem { ProblemRow(problem: problem) }
            if UIApplication.shared.backgroundRefreshStatus == .denied {
                Section {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        Label("Background App Refresh is off", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                } footer: {
                    Text("Without it, HealthPane sends in the background only when Health wakes it.")
                }
            }
            Section {
                ForEach(model.devices.devices) { device in
                    NavigationLink {
                        DeviceDetail(model: model, device: device)
                    } label: {
                        let reach = model.reach(device)
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.invitation.name)
                                Text(reach.text).font(.footnote).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: reach.hasEverything ? "laptopcomputer" : "laptopcomputer.slash")
                        }
                    }
                }
                if model.isPairing {
                    Label { Text("Pairing…") } icon: { ProgressView() }
                } else {
                    Button("Add a Device…", systemImage: "plus") { addingDevice = true }
                        .confirmationDialog("Add a device", isPresented: $addingDevice, titleVisibility: .visible) {
                            Button("Scan Code on Mac") { scanning = true }
                            Button("Paste Code") {
                                pastedCode = UIPasteboard.general.string ?? ""
                                pasting = true
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Show a pairing code in HealthPane on the new Mac. It copies your history from your other devices over Wi-Fi, so this iPhone doesn't send it all again.")
                        }
                }
            } header: {
                Text("Devices")
            } footer: {
                if model.devices.devices.count > 1 {
                    Text("HealthPane sends everything to each of these. Each one gets it straight from this iPhone, or from your relay.")
                }
            }
            DataSection(model: model, chooseDate: { choosingDataDate = true })
            HealthAccessSection(model: model)
            RelaySection(model: model)
            if !PhoneModel.isDemo { WakeSection(model: model) }
            DiagnosticsSection(model: model)
        }
        .navigationTitle("Settings")
        .sheet(isPresented: $choosingDataDate) { DataBackToSheet(model: model) }
        .sheet(isPresented: $scanning) {
            CodeScannerSheet { code in
                scanning = false
                model.pair(withCode: code)
            }
        }
        .alert("Paste pairing code", isPresented: $pasting) {
            TextField("healthpane://pair/…", text: $pastedCode)
            Button("Pair") { model.pair(withCode: pastedCode) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Copy the code from HealthPane on the Mac you're adding.")
        }
    }
}

private extension PairedDevices.Device.KeyProtection {
    var title: String {
        switch self {
        case .pairingSecretAndKEM: "Pairing secret and ML-KEM"
        case .pairingSecret: "Pairing secret"
        case .agreementKey: "This device's key alone"
        }
    }

    var explanation: String {
        switch self {
        case .pairingSecretAndKEM:
            "The keys that open your data reach this device sealed three ways: to its own key, with a secret from the code you scanned, and with ML-KEM, which quantum computers aren't known to break."
        case .pairingSecret:
            "The keys that open your data reach this device sealed to its own key and with a secret from the code you scanned, which never travels. ML-KEM, a third layer, needs iOS 26 on this iPhone and macOS 26 on the device. Once both have it, pair again: that changes the key, so what is sent from then on has all three."
        case .agreementKey:
            "This device was paired with an earlier HealthPane, so the keys that open your data reach it sealed to its own key alone. Pair it again to add the code's secret: that changes the key, so what is sent from then on is covered."
        }
    }
}

private struct DeviceDetail: View {
    let model: PhoneModel
    let device: PairedDevices.Device
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting = false

    var body: some View {
        List {
            Section {
                ConnectionPicture(reach: model.reach(device), usesRelay: device.invitation.relayURL != nil)
            }
            RouteSection(address: device.invitation.directAddress?.host, relayHost: device.invitation.relayURL?.host())
            Section {
                let reach = model.reach(device)
                LabeledContent("Received") {
                    if reach.hasEverything, let lastSync = model.lastSync {
                        Text("Everything, \(lastSync.formatted(.relative(presentation: .named)))")
                    } else {
                        Text(reach.text)
                    }
                }
                // Verify asks the first device only (docs/devices.md), so only it has a result to show.
                if model.devices.devices.first?.id == device.id {
                    let status = model.verifyStatus
                    LabeledContent("Verify") {
                        Text(status?.title ?? "Not checked yet")
                            .foregroundStyle(status?.matched == false ? Color.orange : Color.secondary)
                    }
                }
                LabeledContent("Paired", value: device.added.formatted(date: .abbreviated, time: .omitted))
                LabeledContent("Keys protected by", value: device.keyProtection.title)
            } header: {
                Text(device.invitation.name)
            } footer: {
                Text(device.keyProtection.explanation)
            }
            Section {
                Button("Forget This Device", systemImage: "minus.circle", role: .destructive) { forgetting = true }
                    .foregroundStyle(.red)
                    .confirmationDialog("Forget \(device.invitation.name)?", isPresented: $forgetting, titleVisibility: .visible) {
                        Button("Forget \(device.invitation.name)", role: .destructive) {
                            // Back first: forgetting the last device swaps the tabs for setup, which this screen would outlive.
                            dismiss()
                            model.forget(device.id)
                        }
                    } message: {
                        Text("HealthPane stops sending to it and changes the key, so it can't read anything sent from now on. What's on it already stays there.")
                    }
            }
        }
        .navigationTitle(device.invitation.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ProblemRow: View {
    let problem: String

    var body: some View {
        Section {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.orange)
        }
    }
}

private struct ConnectionPicture: View {
    let reach: MacReach
    let usesRelay: Bool

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "iphone")
                link(reach.hasEverything || reach.leftOnRelay)
                if reach.leftOnRelay {
                    Image(systemName: "server.rack").font(.title2)
                    link(false)
                }
                Image(systemName: "laptopcomputer")
            }
            .font(.system(size: 34, weight: .light))
            .foregroundStyle(.primary, .secondary)
            .accessibilityHidden(true)
            Text(reach.text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            // The other way to this device, or that there is none. Not drawn while batches wait on the relay: then it
            // is in the line above.
            if !reach.leftOnRelay {
                HStack(spacing: 8) {
                    dashes
                    Image(systemName: "server.rack")
                    Text(usesRelay ? "Your relay, standing by" : "No relay set up")
                        .lineLimit(1)
                        .layoutPriority(1)
                    dashes
                }
                .font(.footnote)
                .foregroundStyle(usesRelay ? .secondary : .tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private var dashes: some View {
        DashedLine()
            .stroke(.tertiary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [3, 4]))
            .frame(minWidth: 16, maxWidth: .infinity, minHeight: 2, maxHeight: 2)
            .accessibilityHidden(true)
    }

    private func link(_ reached: Bool) -> some View {
        Capsule()
            .fill(reached ? AnyShapeStyle(.green) : AnyShapeStyle(.quaternary))
            .frame(height: 3)
    }
}
