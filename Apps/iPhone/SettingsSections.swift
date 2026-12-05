import HealthKit
import HealthKitUI
import HealthPaneSync
import SwiftUI

// MARK: - Data

/// The date's sheet is shown by the list, not this section: a sheet on a section belongs to one of its rows.
struct DataSection: View {
    let model: PhoneModel
    let chooseDate: () -> Void

    var body: some View {
        Section("Data") {
            Button(action: chooseDate) {
                LabeledContent {
                    HStack(spacing: 6) {
                        if let from = model.readFilter.from ?? model.earliestSent {
                            Text(from, format: .dateTime.month(.wide).year())
                        } else {
                            Text("Everything")
                        }
                        // It opens a sheet: without the chevron nothing says the date can be changed.
                        Disclosure()
                    }
                } label: {
                    Label("Data back to", tile: "clock.arrow.circlepath", .red)
                }
            }
            .tint(.primary)
            NavigationLink {
                SourcesPage(model: model)
            } label: {
                let off = model.sources.filter { !model.isSending($0.id) }.count
                LabeledContent {
                    Text(off == 0 ? "All" : "\(off) off")
                } label: {
                    Label("Sources", tile: "applewatch", .green)
                }
            }
        }
    }
}

struct DataBackToSheet: View {
    private enum Choice: Hashable { case everything, lastYear, lastFiveYears, date }

    let model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var choice: Choice
    @State private var date: Date

    init(model: PhoneModel) {
        self.model = model
        let from = model.readFilter.from
        _choice = State(initialValue: from == nil ? .everything : .date)
        _date = State(initialValue: from ?? Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date())
    }

    /// The date the choice stands for: the start of its day, so a whole day is in or out.
    private var from: Date? {
        let calendar = Calendar.current
        let day: Date? = switch choice {
        case .everything: nil
        case .lastYear: calendar.date(byAdding: .year, value: -1, to: Date())
        case .lastFiveYears: calendar.date(byAdding: .year, value: -5, to: Date())
        case .date: date
        }
        return day.map(calendar.startOfDay)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Data back to", selection: $choice.animation()) {
                        Text("Everything").tag(Choice.everything)
                        Text("Last year").tag(Choice.lastYear)
                        Text("Last 5 years").tag(Choice.lastFiveYears)
                        Text("Pick a date").tag(Choice.date)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    if choice == .date {
                        DatePicker("From", selection: $date, in: ...Date(), displayedComponents: .date)
                            .datePickerStyle(.graphical)
                    }
                } footer: {
                    if let from {
                        Text("From now on HealthPane reads data from \(from, format: .dateTime.day().month(.wide).year()) on. Older data it has already read still goes to your devices, and what's on them stays.")
                    } else {
                        Text("HealthPane sends everything in Health, however old.")
                    }
                }
            }
            .navigationTitle("Data back to")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.setDataFrom(from)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        // Opaque grouped background prevents translucent sheet bleed-through at medium detent.
        .presentationBackground(Color(.systemGroupedBackground))
    }
}

struct SourcesPage: View {
    let model: PhoneModel
    @State private var showingSmall = false

