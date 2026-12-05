import HealthPaneSync
import SwiftUI

struct SyncSection: View {
    let model: PhoneModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    // Not a `Label`: a list draws a label's icon large and in its own column.
                    HStack(spacing: 5) {
                        Image(systemName: state.symbol).imageScale(.small)
                            .modifier(Turning(active: model.isSyncing))
                        Text(state.status)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(state.tint)
                    // Keep the title to one line so long metric names shrink instead of changing card height.
                    Text(state.title)
                        .font(.title2.weight(.bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let detail = state.detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                if model.isSyncing, !model.isComparing { progressBar }
                button
                if model.lastSync != nil {
                    Divider()
                    ConnectionLine(model: model)
                }
            }
            .padding(.vertical, 6)
        }
    }

    private struct SyncState {
        var status: String, symbol: String, tint: Color
        var title: String
        var detail: String?
    }

    private var state: SyncState {
        if model.isSyncing {
            if model.isComparing {
                return SyncState(status: "Verifying", symbol: "arrow.triangle.2.circlepath", tint: .accentColor, title: "Your Mac is comparing",
                                 detail: "It checks each month against what it holds. The result shows under Verify.")
            }
            let progress = model.progress
            let status = model.isResending ? "Sending again" : model.isVerifying ? "Verifying" : "Syncing"
            let title = progress?.reading.map { "Reading \($0.title)" } ?? (progress != nil ? "Sending to your Mac" : "Getting ready")
            // iOS doesn't let apps read Health data while the iPhone is locked, hence "unlocked" in both.
            let detail = model.isContinuingInBackground ? "You can leave the app. Keep your iPhone unlocked."
                : model.isSendingWholeHistory ? "Sending your whole Health history. Keep HealthPane open and your iPhone unlocked." : nil
            return SyncState(status: status, symbol: "arrow.triangle.2.circlepath", tint: .accentColor, title: title, detail: detail)
        }
        if let problem = model.syncProblem {
            let paused = model.pausedSync != nil
            return SyncState(status: "Not everything was sent", symbol: "exclamationmark.triangle.fill", tint: .orange,
                             title: paused ? "Paused when your iPhone locked" : "The sync stopped",
                             detail: [paused ? "Keep your iPhone unlocked until it finishes." : problem, batchCounts].compactMap { $0 }.joined(separator: " "))
        }
        guard let lastSync = model.lastSync else {
            return SyncState(status: "Not synced yet", symbol: "circle.dashed", tint: .secondary, title: "Nothing sent yet", detail: nil)
        }
        let reach = model.devicesReach
        // "Synced" only when it reached every device; the relay holds it until each collects it.
        let symbol = reach.hasEverything ? "checkmark" : model.leftOnRelay ? "server.rack" : "clock"
        var detail: String
        if reach.hasEverything {
            // Show the timestamp of the latest synced sample, clamped to now in case a source wrote future-dated samples.
            detail = model.latestSent.map { "Health data up to \(min($0, Date()).dayAndTime)." } ?? "Nothing new to send."
        } else {
            detail = reach.text + "."
        }
        switch model.resend {
        case .sent(let batches)?: detail += batches == 1 ? " Sent again: 1 batch." : " Sent again: \(batches.formatted()) batches."
        case .failed(let problem)?: detail += " " + problem
        case nil: break
        }
        let when = lastSync.formatted(.relative(presentation: .named))
        return SyncState(status: reach.headline, symbol: symbol, tint: reach.hasEverything ? .green : .accentColor,
                         title: when.prefix(1).capitalized + when.dropFirst(), detail: detail)
    }

