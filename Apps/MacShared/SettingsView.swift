import SwiftUI

struct SettingsView: View {
    let model: MacModel
    @AppStorage("settingsTab") private var tab = "devices"

    var body: some View {
        TabView(selection: $tab) {
            DevicesSettingsView(model: model)
                .tabItem { Label("Devices", systemImage: "iphone") }
                .tag("devices")
            RelaySettingsView(model: model)
                .tabItem { Label("Relay", systemImage: "server.rack") }
                .tag("relay")
            StorageSettingsView(model: model)
                .tabItem { Label("Storage", systemImage: "internaldrive") }
                .tag("storage")
        }
    }

    /// Every pane is this wide, so switching tabs only changes the window's height.
    static let width: CGFloat = 520
}

struct SettingsIcon: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(color.gradient, in: .rect(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct InfoHeader: View {
    let title: String
    let info: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            InfoButton(info)
        }
    }
}