    var body: some View {
        let sources = model.sources
        // A thousandth of everything, and at least a hundred samples, is a source worth a row of its own.
        let floor = max(100, sources.reduce(0) { $0 + $1.samples } / 1_000)
        let main = sources.filter { $0.samples >= floor || !model.isSending($0.id) }
        let small = sources.filter { $0.samples < floor && model.isSending($0.id) }
        List {
            if !sources.isEmpty {
                Section {
                    ForEach(main, id: \.id) { row($0) }
                } header: {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("Apple Health keeps data from every device and app that writes to it. Choose which ones reach your Mac.")
                            .font(.subheadline)
                            .textCase(nil)
                        Text("Sending")
                    }
                } footer: {
                    Text("Turning one off stops HealthPane reading new data from it. What it has already read still goes to your devices, and what's on them stays.")
                }
                if !small.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $showingSmall) {
                            ForEach(small, id: \.id) { row($0) }
                        } label: {
                            Label {
                                Text("^[\(small.count) more](inflect: true) with little data")
                            } icon: {
                                IconTile.neutral("ellipsis")
                            }
                        }
                    }
                }
                Section("New sources") {
                    Toggle("Send new sources automatically",
                           isOn: Binding(get: { model.sendsNewSources },
                                         set: { model.setSendsNewSources($0, listed: sources.map(\.id)) }))
                }
            }
        }
        .overlay {
            if sources.isEmpty {
                ContentUnavailableView("No sources yet", systemImage: "applewatch",
                                       description: Text("They are listed here after a sync with your Mac."))
            }
        }
        .navigationTitle("Sources")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadSourceNames() }
    }

    private func row(_ source: (id: String, name: String, samples: Int)) -> some View {
        Toggle(isOn: Binding(get: { model.isSending(source.id) }, set: { model.setSending($0, from: source.id) })) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.name)
                    if source.samples > 0 {
                        Text("^[\(source.samples) sample](inflect: true)").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } icon: {
                IconTile.neutral(Self.symbol(for: source))
            }
        }
    }

    private static func symbol(for source: (id: String, name: String, samples: Int)) -> String {
        if source.name.localizedCaseInsensitiveContains("watch") { return "applewatch" }
        if source.name.localizedCaseInsensitiveContains("iphone") || source.id.hasPrefix("com.apple.health.") { return "iphone" }
        if source.id.caseInsensitiveCompare("com.apple.Health") == .orderedSame { return "heart.fill" }
        return "app.fill"
    }
}

// MARK: - Apple Health

struct HealthAccessSection: View {
    let model: PhoneModel
    /// Goes up with each tap: SwiftUI's Health request shows iOS's sheet when it changes.
    @State private var askingMedications = 0
    @State private var asked = Date.distantPast
    @State private var listNotShown = false

    var body: some View {
        Section("Apple Health") {
            NavigationLink {
                DataAccessPage(model: model)
            } label: {
                Label("Data access", tile: "heart.fill", .pink)
            }
            if HealthKitSource.supportsMedications {
                Button {
                    if PhoneModel.isDemo { model.medicationsChosen() }
                    asked = Date()
                    askingMedications += 1
                } label: {
                    LabeledContent {
                        HStack(spacing: 6) {
                            Text(model.medicationsRequested ? "Add or change" : "Choose")
                            Disclosure()
                        }
                    } label: {
                        Label("Medications", tile: HealthCategory.medications.symbol, .teal)
                    }
                }
                .tint(.primary)
                .modifier(MedicationsRequest(model: model, trigger: askingMedications) {
                    // HealthKit does not report whether the medication picker actually presented; an immediate return
                    // indicates no unprompted medications remain, so guide the user to the Health app.
                    if Date().timeIntervalSince(asked) < 1 { listNotShown = true }
                })
                .alert("Health has no new medications to ask about", isPresented: $listNotShown) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("To change which medications HealthPane can read, open Health, tap your picture, then Apps › HealthPane.")
                }
            }
        }
    }
}

/// SwiftUI's `healthDataAccessRequest`, which shows the per-medication sheet properly from inside a tab.
private struct MedicationsRequest: ViewModifier {
    let model: PhoneModel
    let trigger: Int
    let done: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !PhoneModel.isDemo {
            content.healthDataAccessRequest(store: model.healthStore, objectType: HKObjectType.userAnnotatedMedicationType(),
                                            predicate: nil, trigger: trigger) { _ in
                Task { @MainActor in
                    done()
                    model.medicationsChosen()
                }
            }
        } else {
            content
        }
    }
}

/// iOS never tells an app which kinds it may read, and shows its sheet only for kinds it hasn't asked about yet. The
/// one sign of a kind turned off: a device holds samples of it, and Health now shows HealthPane none at all.
struct DataAccessPage: View {
    let model: PhoneModel
    @Environment(\.openURL) private var openURL
    @State private var hidden: [HealthMetric]?
    @State private var hasQuestions: Bool?

