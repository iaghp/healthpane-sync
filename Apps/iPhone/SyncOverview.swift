import HealthPaneSync
import SwiftUI

/// Progress is told in kinds of data finished: HealthKit can't count samples before reading them.
struct SyncOverview: View {
    let model: PhoneModel

    var body: some View {
        List {
            Section {
                OverallProgress(model: model)
            }
            Section("Categories") {
                ForEach(HealthCategory.allCases.filter { !$0.metrics.isEmpty }, id: \.self) { category in
                    NavigationLink {
                        CategoryProgress(model: model, category: category)
                    } label: {
                        CategoryRow(model: model, category: category)
                    }
                }
            }
        }
        .listSectionSpacing(.compact)
        .navigationTitle("Sync details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Only reading progress here: whether it reached the Mac or the relay shows in the Sync section.
            InfoButton("A checkmark means HealthPane has read that kind of data. Health can't say how much there is until it's read, so there's no time estimate. Whether it has reached your Mac shows under Sync.")
        }
    }
}

enum ReadState {
    case waiting, reading, read

    @MainActor init(_ metric: HealthMetric, in model: PhoneModel) {
        if let progress = model.progress, progress.metrics.contains(metric) {
            self = progress.finished.contains(metric) ? .read : progress.reading == metric ? .reading : .waiting
        } else {
            // Not part of a running read: either the whole history has gone, or it hasn't been read yet.
            self = model.history == .pending ? .waiting : .read
        }
    }
}

extension HealthCategory {
    var metrics: [HealthMetric] { HealthMetric.allCases.filter { $0.category == self } }
}

private struct OverallProgress: View {
    let model: PhoneModel

    var body: some View {
        let metrics = HealthMetric.allCases
        let read = metrics.count { ReadState($0, in: model) == .read }
        let samples = model.samplesRead.values.reduce(0, +)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(read) of \(metrics.count)")
                    .font(.system(.title, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(read)))
                Text("kinds of data read").foregroundStyle(.secondary)
            }
            FillBar(fraction: Double(read) / Double(metrics.count), tint: .accentColor, height: 10)
            HStack {
                if model.samplesCountKnown {
                    Text("\(samples, format: .number) samples")
                }
                Spacer()
                if let earliest = model.earliestSent ?? model.earliestRead {
                    Text("Back to \(earliest, format: .dateTime.month(.wide).year())")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct CategoryRow: View {
    let model: PhoneModel
    let category: HealthCategory

    var body: some View {
        let metrics = category.metrics
        let states = metrics.map { ReadState($0, in: model) }
        let read = states.count(where: { $0 == .read })
        let samples = metrics.reduce(0) { $0 + (model.samplesRead[$1] ?? 0) }
        let reading = zip(metrics, states).first { $0.1 == .reading }?.0
        HStack(spacing: 12) {
            Image(systemName: category.symbol)
                .font(.body)
                .foregroundStyle(category.tint)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(category.title).font(.headline)
                    Spacer()
                    StateIcon(state: read == metrics.count ? .read : reading != nil ? .reading : .waiting)
                }
                FillBar(fraction: Double(read) / Double(metrics.count), tint: category.tint, height: 6)
                Group {
                    if let reading {
                        Text("Reading \(reading.title)")
                    } else if model.samplesCountKnown {
                        Text("\(read) of \(metrics.count) read · \(samples, format: .number) samples")
                    } else {
                        Text("\(read) of \(metrics.count) read")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct CategoryProgress: View {
    let model: PhoneModel
    let category: HealthCategory

    var body: some View {
        List(category.metrics, id: \.self) { metric in
            let state = ReadState(metric, in: model)
            let samples = model.samplesRead[metric] ?? 0
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(metric.title)
                    Text(detail(state, samples, of: metric))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                StateIcon(state: state)
            }
            .opacity(state == .read && model.samplesCountKnown && samples == 0 ? 0.55 : 1)
            .accessibilityElement(children: .combine)
        }
        .navigationTitle(category.title)
    }

    private func detail(_ state: ReadState, _ samples: Int, of metric: HealthMetric) -> String {
        switch state {
        case .waiting: "Waiting"
        // A resend counts only what it reads itself.
        case .reading where model.isResending: "Reading, \((model.progress?.samplesRead[metric] ?? 0).formatted()) samples so far"
        // Without complete counts, a missing count isn't evidence of no data.
        case .reading: model.samplesCountKnown ? "Reading, \(samples.formatted()) samples so far" : "Reading"
        case .read: !model.samplesCountKnown ? "Read" : samples == 0 ? "No data" : "\(samples.formatted()) samples"
        }
    }
}

private struct StateIcon: View {
    let state: ReadState

    var body: some View {
        switch state {
        case .waiting:
            Image(systemName: "circle.dashed").foregroundStyle(.tertiary).accessibilityLabel("Waiting")
        case .reading:
            ProgressView().controlSize(.small).accessibilityLabel("Reading")
        case .read:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Read")
        }
    }
}
