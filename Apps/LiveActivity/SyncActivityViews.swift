import HealthPaneSync
import SwiftUI

extension SyncSnapshot {
    var symbol: String {
        switch phase {
        case .reading(let metric): metric.category.symbol
        case .sending: "arrow.up"
        case .paused(.locked): "lock.fill"
        case .paused(.inBackground): "pause.fill"
        case .paused(.macUnreachable): "wifi.slash"
        case .done(viaRelay: false): "checkmark"
        case .done(viaRelay: true): "server.rack"
        case .failed: "exclamationmark"
        }
    }

    var tint: Color {
        switch phase {
        case .reading(let metric): metric.category.tint
        case .sending: .accentColor
        case .paused: .orange
        case .done: .green
        case .failed: .red
        }
    }

    func spoken(wholeHistory: Bool) -> String {
        var parts = [wholeHistory ? "HealthPane, sending your Health history" : "HealthPane sync", title]
        if let kindsLine { parts.append(kindsLine.replacingOccurrences(of: "kinds", with: "kinds of data")) }
        if samplesRead > 0 { parts.append("\(samplesRead.formatted()) samples read") }
        if let explanation { parts.append(explanation) }
        return parts.joined(separator: ". ")
    }
}

/// The background on the Lock Screen. On iOS 26 and later a clear tint lets the system's glass show, which
/// follows light and dark; with no tint (`nil`) it draws an opaque dark one there. Before iOS 26, `nil` is
/// the system's own white or black.
var syncActivityBackground: Color? {
    if #available(iOS 26, *) { .clear } else { nil }
}

struct PhaseSymbol: View {
    let snapshot: SyncSnapshot
    var font: Font = .title2

    var body: some View {
        Image(systemName: snapshot.symbol)
            .font(font.weight(.semibold))
            .foregroundStyle(snapshot.tint)
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
    }
}

struct KindsCount: View {
    let snapshot: SyncSnapshot
    var font: Font = .title2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if snapshot.kindsToRead > 0 {
            VStack(alignment: .trailing, spacing: 0) {
                Text(snapshot.kindsRead, format: .number)
                    .font(font.weight(.semibold))
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(snapshot.kindsRead)))
                Text("of \(snapshot.kindsToRead)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }
}

struct SyncFootnote: View {
    let snapshot: SyncSnapshot

    var body: some View {
        Group {
            if let explanation = snapshot.explanation {
                Text(explanation)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else if snapshot.samplesRead > 0 {
                Text("\(snapshot.samplesRead, format: .number.notation(.compactName)) samples")
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}

struct SyncBar: View {
    let snapshot: SyncSnapshot
    var height: CGFloat = 6

    var body: some View {
        let isDone = if case .done = snapshot.phase { true } else { false }
        // A sync that sent only what was waiting read no kinds, but it is still finished.
        FillBar(fraction: isDone ? 1 : snapshot.fraction, tint: snapshot.tint, height: height)
            .opacity(snapshot.isRunning || isDone ? 1 : 0.5)
    }
}

struct SyncActivityBanner: View {
    let wholeHistory: Bool
    let snapshot: SyncSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                PhaseSymbol(snapshot: snapshot)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text("HealthPane")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(snapshot.title)
                        .font(.headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 8)
                KindsCount(snapshot: snapshot)
            }
            SyncBar(snapshot: snapshot)
            SyncFootnote(snapshot: snapshot)
        }
        .padding(16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(snapshot.spoken(wholeHistory: wholeHistory))
    }
}

struct IslandTitle: View {
    let snapshot: SyncSnapshot

    var body: some View {
        Text(snapshot.title)
            .font(.headline)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

struct IslandCompactTrailing: View {
    let snapshot: SyncSnapshot

    var body: some View {
        Group {
            if snapshot.isRunning, snapshot.kindsToRead > 0 {
                Text("\(snapshot.kindsRead)/\(snapshot.kindsToRead)")
            } else if snapshot.isRunning {
                Image(systemName: "arrow.up")
            } else {
                Text(compactWord).foregroundStyle(snapshot.tint)
            }
        }
        .font(.caption.weight(.semibold))
        .monospacedDigit()
        .lineLimit(1)
    }

    private var compactWord: String {
        switch snapshot.phase {
        case .done: "Done"
        case .paused: "Paused"
        default: "Stopped"
        }
    }
}

struct IslandMinimal: View {
    let snapshot: SyncSnapshot

    var body: some View {
        Gauge(value: snapshot.isRunning ? snapshot.fraction : 1) {
            Image(systemName: snapshot.symbol)
        } currentValueLabel: {
            Image(systemName: snapshot.symbol)
                .font(.system(size: 9, weight: .bold))
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .tint(snapshot.tint)
    }
}