    /// The bar fills with kinds read, the one count with a known end; batches sent sit beside it.
    /// Batches waiting isn't shown while sending: it comes and goes with every batch.
    @ViewBuilder private var progressBar: some View {
        let progress = model.progress
        let snapshot = SyncSnapshot(progress, samplesRead: 0)
        let sent = progress?.sent ?? 0
        VStack(alignment: .leading, spacing: 6) {
            if snapshot.kindsLine != nil { FillBar(fraction: snapshot.fraction, tint: .accentColor, height: 8) }
            if snapshot.kindsLine != nil || sent > 0 { HStack {
                if let kinds = snapshot.kindsLine { Text(kinds) }
                Spacer()
                Text(sent == 1 ? "1 batch sent" : "\(sent.formatted()) batches sent")
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(sent)))
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .animation(reduceMotion ? nil : .snappy, value: progress) }
        }
    }

    @ViewBuilder private var button: some View {
        // Comparing can follow a plain sync too: back in the app after leaving it during a Verify.
        if model.isResending || model.isVerifying || model.isComparing {
            Button(role: .destructive) {
                model.stopSync()
            } label: {
                ButtonLabel("Stop", symbol: "stop.fill")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        } else if !model.isSyncing, model.pausedSync != nil {
            Button {
                model.carryOn()
            } label: {
                Text("Carry on").fontWeight(.semibold).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        } else {
            Button {
                model.syncNow()
            } label: {
                ButtonLabel(model.isSyncing ? "Syncing…" : "Sync now", symbol: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.white)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(model.isSyncing)
        }
    }

    private var batchCounts: String? {
        var parts: [String] = []
        if model.lastSent > 0 {
            parts.append((model.lastSent == 1 ? "1 batch sent" : "\(model.lastSent.formatted()) batches sent") + " before it stopped")
        }
        if model.waiting > 0 { parts.append("\(model.waiting.formatted()) waiting for \(model.devices.devices.count == 1 ? "your Mac" : "your devices")") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") + "."
    }
}

/// Full-width button label using an explicit `HStack` instead of `Label`, which inherits list icon tinting on bordered-prominent buttons.
private struct ButtonLabel: View {
    let title: String
    let symbol: String

    init(_ title: String, symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
            Text(title)
        }
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity)
    }
}

struct RouteSection: View {
    let address: String?
    let relayHost: String?

    var body: some View {
        Section {
            LabeledContent {
                Text("Same Wi-Fi")
            } label: {
                Label("Straight to your Mac", systemImage: "laptopcomputer")
            }
            if let address {
                LabeledContent {
                    Text(address)
                } label: {
                    Label("At its address", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .accessibilityHint("Used when your Mac isn't on the same Wi-Fi but can be reached there.")
            }
            if let relayHost {
                LabeledContent {
                    Text(relayHost)
                } label: {
                    Label("Through your relay", systemImage: "server.rack")
                }
                .accessibilityHint("Used when your Mac is out of reach.")
            }
        } header: {
            HStack {
                Text("Where your data goes")
                Spacer()
                // iOS decides the background timing, so no interval is promised.
                InfoButton("Encrypted on this iPhone, so only your Mac can read it. Your Mac's address, if it has one, is tried along with the same Wi-Fi. The relay is used only when your Mac is out of reach. HealthPane also sends in the background, when Health saves new data and from time to time; iOS decides when, so it can be hours apart. Opening HealthPane always sends straight away.")
            }
        }
    }
}

struct ConnectionLine: View {
    let model: PhoneModel

    var body: some View {
        let reach = model.devicesReach
        // What still waits matters more than who answered.
        let answer = reach.hasEverything ? model.answerLine : nil
        let reached = answer?.allAnswered ?? reach.hasEverything
        HStack(spacing: 8) {
            Image(systemName: "iphone")
            Group {
                if reached {
                    Capsule().fill(.tint).frame(width: 54, height: 2)
                } else {
                    DashedLine().stroke(.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 5])).frame(width: 54, height: 2)
                }
            }
            Image(systemName: "laptopcomputer")
            Text(answer?.text ?? reach.text)
                .foregroundStyle(reached ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .padding(.leading, 4)
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }
}

/// The Send again sheet is presented at the parent list level so row updates when a sync finishes cannot dismiss it.
struct VerifySection: View {
    let model: PhoneModel
    let sendAgain: () -> Void
    @State private var choosingPeriod = false

    var body: some View {
        Section {
            Button(action: sendAgain) {
                LabeledContent {
                    Text("A period or a category")
                } label: {
                    Label("Send again…", tile: "arrow.clockwise", .orange)
                }
            }
            .tint(.primary)
            // Until the whole history has gone once, the next sync sends it all anyway.
            .disabled(model.isSyncing || model.history == .pending)
            let status = model.verifyStatus
            let years = model.verifiedYears
            // Uses a confirmation dialog instead of a Menu so the multi-line row and year strip stay visible while choosing.
            Button {
                choosingPeriod = true
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Verify…")
                                Group {
                                    Text(status?.title ?? "Not checked yet")
                                        .foregroundStyle(status?.matched == false ? Color.orange : Color.secondary)
                                    if let detail = status?.detail { Text(detail).foregroundStyle(.secondary) }
                                }
                                .font(.footnote)
                                .multilineTextAlignment(.leading)
                            }
                        } icon: {
                            IconTile(status?.matched == false ? "exclamationmark.triangle.fill" : "checkmark.seal.fill",
                                     status?.matched == true ? .green : status?.matched == false ? .orange : .gray)
                        }
                        Spacer()
                        Disclosure()
                    }
                    if !years.isEmpty { YearStrip(years: years) }
                }
            }
            .tint(.primary)
            .disabled(model.isSyncing || model.history == .pending)
            .confirmationDialog("Verify", isPresented: $choosingPeriod, titleVisibility: .hidden) {
                Button("Last 30 days") { model.verify(.lastMonth) }
                Button("Last year") { model.verify(.lastYear) }
                Button("Everything") { model.verify(.allTime) }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

private struct YearStrip: View {
    let years: [(year: Int, matches: Bool?)]

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 3) {
                ForEach(years, id: \.year) { year in
                    Capsule().fill(year.matches == true ? Color.green : year.matches == false ? Color.orange : Color(.systemFill))
                }
            }
            .frame(height: 6)
            HStack {
                // `String`, so a year isn't written "2,018".
                Text(String(years[0].year))
                if years.count > 1 {
                    Spacer()
                    Text(String(years[years.count - 1].year))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var label: String {
        let span = years.count > 1 ? "\(years[0].year) to \(years[years.count - 1].year)" : String(years[0].year)
        let differing = years.filter { $0.matches == false }.map { String($0.year) }
        let unchecked = years.filter { $0.matches == nil }.count
        return "\(span)" + (unchecked == 0 ? ", every year checked" : ", \(unchecked) not checked yet")
            + (differing.isEmpty ? "" : ". Differs in \(differing.formatted(.list(type: .and)))")
    }
}

/// The sheet is shown by the list, for the same reason as Send again's.
struct CategoriesSection: View {
    let model: PhoneModel
    let showShares: () -> Void

    var body: some View {
        let shares = model.categoryShares.shares
        Section {
            if shares.isEmpty {
                NavigationLink {
                    SyncOverview(model: model)
                } label: {
                    Label("Data categories", systemImage: "square.grid.2x2")
                }
            } else {
                Button(action: showShares) { ShareSummary(shares: shares) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows each category's share of the samples")
            }
        }
    }
}

struct CategoryShares: View {
    let model: PhoneModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let (shares, device) = model.categoryShares
        NavigationStack {
            List {
                Section {
                    ShareBar(shares: shares)
                } footer: {
                    Text(device.map { "\(shares.reduce(0) { $0 + $1.samples }.formatted()) samples on \($0), in \(shares.count) categories. Share of samples, not of storage." }
                         ?? "Share of the samples sent, not of storage.")
                }
                Section {
                    ForEach(shares, id: \.category) { share in
                        LabeledContent {
                            Text(share.share < 0.001 ? "<0.1%" : share.share.formatted(.percent.precision(.fractionLength(share.share < 0.1 ? 1 : 0))))
                                .monospacedDigit()
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(share.category.title)
                                    Text("\(share.samples.formatted()) samples").font(.footnote).foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: share.category.symbol).foregroundStyle(share.category.tint)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Data categories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    NavigationLink("Sync details") { SyncOverview(model: model) }
                }
            }
        }
        .presentationDetents([.medium, .large])
        // Opaque grouped background prevents translucent sheet bleed-through at medium detent.
        .presentationBackground(Color(.systemGroupedBackground))
    }
}
