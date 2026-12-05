import Foundation

/// A resend (Send again) reads samples already counted and leaves the anchors where they were, so it changes
/// none of the ordinary history: when the last sync was, what it sent, how far back and how recent it goes, the
/// samples read, whether it has all gone, or why the last sync stopped. It only records its own outcome.
public struct SyncRecord: Equatable, Sendable {
    public enum History: String, Sendable {
        case pending
        /// A whole-history sync finished: everything in Health has left this iPhone, so `earliestRead`
        /// is as far back as Health goes.
        case sent
        /// Synced before this version kept track, so how far back it went isn't known.
        case unknown
    }

    public enum Kind: Sendable {
        case sync(everyType: Bool)
        case resend
    }

    public enum Outcome: Sendable {
        /// Everything read was sent: `sent` batches in all, `read` of them read by this sync, the rest left by
        /// earlier ones. `leftOnRelay`: some are on the relay, and the Mac hasn't collected them yet.
        case finished(sent: Int, read: Int, leftOnRelay: Bool)
        case interrupted(sent: Int, problem: String)
        case stopped
    }

    public enum Resend: Equatable, Sendable {
        case sent(Int)
        case failed(String)
    }

    public var history: History
    public var lastSync: Date?
    public var lastSent: Int
    public var earliestRead: Date?
    /// The earliest sample start known to be on the Mac: `earliestRead`, once a sync ends with nothing
    /// waiting and nothing left on the relay for the Mac to collect.
    public var earliestSent: Date?
    public var latestRead: Date?
    public var latestSent: Date?
    /// Samples read for this Mac, by metric, over every sync since the history last started over.
    /// Counts what was read, so a sample later edited or deleted in Health still counts once.
    public var samplesRead: [HealthMetric: Int]
    public var problem: String?
    public var resend: Resend?

    public init(history: History, lastSync: Date? = nil, lastSent: Int = 0, earliestRead: Date? = nil,
                earliestSent: Date? = nil, samplesRead: [HealthMetric: Int] = [:], latestRead: Date? = nil,
                latestSent: Date? = nil) {
        self.history = history
        self.lastSync = lastSync
        self.lastSent = lastSent
        self.earliestRead = earliestRead
        self.earliestSent = earliestSent
        self.samplesRead = samplesRead
        self.latestRead = latestRead
        self.latestSent = latestSent
    }

    public func reading(_ progress: SyncEngine.Progress, of kind: Kind, countedBefore: [HealthMetric: Int]) -> SyncRecord {
        guard case .sync = kind else { return self }
        var record = self
        record.samplesRead = countedBefore.merging(progress.samplesRead, uniquingKeysWith: +)
        // Without a whole-history sync in this version, the earliest date would only cover recent changes.
        if history != .unknown, let earliest = progress.earliestSample, earliest < earliestRead ?? .distantFuture {
            record.earliestRead = earliest
        }
        // The latest is known whatever the history: any sync, even of one type's recent changes, reads up to now.
        if let latest = progress.latestSample, latest > latestRead ?? .distantPast {
            record.latestRead = latest
        }
        return record
    }

    public func applying(_ outcome: Outcome, of kind: Kind, at date: Date) -> SyncRecord {
        var record = self
        switch (kind, outcome) {
        case (.resend, .finished(_, let read, _)):
            record.resend = .sent(read)
        case (.resend, .interrupted(_, let problem)):
            record.resend = .failed(problem)
        case (.resend, .stopped):
            record.resend = nil
        case (.sync(let everyType), .finished(let sent, _, let leftOnRelay)):
            record.lastSent = sent
            record.lastSync = date
            record.problem = nil
            // Until the Mac collects from the relay, only what it already had is known to be there.
            if !leftOnRelay {
                record.earliestSent = earliestRead
                record.latestSent = latestRead
            }
            // Only a sweep of every type has read the whole history.
            if history == .pending, everyType { record.history = .sent }
        case (.sync, .interrupted(let sent, let problem)):
            // What was read before it stopped has already been sent or queued.
            record.lastSent = sent
            record.problem = problem
        case (.sync, .stopped):
            break
        }
        return record
    }
}
