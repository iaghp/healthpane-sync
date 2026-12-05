import HealthPaneSync
import SwiftUI

struct SetupView: View {
    let model: PhoneModel
    let scan: () -> Void
    let paste: () -> Void

    private enum Step: Int { case health = 1, pair, send }

    private var current: Step {
        if !model.healthRequested { return .health }
        return model.devices.devices.isEmpty ? .pair : .send
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.12), in: .rect(cornerRadius: 14))
                }
                VStack(alignment: .leading, spacing: 22) {
                    row(.health, "Allow Health access", "Read only. Tap Turn On All.")
                    if model.healthRequested, HealthKitSource.supportsMedications { medications }
                    row(.pair, "Pair with your Mac", "Scan the code on your Mac. Same Wi-Fi.")
                    row(.send, "Send your history", "Everything in Health, however old.")
                }
                .padding(20)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
            }
            .padding(.horizontal, 20)
            .padding(.top, 32)
            .padding(.bottom, 16)
        }
        .background(Color(.systemGroupedBackground))
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .bottom) { actions }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "heart.text.square.fill")
                .font(.system(size: 52))
                .foregroundStyle(.white, .pink.gradient)
                .accessibilityHidden(true)
            Text("Your Health,\non your Mac")
                .font(.largeTitle.bold())
            Text("Encrypted on this iPhone. Only your Mac can read it.")
                .font(.body)
                .foregroundStyle(.secondary)
        }
    }

    private func row(_ step: Step, _ title: String, _ detail: String) -> some View {
        let done = step.rawValue < current.rawValue
        let upcoming = step.rawValue > current.rawValue
        return HStack(alignment: .firstTextBaseline, spacing: 14) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Image(systemName: "\(step.rawValue).circle\(upcoming ? "" : ".fill")")
                        .foregroundStyle(upcoming ? Color.secondary : Color.accentColor)
                }
            }
            .font(.title2)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .opacity(upcoming ? 0.6 : 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(step.rawValue)\(done ? ", done" : ""): \(title). \(detail)")
    }

    private var medications: some View {
        HStack(spacing: 14) {
            Image(systemName: HealthCategory.medications.symbol)
                .font(.title3)
                .foregroundStyle(.teal)
                .frame(width: 28)
                .accessibilityHidden(true)
            // iOS reports the sheet as done even when nothing was picked, so this never says "shared".
            Text(model.medicationsRequested ? "Medication access requested" : "Medications, optional")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(model.medicationsRequested ? "Change" : "Choose") { model.chooseMedications() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    @ViewBuilder private var actions: some View {
        VStack(spacing: 10) {
            switch current {
            case .health:
                primary("Allow Health Access", systemImage: "heart.fill") { model.requestHealthAccess() }
            case .pair where model.isPairing:
                ProgressView("Pairing…").frame(maxWidth: .infinity, minHeight: 50)
            case .pair:
                primary("Scan Code on Mac", systemImage: "qrcode.viewfinder", action: scan)
                Button("Paste code instead", action: paste).font(.subheadline)
            case .send:
                EmptyView()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background(.bar)
    }

    private func primary(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .buttonBorderShape(.capsule)
    }
}
