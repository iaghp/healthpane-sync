import HealthPaneSync
import SwiftUI

/// Send again: some categories of Health data over a period, which leaves what the next sync reads as it
/// was. Everything over All time is the one exception: it starts over and sends the whole history again.
struct ResendSheet: View {
    let model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<HealthCategory> = []
    /// `nil` for Custom.
    @State private var preset: ResendPeriod? = .lastWeek
    @State private var from = Calendar.current.date(byAdding: .month, value: -1, to: .now)!
    @State private var to = Date.now
    @State private var startingOver = false

    private static let categories = HealthCategory.allCases.filter {
        !$0.metrics.isEmpty && ($0 != .medications || HealthKitSource.supportsMedications)
    }

    private var isEverything: Bool { chosen.count == Self.categories.count && preset == .allTime }

    var body: some View {
        NavigationStack {
            Form {
                Section("When") {
                    Picker("Period", selection: $preset) {
                        ForEach(ResendPeriod.presets, id: \.self) { Text($0.title).tag(Optional($0)) }
                        Text("Custom").tag(ResendPeriod?.none)
                    }
                    if preset == nil {
                        DatePicker("From", selection: $from, in: ...to, displayedComponents: .date)
                        DatePicker("To", selection: $to, in: from...Date.now, displayedComponents: .date)
                    }
                }
                Section("What") {
                    Toggle(isOn: Binding(get: { chosen.count == Self.categories.count },
                                         set: { chosen = $0 ? Set(Self.categories) : [] })) {
                        Label("Everything", systemImage: "square.grid.2x2")
                    }
                    ForEach(Self.categories, id: \.self) { category in
                        Toggle(isOn: Binding(get: { chosen.contains(category) },
                                             set: { if $0 { chosen.insert(category) } else { chosen.remove(category) } })) {
                            Label {
                                Text(category.title)
                            } icon: {
                                Image(systemName: category.symbol).foregroundStyle(category.tint)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Send again")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEverything ? "Send everything" : "Send") {
                        if isEverything { startingOver = true } else { send() }
                    }
                    .disabled(chosen.isEmpty || model.isSyncing)
                }
            }
            .confirmationDialog("Send your whole Health history again?", isPresented: $startingOver,
                                titleVisibility: .visible) {
                Button("Send everything") {
                    model.sendEverythingAgain()
                    dismiss()
                }
            } message: {
                Text("Your Mac replaces what it already has, so nothing is doubled. With years of data this takes a while.")
            }
        }
    }

    private func send() {
        let period = (preset ?? .custom(from: from, to: to)).interval()
        model.resend(Set(chosen.flatMap(\.metrics)), in: period)
        dismiss()
    }
}
