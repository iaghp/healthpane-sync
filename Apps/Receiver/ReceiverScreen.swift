import HealthPaneStore
import HealthPaneSync
import SwiftUI

struct ReceiverScreen: View {
    let model: MacModel
    @State private var stored: Stored?
    @State private var counted: ContinuousClock.Instant?
    @State private var countFailed = false

    var body: some View {
        Group {
            if let pairing = model.pairing {
                PairingView(link: pairing.invitation.link, canCancel: model.isPaired,
                            renew: { model.showPairingCode() }, cancel: { model.cancelPairing() })
            } else {
                Form {
                    StatusSection(model: model, dataUpTo: stored?.upTo)
                    // When no database is open, StatusSection surfaces the error; otherwise display it inline.
                    if let problem = model.problem, model.database != nil {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    let unopened = model.database == nil && model.problem != nil
                    CategoriesSection(stored: stored, failed: countFailed, unopened: unopened)
                    VerifiedSummary(verification: model.verification)
                    ReceivedSection(log: model.batchLog, inboxNotice: model.inboxNotice)
                    DatabaseSection(bytes: stored?.bytes, isDemo: model.isDemo, isOpen: model.database != nil)
                }
                .formStyle(.grouped)
                .toolbar {
                    Button("Pair iPhone…", systemImage: "qrcode") { model.showPairingCode() }
                        .disabled(!model.canPair)
                        .help("Show a pairing code for an iPhone")
                    SettingsLink { Label("Settings", systemImage: "gearshape") }
                        .help("Devices, the relay and storage")
                }
                .task(id: [model.changes, model.database == nil ? 0 : 1]) { await count() }
            }
        }
        .frame(width: SettingsView.width)
        .frame(minHeight: 560)
    }

    /// Recounts stored samples on change, throttled to once every 10 seconds to avoid scanning the full
    /// database while an active sync is writing batches.
    private func count() async {
        guard let database = model.database else {
            stored = nil
            counted = nil
            countFailed = false
            return
        }
        if let counted { try? await Task.sleep(until: counted + .seconds(10), clock: .continuous) }
        guard !Task.isCancelled else { return }
        counted = .now
        do {
            let counts = try await database.sampleCounts()
            let bounds = try await database.bounds()
            // Task cancellation doesn't abort an in-flight SQLite query, so discard results from a replaced database.
            guard !Task.isCancelled else { return }
            stored = Stored(shares: HealthCategory.shares(of: counts), since: bounds?.start, upTo: bounds?.end,
                            bytes: model.databaseBytes())
            countFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            model.diagnostics.write(.failure(error, in: "count"))
            countFailed = true
        }
    }
}

private struct Stored {
    var shares: [CategoryShare]
    var since: Date?
    var upTo: Date?
    var bytes: Int?

    var samples: Int { shares.reduce(0) { $0 + $1.samples } }
}

private struct StatusSection: View {
    let model: MacModel
    let dataUpTo: Date?

