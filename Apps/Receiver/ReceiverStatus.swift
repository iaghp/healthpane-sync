import Foundation

/// Because the Mac cannot know what remains unsent on the iPhone, it reports only what arrived
/// and when rather than claiming "Synced" or "Up to date".
struct ReceiverStatus {
    enum Tone {
        case good
        case active
        case idle
        case warning
    }

    struct Facts {
        /// Current error message, if any. Shown in the status card only while no database is open;
        /// once open, the screen renders it separately so incoming sync status stays visible.
        var problem: String?
        var isOpening = false
        var isPaired = true
        var removedByPhone = false
        var copying: String?
        var copyingIsStuck = false
        var lastReceived: Date?
        var dataUpTo: Date?
    }

    var label: String
    var symbol: String
    var tone: Tone
    var title: String
    var detail: String?
    var isTurning = false

    /// Duration after a batch arrives before the status transitions from "Receiving" to "Received".
    /// View callers should refresh at least this often so the state settles automatically.
    static let receivingWindow: TimeInterval = 10

    init(_ facts: Facts, now: Date = .now) {
        if let problem = facts.problem, facts.isOpening {
            self.init(label: "Needs attention", symbol: "exclamationmark.triangle.fill", tone: .warning,
                      title: "Something went wrong", detail: problem)
        } else if facts.isOpening {
            self.init(label: "Opening", symbol: "arrow.triangle.2.circlepath", tone: .active,
                      title: "Opening your data", detail: "After an update this can take a few seconds.")
        } else if facts.removedByPhone {
            self.init(label: "Removed by your iPhone", symbol: "minus.circle.fill", tone: .warning,
                      title: "No longer receiving",
                      detail: "Nothing your iPhone sends from now on can be opened here. What arrived before stays. Pair again to keep receiving.")
        } else if !facts.isPaired {
            self.init(label: "Not paired", symbol: "iphone.slash", tone: .idle,
                      title: "No iPhone paired", detail: "Pair your iPhone to start receiving.")
        } else if let copying = facts.copying {
            self.init(label: facts.copyingIsStuck ? "Copying is waiting" : "Copying", symbol: facts.copyingIsStuck
                        ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath",
                      tone: facts.copyingIsStuck ? .warning : .active, title: "Copying your history", detail: copying)
        } else if let lastReceived = facts.lastReceived, (0..<Self.receivingWindow).contains(now.timeIntervalSince(lastReceived)) {
            self.init(label: "Receiving", symbol: "arrow.triangle.2.circlepath", tone: .active,
                      title: "Receiving from your iPhone", detail: Self.upTo(facts.dataUpTo, now: now))
            isTurning = true
        } else if let lastReceived = facts.lastReceived {
            // Clamp to `now` so a backwards clock adjustment never renders a future relative time.
            let when = min(lastReceived, now).formatted(.relative(presentation: .named))
            self.init(label: "Received", symbol: "checkmark", tone: .good,
                      title: when.prefix(1).capitalized + when.dropFirst(), detail: Self.upTo(facts.dataUpTo, now: now))
        } else {
            self.init(label: "Waiting for your iPhone", symbol: "circle.dashed", tone: .idle, title: "Nothing received yet",
                      detail: "Open HealthPane on your iPhone to send your Health data.")
        }
    }

    private init(label: String, symbol: String, tone: Tone, title: String, detail: String?) {
        self.label = label
        self.symbol = symbol
        self.tone = tone
        self.title = title
        self.detail = detail
    }

    /// Formats the latest stored sample timestamp, clamped to `now` in case a source wrote a future-dated sample.
    private static func upTo(_ date: Date?, now: Date) -> String? {
        date.map { "Health data up to \(min($0, now).dayAndTime)." }
    }
}