    var body: some View {
        List {
            Section {
                if hasQuestions == true {
                    Button("Ask Health Again") {
                        Task {
                            _ = await model.askAgainForHealthAccess()
                            hasQuestions = await model.healthHasQuestions()
                        }
                    }
                } else {
                    Button("Open Health") {
                        if let health = URL(string: "x-apple-health://") { openURL(health) }
                    }
                }
            } footer: {
                Text(hasQuestions == true ? "Health has kinds of data it hasn't asked you about yet."
                     : "iOS asks about each kind of data once, so HealthPane can't ask again. To turn a kind on or off, open Health, tap your picture, then Apps › HealthPane.")
            }
            Section {
                if let hidden {
                    if hidden.isEmpty {
                        Label("Health shows every kind your Mac has", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary, .green)
                    } else {
                        ForEach(hidden, id: \.self) { metric in
                            Label {
                                Text(metric.title)
                            } icon: {
                                Image(systemName: metric.category.symbol).foregroundStyle(metric.category.tint)
                            }
                        }
                    }
                } else {
                    Label { Text("Checking…") } icon: { ProgressView() }
                }
            } header: {
                if hidden?.isEmpty == false { Text("Looks turned off") }
            } footer: {
                if hidden?.isEmpty == false {
                    Text("Health shows HealthPane nothing of these, though your Mac has some: their access is off, or the data was deleted in Health. Nothing new of them is sent until they are turned on again.")
                }
            }
        }
        .navigationTitle("Data access")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            hasQuestions = await model.healthHasQuestions()
            hidden = await model.kindsHealthHides()
        }
    }
}

// MARK: - Relay

struct RelaySection: View {
    let model: PhoneModel

    var body: some View {
        Section {
            if let host = model.devices.relayURL?.host() {
                LabeledContent {
                    Text(host)
                } label: {
                    Label("Address", tile: "server.rack", .indigo)
                }
                LabeledContent {
                    if let used = model.relayLastUsed {
                        Text(used, format: .relative(presentation: .named))
                    } else {
                        Text("Not yet")
                    }
                } label: {
                    Label("Last used", tile: "clock.fill", .gray)
                }
            } else {
                LabeledContent {
                    Text("Not set up")
                } label: {
                    Label("Your relay", tile: "server.rack", .indigo)
                }
            }
        } header: {
            HStack {
                Text("Relay")
                Spacer()
                InfoButton(model.devices.relayURL == nil
                    ? "A relay is a server of your own that carries sealed batches when a device is out of reach. It can't open them. Set one in HealthPane on your Mac, in Settings › Relay, then pair that Mac again."
                    : "Your relay carries sealed batches when a device is out of reach, and holds them until each device has collected them. It can't open them.")
            }
        }
    }
}

// MARK: - Wake-ups

struct WakeSection: View {
    let model: PhoneModel

    var body: some View {
        Section {
            ForEach(WakePath.allCases, id: \.self) { path in
                let last = model.wakeLog.latest(path)
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(path == .iCloud ? "Through iCloud" : "Through your relay")
                            Spacer()
                            if let last {
                                Text(last.received, format: .relative(presentation: .named)).foregroundStyle(.secondary)
                            } else if model.wakeSetup[path] == nil || model.wakeSetup[path] == "Ready" {
                                Text("Not yet").foregroundStyle(.secondary)
                            }
                        }
                        if let setup = model.wakeSetup[path] {
                            Text(setup).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    IconTile(path.symbol, path.tint)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(path.title): last woke this iPhone \(last.map { $0.received.formatted(.relative(presentation: .named)) } ?? "never"). \(model.wakeSetup[path] ?? "")")
            }
            if !model.wakeLog.entries.isEmpty {
                NavigationLink {
                    RecentWakeUps(entries: model.wakeLog.entries)
                } label: {
                    LabeledContent {
                        Text(model.wakeLog.entries.count.formatted())
                    } label: {
                        Label("Recent wake-ups", tile: "bell.fill", .orange)
                    }
                }
            }
        } header: {
            HStack {
                Text("Wake-ups")
                Spacer()
                InfoButton("When HealthPane comes to the front on your Mac, it wakes this iPhone to sync, through iCloud and through your relay. iOS rations these silent wake-ups, may hold them in Low Power Mode, and drops them after you swipe HealthPane away in the app switcher.")
            }
        }
    }
}

extension WakePath {
    var symbol: String {
        switch self {
        case .iCloud: "icloud.fill"
        case .relay: "server.rack"
        }
    }

    var tint: Color {
        switch self {
        case .iCloud: .blue
        case .relay: .indigo
        }
    }

