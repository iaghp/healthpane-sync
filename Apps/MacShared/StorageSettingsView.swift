import HealthPaneStore
import HealthPaneSync
import SwiftUI

struct StorageSettingsView: View {
    let model: MacModel
    @State private var usage: DiskUsage?
    @State private var shares: [CategoryShare]?
    @State private var since: Date?
    @State private var refreshed: ContinuousClock.Instant?
    @State private var counting: Task<Void, Never>?
    @State private var refreshAgain = false
    @State private var confirmingDelete = false
    /// The usage as Delete… was clicked: its earlier folders are what the dialogs offer and what goes.
    @State private var deleting = DiskUsage()
    @State private var trashFailed = false
    @State private var diagnosticsBytes: Int?

    var body: some View {
        Form {
            LocationSection(isDemo: model.isDemo, size: usage?.inFolder)
            Section {
                DiskUsageView(usage: usage)
                if let usage, usage.archived > 0 {
                    HStack(spacing: 6) {
                        Circle().fill(Color.purple.gradient).frame(width: 9, height: 9)
                        Text("Earlier data")
                        Text(usage.archived.formatted(.byteCount(style: .file))).foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                        Button("Delete…") {
                            deleting = usage
                            confirmingDelete = true
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text("Diagnostics")
                    if let diagnosticsBytes {
                        Text(Int64(diagnosticsBytes).formatted(.byteCount(style: .file))).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer()
                    Button("Export…") { model.exportDiagnostics() }
                }
                Text("HealthPane \(ProcessDiagnostics.appVersion)").font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
            VerifiedSection(model: model)
            // Before the categories, so a sync arriving shows without scrolling.
            ReceivedSection(log: model.batchLog, inboxNotice: model.inboxNotice)
            Section {
                if let shares {
                    if shares.isEmpty {
                        Text("Nothing stored yet").foregroundStyle(.secondary)
                    }
                    ForEach(shares, id: \.category) { CategoryRow(share: $0) }
                } else if model.database == nil && (model.problem != nil || !MacModel.location.isUsable) {
                    Text("Nothing to show until your data opens.").foregroundStyle(.secondary)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            } header: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Samples")
                    Spacer()
                    if let summary { Text(summary).foregroundStyle(.secondary).monospacedDigit() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.width, height: 640)
        .confirmationDialog("Move \(earlierSize) of earlier data to the Trash?", isPresented: $confirmingDelete) {
            Button("Move to Trash", role: .destructive) { deleteEarlierData(permanently: false) }
        } message: {
            Text("Copies from before an upgrade and data from a previous iPhone. The space comes back when you empty the Trash.")
        }
        .alert("Delete \(earlierSize) of earlier data for good?", isPresented: $trashFailed) {
            Button("Delete", role: .destructive) { deleteEarlierData(permanently: true) }
        } message: {
            Text("It couldn't be moved to the Trash. This can't be undone.")
        }
        // Only while this tab is on screen, and only when something was applied: no timer runs.
        .task(id: model.changes) { scheduleRefresh() }
        .onDisappear {
            counting?.cancel()
            counting = nil
        }
    }

    private func scheduleRefresh() {
        guard counting == nil else {
            refreshAgain = true
            return
        }
        counting = Task {
            repeat {
                refreshAgain = false
                if let refreshed { try? await Task.sleep(until: refreshed + .seconds(3), clock: .continuous) }
                guard !Task.isCancelled else { break }
                refreshed = .now
                await refresh()
            } while refreshAgain && !Task.isCancelled
            // Leaving the tab already cleared it, and coming back may have started another.
            if !Task.isCancelled { counting = nil }
        }
    }

    private var earlierSize: String {
        deleting.archived.formatted(.byteCount(style: .file))
    }

    private func deleteEarlierData(permanently: Bool) {
        guard !model.isDemo else {
            // Nothing on disk is the demo's.
            usage?.archived = 0
            return
        }
        let folders = deleting.earlierFolders
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try DiskUsage.removeEarlierData(folders, permanently: permanently)
                }.value
            } catch {
                // Offered once, after the Trash failed; a failed permanent deletion shows as the size staying.
                if !permanently { trashFailed = true }
            }
            refreshed = nil
            scheduleRefresh()
        }
    }

    private var summary: String? {
        let total = shares?.reduce(0) { $0 + $1.samples } ?? 0
        guard total > 0 else { return nil }
        guard let since else { return total.formatted() }
        return "\(total.formatted()) since \(since.formatted(.dateTime.month(.abbreviated).year()))"
    }

    private func refresh() async {
        if model.isDemo {
            // Made up, so trying the demo never reads the real app's folder. Set once, so deleting earlier data sticks.
            if usage == nil { usage = DemoState.diskUsage }
            diagnosticsBytes = model.diagnostics.size
        } else {
            // A data folder that can't be used isn't measured: it may be on a missing disk, or in the Trash.
            let folder = MacModel.location.isUsable ? MacModel.folder : nil, defaultFolder = MacModel.defaultFolder
            usage = await Task.detached(priority: .utility) { DiskUsage.measure(folder, alsoBeside: [defaultFolder]) }.value
            diagnosticsBytes = model.diagnostics.size
        }
        guard let database = model.database, let counts = try? await database.sampleCounts(), !Task.isCancelled else { return }
        shares = HealthCategory.shares(of: counts)
        since = try? await database.bounds()?.start
    }
}

/// Where the data folder is, what keeps it from other apps, and moving it. Says only what can be checked: the
/// database is plain SQLite, so nothing here calls it encrypted. Nor whether the disk is: macOS reports a FileVault
/// disk on Apple silicon as not encrypted (`volumeIsEncryptedKey`), and the sandbox can't ask FileVault.
private struct LocationSection: View {
    let isDemo: Bool
    let size: Int64?
    private enum Question: Equatable {
        case move(to: URL?)
        case startAgain
    }
    @State private var question: Question?
    @State private var refused: String?
    @State private var onStartupDisk = true
    private let location = MacModel.location
    private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "HealthPane"

    var body: some View {
        Section {
            LabeledContent {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([location.folder]) }
                    .disabled(isDemo || !location.isUsable)
            } label: {
                Label {
                    Text(location.isDefault ? "\(appName)'s own folder" : "A folder you chose")
                    Text(Self.shortened(location.folder.path)).lineLimit(1).truncationMode(.middle).help(location.folder.path)
                } icon: {
                    SettingsIcon(symbol: "folder.fill", color: .blue)
                }
            }
            if let problem = location.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if location.isUsable {
                // A sandboxed app's container is protected by macOS unless granted permission or Full Disk Access;
                // a user-chosen folder outside the container has no container isolation.
                if location.isDefault && DataLocation.isSandboxed {
                    Label("Other apps need your permission, or Full Disk Access, to read it", systemImage: "lock.fill")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Apps that can open this folder can read it", systemImage: "lock.open").foregroundStyle(.secondary)
                }
                if !onStartupDisk {
                    Label("It isn't on this Mac's startup disk, so FileVault doesn't cover it. Keep it on an encrypted disk.",
                          systemImage: "externaldrive").foregroundStyle(.secondary)
                }
            }
            HStack {
                if location.isUsable {
                    if !location.isDefault {
                        Button("Use \(appName)'s Folder…") { question = .move(to: nil) }
                    }
                    Spacer()
                    Button("Change…", action: choose)
                } else {
                    Button("Start Again in \(appName)'s Folder…") { question = .startAgain }
                    Spacer()
                    Button("Find It…", action: find)
                }
            }
            .disabled(isDemo)
        } header: {
            InfoHeader(title: "Where your data is",
                       info: "Everything this Mac received is kept here: the Health database, the batches as they arrived and how far receiving got. Batches arrive encrypted; the database is plain SQLite, so you and your own tools can read it. FileVault (System Settings › Privacy & Security) protects it on this Mac's startup disk. Your keys stay in this Mac's Keychain wherever the data is. iCloud Drive, the cloud folders macOS knows about, Desktop, Documents and network disks can't be chosen; a folder another app syncs can't be told apart, so keep it out of those yourself.")
        }
        .task {
            guard location.isUsable else { return }
            let folder = location.folder
            onStartupDisk = await Task.detached(priority: .utility) { DataLocation.isOnStartupDisk(folder) }.value
        }
        .alert("Can't use that folder", isPresented: Binding(get: { refused != nil }, set: { if !$0 { refused = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(refused ?? "")
        }
        .confirmationDialog(title, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } })) {
            switch question {
            case .move?: Button("Move and Quit") { answer() }
            case .startAgain?: Button("Start Again and Quit", role: .destructive) { answer() }
            case nil: EmptyView()
            }
        } message: {
            switch question {
            case .move?:
                Text("\(appName) quits now. When you open it again it moves \(size.map { $0.formatted(.byteCount(style: .file)) } ?? "your data") before it receives anything; onto another disk that can take a few minutes. Your iPhone keeps what it would send meanwhile. Your keys stay in this Mac's Keychain.")
            case .startAgain?:
                Text("\(appName) quits now, and opens with what is in its own folder, which may be nothing. The data in the folder that can't be found stays there. If this Mac then holds less than your iPhone sent, your iPhone may send your history again.")
            case nil:
                Text("")
            }
        }
    }

    private var title: String {
        switch question {
        case .move(to: let target?)?: "Move your Health data to \(Self.shortened(target.appendingPathComponent(location.folder.lastPathComponent).path))?"
        case .move(to: nil)?: "Move your Health data back to \(appName)'s own folder?"
        case .startAgain?: "Start again in \(appName)'s own folder?"
        case nil: ""
        }
    }

    private func choose() {
        guard let parent = pickFolder(message: "\(appName) keeps its data in a folder named \(location.folder.lastPathComponent) inside the folder you choose.") else { return }
        if let reason = DataLocation.refusal(for: parent, name: location.folder.lastPathComponent, current: location.folder, size: size ?? 0) {
            refused = reason
        } else if parent.standardizedFileURL == MacModel.defaultFolder.deletingLastPathComponent().standardizedFileURL {
            // Application Support itself is the app's own folder.
            question = .move(to: nil)
        } else {
            question = .move(to: parent)
        }
    }

    private func find() {
        let name = location.folder.lastPathComponent
        guard let parent = pickFolder(message: "Choose the folder that holds your \(name) folder.") else { return }
        if let reason = DataLocation.notTheData(in: parent, name: name) {
            refused = reason
            return
        }
        do {
            DataLocation.found((try DataLocation.bookmark(for: parent), parent.path), in: .standard)
        } catch {
            refused = "\(appName) couldn't keep access to that folder (\(error.localizedDescription))."
            return
        }
        NSApp.terminate(nil)
    }

    private func pickFolder(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func answer() {
        switch question {
        case .move(let target)?:
            do {
                UserDefaults.standard.set(try target.map(DataLocation.bookmark(for:)) ?? Data(), forKey: DataLocation.Key.moveTo)
            } catch {
                refused = "\(appName) couldn't keep access to that folder (\(error.localizedDescription))."
                return
            }
        case .startAgain?:
            DataLocation.startAgain(in: .standard)
        case nil:
            return
        }
        NSApp.terminate(nil)
    }

    static func shortened(_ path: String) -> String {
        guard let home = DataLocation.realHome else { return path }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// Months where the Mac holds extra samples are listed for manual review rather than auto-deleted,
/// since an iPhone still restoring from iCloud may temporarily lack valid history. Removed samples
/// remain recoverable for 30 days.
private struct VerifiedSection: View {
    let model: MacModel
    @State private var showingAll = false
    @State private var removing: HealthDatabase.Extras?
    @State private var deleting: HealthDatabase.Removal?

    var body: some View {
        Section {
            if let verification = model.verification, verification.checkedKinds > 0 {
                HStack(spacing: 6) {
                    Image(systemName: verification.differences.isEmpty ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(verification.differences.isEmpty ? .green : .orange)
                    Text(verification.headline)
                    Spacer()
                    if let checked = verification.lastChecked {
                        Text(checked, format: .relative(presentation: .named)).foregroundStyle(.secondary)
                    }
                }
                let shown = showingAll ? verification.differences : Array(verification.differences.prefix(6))
                ForEach(Array(shown.enumerated()), id: \.offset) { _, difference in
                    DifferenceRow(difference: difference) { Task { removing = await model.extras(difference) } }
                }
                if verification.differences.count > 6 {
                    Button(showingAll ? "Fewer" : "\(verification.differences.count - 6) more") { showingAll.toggle() }
                        .buttonStyle(.link)
                }
                ForEach(verification.removed, id: \.self) { removal in
                    RemovalRow(removal: removal) {
                        Task { await model.restore(removal) }
                    } deleteForGood: {
                        deleting = removal
                    }
                }
            } else {
                Text("Not checked yet. Verify from Sync on your iPhone.").foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("Verified")
                InfoButton("Your iPhone sends a summary of each month of each kind of data, and this Mac compares it with what it holds. A month that differs is sent again. Samples this Mac has that Health doesn't are only listed, never removed by themselves: you decide.")
            }
        }
        .confirmationDialog(removing.map(Self.removeTitle) ?? "", isPresented: isPresented($removing), presenting: removing) { extras in
            Button("Remove from Mac", role: .destructive) { Task { await model.removeExtras(extras) } }
        } message: { _ in
            Text("Health on your iPhone doesn't have them. If your iPhone is still restoring from iCloud, wait until it has finished and verify again. You can put them back from here for 30 days.")
        }
        .confirmationDialog(deleting.map(Self.deleteTitle) ?? "", isPresented: isPresented($deleting), presenting: deleting) { removal in
            Button("Delete for Good", role: .destructive) { Task { await model.deleteForGood(removal) } }
        } message: { _ in
            Text("They can't be put back.")
        }
    }

    private func isPresented<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private static func removeTitle(_ extras: HealthDatabase.Extras) -> String {
        "Remove \(samples(extras.ids.count)) of \(extras.metric.title), \(month(extras.period.start)), from this Mac?"
    }

    private static func deleteTitle(_ removal: HealthDatabase.Removal) -> String {
        "Delete the \(samples(removal.count)) of \(removal.metric.title) removed from \(month(removal.period.start)) for good?"
    }

    static func samples(_ count: Int) -> String { count == 1 ? "1 sample" : "\(count.formatted()) samples" }

    /// Months are UTC, as Verify checks them.
    nonisolated static func month(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(timeZone: .gmt).month(.abbreviated).year())
    }
}

extension HealthDatabase.Verification {
    /// "Verified 191 kinds · Jan 2022 – Oct 2026", or "Verified 189 of 191 kinds · …".
    var headline: String {
        let kinds = verifiedKinds == checkedKinds ? "\(checkedKinds) kinds" : "\(verifiedKinds) of \(checkedKinds) kinds"
        guard let span else { return "Verified \(kinds)" }
        return "Verified \(kinds) · \(VerifiedSection.month(span.start)) – \(VerifiedSection.month(span.end.addingTimeInterval(-1)))"
    }
}

private struct DifferenceRow: View {
    let difference: HealthDatabase.Verification.Difference
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(difference.metric.title)
                Text(VerifiedSection.month(difference.period.start)).foregroundStyle(.secondary)
                Spacer()
                if difference.extras > 0 {
                    Text("Mac has more").foregroundStyle(.orange)
                    Button("Remove from Mac…", action: remove)
                } else {
                    Text(difference.phoneCount == difference.macCount ? "Values differ"
                         : "iPhone \(difference.phoneCount.formatted()) · Mac \(difference.macCount.formatted())")
                        .foregroundStyle(.secondary).monospacedDigit()
                    Text(difference.givenUp ? "Not repaired" : "Repairing")
                        .foregroundStyle(difference.givenUp ? .orange : .secondary)
                }
            }
            .lineLimit(1)
            if difference.extras > 0 {
                Text("Your Mac has \(VerifiedSection.samples(difference.extras)) Health doesn't. This can happen while an iPhone is still restoring from iCloud.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct RemovalRow: View {
    let removal: HealthDatabase.Removal
    let restore: () -> Void
    let deleteForGood: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(removal.metric.title)
                Text(VerifiedSection.month(removal.period.start)).foregroundStyle(.secondary)
                Spacer()
                Text("Removed \(VerifiedSection.samples(removal.count))").foregroundStyle(.secondary).monospacedDigit()
                Button("Undo", action: restore)
                Button("Delete for Good…", action: deleteForGood)
            }
            .lineLimit(1)
            Text("Kept on this Mac until \(removal.removed.addingTimeInterval(HealthDatabase.removalKept).formatted(date: .abbreviated, time: .omitted)), then deleted for good.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct DiskUsageView: View {
    let usage: DiskUsage?

    private var parts: [(name: String, bytes: Int64, color: Color)] {
        guard let usage else { return [] }
        return [("Health database", usage.database, .pink),
                ("Received batches", usage.envelopes, .blue),
                ("Other", usage.other, .gray),
                ("Earlier data", usage.archived, .purple)].filter { $0.name != "Earlier data" || $0.bytes > 0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("HealthPane").font(.headline)
                Spacer()
                if let usage {
                    Text(usage.total.formatted(.byteCount(style: .file)))
                        .font(.system(.title2, design: .rounded, weight: .semibold))
                        .monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            bar
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                // Earlier data has a row of its own, with its Delete button.
                ForEach(parts.filter { $0.name != "Earlier data" }, id: \.name) { part in
                    HStack(spacing: 6) {
                        Circle().fill(part.color.gradient).frame(width: 9, height: 9)
                        Text(part.name)
                        Text(part.bytes.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.callout)
            .monospacedDigit()
        }
        .padding(.vertical, 4)
    }

    private var bar: some View {
        GeometryReader { proxy in
            let total = max(usage?.total ?? 0, 1)
            let shown = parts.filter { $0.bytes > 0 }
            // Each part gets a 3-point sliver plus its share of the rest, so a tiny part still shows
            // and the parts never add up to more than the bar.
            let free = proxy.size.width - CGFloat(shown.count) * 5
            HStack(spacing: 2) {
                ForEach(shown, id: \.name) { part in
                    Rectangle()
                        .fill(part.color.gradient)
                        .frame(width: 3 + max(0, free) * CGFloat(part.bytes) / CGFloat(total))
                }
                Spacer(minLength: 0)
            }
            .background(.quaternary)
            .clipShape(.rect(cornerRadius: 5, style: .continuous))
        }
        .frame(height: 22)
        .accessibilityHidden(true)
    }
}

struct CategoryRow: View {
    let share: CategoryShare

    var body: some View {
        LabeledContent {
            HStack(spacing: 12) {
                Text(share.samples, format: .number).monospacedDigit()
                // Drawn manually because ProgressView turns gray when the window is inactive.
                Capsule()
                    .fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(share.category.tint.gradient)
                            .frame(width: max(4, 70 * share.share))
                    }
                    .frame(width: 70, height: 6)
                Text(percent)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 38, alignment: .trailing)
            }
        } label: {
            Label { Text(share.category.title) } icon: { SettingsIcon(symbol: share.category.symbol, color: share.category.tint) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(share.category.title): \(share.samples.formatted()) samples, \(percent)")
    }

    /// "<1%" rather than a "0%" for a category that has data.
    private var percent: String {
        share.share < 0.005 ? "<1%" : share.share.formatted(.percent.precision(.fractionLength(0)))
    }
}

struct ReceivedSection: View {
    let log: BatchLog
    let inboxNotice: String?
    private static let shown = 6

    var body: some View {
        Section {
            HStack(spacing: 24) {
                total("Wi-Fi", symbol: "wifi", batches: log.wifiBatches,
                      detail: log.wifiBytes > 0 ? Int64(log.wifiBytes).formatted(.byteCount(style: .file)) : nil)
                total("Relay", symbol: "server.rack", batches: log.relayBatches, detail: nil)
                Spacer()
            }
            if let inboxNotice {
                Label(inboxNotice, systemImage: "tray.full").foregroundStyle(.orange)
            }
            if log.entries.isEmpty {
                Text("Nothing received since HealthPane opened").foregroundStyle(.secondary)
            }
            ForEach(log.entries.prefix(Self.shown)) { BatchRow(entry: $0) }
            if log.entries.count > Self.shown {
                DisclosureGroup("\(log.entries.count - Self.shown) earlier") {
                    ForEach(log.entries.dropFirst(Self.shown)) { BatchRow(entry: $0) }
                }
            }
        } header: {
            InfoHeader(title: "Received this session",
                       info: "Batches arrive encrypted, straight over Wi-Fi or collected from your relay. Applied means this Mac has opened it and added what it holds. Received batches are removed from the envelopes folder once applied.")
        }
    }

    private func total(_ title: String, symbol: String, batches: Int, detail: String?) -> some View {
        HStack(spacing: 10) {
            SettingsIcon(symbol: symbol, color: symbol == "wifi" ? .blue : .indigo)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(batches, format: .number) \(batches == 1 ? "batch" : "batches")")
                    .font(.headline)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(batches)))
                Text(detail.map { "\(title) · \($0)" } ?? title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct BatchRow: View {
    let entry: BatchLog.Entry

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.route == .wifi ? "wifi" : "server.rack")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(entry.date, format: .dateTime.hour().minute().second())
                .monospacedDigit()
            Spacer()
            Text(size).foregroundStyle(.secondary).monospacedDigit()
            Image(systemName: entry.applied ? "checkmark.circle.fill" : "clock")
                .foregroundStyle(entry.applied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .help(entry.applied ? "Applied" : "Waiting to be applied")
                .frame(width: 18)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(entry.route == .wifi ? "Wi-Fi" : "Relay"), \(entry.date.formatted(date: .omitted, time: .standard)), \(size), \(entry.applied ? "applied" : "waiting")")
    }

    /// The direct link's batches have a size; a relay collection is told in batches.
    private var size: String {
        if let bytes = entry.bytes { return Int64(bytes).formatted(.byteCount(style: .file)) }
        return entry.batches == 1 ? "1 batch" : "\(entry.batches.formatted()) batches"
    }
}