    var body: some View {
        Section {
            // Refresh periodically so the "Receiving" state expires and relative timestamps stay current.
            TimelineView(.periodic(from: .now, by: ReceiverStatus.receivingWindow)) { timeline in
                // Re-renders between timeline ticks carry the previous tick date, so clamp against `.now` to avoid future timestamps.
                let status = ReceiverStatus(facts, now: max(timeline.date, .now))
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: status.symbol).imageScale(.small)
                                .modifier(Turning(active: status.isTurning))
                            Text(status.label)
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(color(status.tone))
                        Text(status.title)
                            .font(.title2.weight(.bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                        if let detail = status.detail {
                            Text(detail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    Divider()
                    ReachLine(model: model)
                }
                .padding(.vertical, 6)
            }
        }
    }

    private var facts: ReceiverStatus.Facts {
        ReceiverStatus.Facts(
            problem: model.problem,
            isOpening: model.database == nil,
            isPaired: model.isPaired,
            removedByPhone: model.removedByPhone,
            copying: model.needsHistory ? model.copyingText : nil,
            copyingIsStuck: model.seedProblem != nil,
            lastReceived: model.lastReceived,
            dataUpTo: dataUpTo
        )
    }

    private func color(_ tone: ReceiverStatus.Tone) -> Color {
        switch tone {
        case .good: .green
        case .active: .accentColor
        case .idle: .secondary
        case .warning: .orange
        }
    }
}

private struct ReachLine: View {
    let model: MacModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "iphone")
            Group {
                if model.listening || model.isDemo {
                    Capsule().fill(.tint).frame(width: 54, height: 2)
                } else {
                    DashedLine().stroke(.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 5]))
                        .frame(width: 54, height: 2)
                }
            }
            Image(systemName: "laptopcomputer")
            Group {
                if model.isDemo {
                    Text("Showing demo data").foregroundStyle(.secondary)
                } else {
                    Text(model.listening ? "Listening on Wi-Fi" : "Not reachable on Wi-Fi")
                        .foregroundStyle(model.listening ? AnyShapeStyle(.tint) : AnyShapeStyle(.orange))
                    if model.relayURL != nil {
                        Text("·").foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(model.relayConnected ? "Relay connected" : "Relay unreachable")
                            .foregroundStyle(model.relayConnected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                            .help(model.relayProblem ?? "")
                    }
                }
            }
            .lineLimit(1)
            .padding(.leading, 4)
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }
}

private struct CategoriesSection: View {
    let stored: Stored?
    let failed: Bool
    let unopened: Bool
    @State private var showingAll = false

    var body: some View {
        Section {
            if let stored, !stored.shares.isEmpty {
                Button {
                    showingAll.toggle()
                } label: {
                    ShareSummary(shares: stored.shares, isOpen: showingAll)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Data categories, \(stored.samples.formatted()) samples")
                .accessibilityHint(showingAll ? "Hides the list of categories" : "Shows every category with its samples")
                if showingAll {
                    ForEach(stored.shares, id: \.category) { CategoryRow(share: $0) }
                }
            } else if stored != nil {
                Text("Nothing stored yet").foregroundStyle(.secondary)
            } else if unopened {
                Text("Nothing to show until your data opens.").foregroundStyle(.secondary)
            } else if failed {
                Label("Couldn't count what is stored. The diagnostics log says why.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        } footer: {
            if let since = stored?.since {
                Text("Back to \(since, format: .dateTime.month(.wide).year()). Share of samples, not of storage.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct VerifiedSummary: View {
    let verification: HealthDatabase.Verification?

    var body: some View {
        Section {
            if let verification, verification.checkedKinds > 0 {
                let matches = verification.differences.isEmpty
                LabeledContent {
                    if let checked = verification.lastChecked {
                        Text(checked, format: .relative(presentation: .named))
                    }
                } label: {
                    Label {
                        Text(verification.headline)
                        if !matches {
                            Text(verification.differences.count == 1 ? "1 month differs from Health. See Settings › Storage."
                                 : "\(verification.differences.count) months differ from Health. See Settings › Storage.")
                                .foregroundStyle(.orange)
                        }
                    } icon: {
                        SettingsIcon(symbol: matches ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                                     color: matches ? .green : .orange)
                    }
                }
            } else {
                Label {
                    Text("Not checked yet")
                    Text("Verify from Sync on your iPhone.")
                } icon: {
                    SettingsIcon(symbol: "checkmark.seal.fill", color: .gray)
                }
            }
        }
    }
}

private struct DatabaseSection: View {
    let bytes: Int?
    let isDemo: Bool
    let isOpen: Bool

    var body: some View {
        Section {
            LabeledContent {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([MacModel.folder.appendingPathComponent("health.sqlite")])
                }
                .disabled(isDemo || !isOpen)
                .accessibilityLabel("Show the Health database in Finder")
            } label: {
                Label {
                    Text("Health database")
                    if isDemo {
                        Text("In memory, with demo data")
                    } else if let bytes {
                        Text(Int64(bytes).formatted(.byteCount(style: .file))).monospacedDigit()
                    }
                } icon: {
                    SettingsIcon(symbol: "cylinder.split.1x2.fill", color: .pink)
                }
            }
        }
    }
}