    var short: String {
        switch self {
        case .iCloud: "iCloud"
        case .relay: "Relay"
        }
    }
}

extension WakeLog.Entry {
    var finished: Bool { outcome == .synced || outcome == .sentToRelay }

    var delayText: String {
        guard let latency else { return "Delay unknown" }
        return "Arrived after \(Duration.seconds(latency).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))"
    }

    var outcomeText: String {
        switch outcome {
        case .synced?: "Synced"
        case .sentToRelay?: "Sent to your relay"
        case .unfinished?: "Sync didn't finish"
        case nil: "Syncing, or stopped by iOS"
        }
    }

    var searchText: String {
        [path.short, received.formatted(date: .complete, time: .shortened),
         received.formatted(.relative(presentation: .named)), delayText, outcomeText].joined(separator: " ")
    }
}

private struct WakeRow: View {
    let entry: WakeLog.Entry

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.received, format: .dateTime.hour().minute())
                    Spacer()
                    Text(entry.outcomeText).foregroundStyle(entry.finished ? Color.secondary : Color.orange)
                }
                Text("\(entry.path.short) · \(entry.delayText)").font(.footnote).foregroundStyle(.secondary)
            }
        } icon: {
            IconTile(entry.path.symbol, entry.path.tint)
        }
        .accessibilityElement(children: .combine)
    }
}

struct RecentWakeUps: View {
    let entries: [WakeLog.Entry]
    @State private var search = ""
    @State private var path: WakePath?
    @State private var unfinishedOnly = false

    private static func name(of day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    private var shown: [WakeLog.Entry] {
        entries.filter { entry in
            (path == nil || entry.path == path) && (!unfinishedOnly || !entry.finished)
                && (search.isEmpty || entry.searchText.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        let shown = shown
        let days = Dictionary(grouping: shown) { Calendar.current.startOfDay(for: $0.received) }
        List {
            // Placed inside the list rather than a safe-area inset so the searchable navigation bar collapses cleanly on scroll.
            Section {
                Picker("Way", selection: $path) {
                    Text("All").tag(WakePath?.none)
                    ForEach(WakePath.allCases, id: \.self) { Text($0.short).tag(WakePath?.some($0)) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            .listSectionSpacing(0)
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Section {
                    ForEach(days[day]!.sorted { $0.received > $1.received }) { WakeRow(entry: $0) }
                } header: {
                    Text(Self.name(of: day))
                }
            }
        }
        .overlay {
            if shown.isEmpty {
                if search.isEmpty {
                    ContentUnavailableView("No wake-ups", systemImage: "bell.slash", description: Text("None match these filters."))
                } else {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .searchable(text: $search, prompt: "Day, time or result")
        .navigationTitle("Recent wake-ups")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Toggle("Only ones that didn't finish", isOn: $unfinishedOnly)
                } label: {
                    Label("Filter", systemImage: unfinishedOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
            }
        }
    }
}

// MARK: - Diagnostics

/// A dialog, then the share sheet: the time window must be chosen before the file is written.
struct DiagnosticsSection: View {
    let model: PhoneModel
    @State private var choosing = false
    @State private var exported: ExportedFile?
    @State private var problem: String?

    var body: some View {
        Section {
            Button {
                choosing = true
            } label: {
                Label("Export diagnostics", tile: "stethoscope", .cyan)
            }
            .tint(.primary)
            .confirmationDialog("Export diagnostics", isPresented: $choosing, titleVisibility: .visible) {
                Button("Last 24 hours") { export(days: 1) }
                Button("Last 7 days") { export(days: 7) }
                Button("Last 30 days") { export(days: 30) }
                Button("Everything") { export(days: nil) }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $exported) { ShareSheet(file: $0.url) }
            .alert("Couldn't export the diagnostics", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
        } footer: {
            Text("HealthPane \(ProcessDiagnostics.appVersion)")
        }
    }

    private func export(days: Double?) {
        Task {
            do {
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent(DiagnosticsLog.exportName(device: "iPhone"))
                try model.diagnostics.export(to: copy, since: days.map { Date().addingTimeInterval(-$0 * 86_400) })
                exported = ExportedFile(url: copy)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private struct ExportedFile: Identifiable {
        let id = UUID()
        let url: URL
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let file: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [file], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
