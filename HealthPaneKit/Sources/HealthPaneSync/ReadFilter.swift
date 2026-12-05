import Foundation

/// Rules are evaluated against each sample's start date on newly read pages; batches already queued
/// in the outbox are sent as sealed.
public struct ReadFilter: Codable, Sendable, Equatable {
    /// Samples that start before this aren't sent. `nil`: everything.
    public var from: Date?
    /// Sources turned off, each with when: samples from that source that start at or after that time aren't sent.
    /// Earlier ones were sent before it was turned off and stay as they are.
    public var off: [String: Date] = [:]
    public var known: Set<String> = []
    /// When set, sources not in `known` are treated as excluded starting at this date.
    public var newSourcesOffSince: Date?
    /// Date interval exposed by relaxing the filter (earlier cutoff or re-enabled source) that has not
    /// been re-read yet. Persisted so an interrupted read resumes on the next launch.
    public private(set) var owed: DateInterval?

    public init() {}

    public mutating func owe(from start: Date, to end: Date) {
        guard start < end else { return }
        owed = DateInterval(start: min(start, owed?.start ?? start), end: max(end, owed?.end ?? end))
    }

    /// Every kind was read over `period` and queued in full. That settles what is owed when it covers it.
    public mutating func read(_ period: DateInterval) {
        if let owed, period.start <= owed.start, period.end >= owed.end { self.owed = nil }
    }

    /// Whether `sample` is sent. A sample that doesn't say its source is only held to `from`.
    public func keeps(_ sample: HealthSample) -> Bool {
        // The medication list has no date of its own (its samples carry the time they were read), so it is kept whole.
        if sample.metric.kind == .medication { return true }
        if let from, sample.start < from { return false }
        guard let source = sample.source else { return true }
        if let since = off[source], sample.start >= since { return false }
        if let since = newSourcesOffSince, !known.contains(source), sample.start >= since { return false }
        return true
    }
}

/// Thread-safe holder for the active `ReadFilter` shared between app settings and `FilteredSource`
/// so filter changes take effect mid-sync.
public final class ReadFilterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ReadFilter

    public init(_ filter: ReadFilter = ReadFilter()) {
        value = filter
    }

    public var filter: ReadFilter {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Only samples are filtered. Deletions pass: deleting something that was never sent does nothing on the Mac, and
/// one that was sent before the filter changed must still go. The anchor passes too, so a page the filter empties
/// is still read past.
public struct FilteredSource: ChangeSource {
    private let base: any ChangeSource
    private let box: ReadFilterBox

    public init(_ base: any ChangeSource, filter: ReadFilterBox) {
        self.base = base
        box = filter
    }

    public func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        kept(try await base.changes(for: metric, after: anchor))
    }

    public func changes(for metric: HealthMetric, overlapping period: DateInterval, after anchor: Data?) async throws -> SourceChanges {
        kept(try await base.changes(for: metric, overlapping: period, after: anchor))
    }

    public func earliestSample(of metric: HealthMetric) async throws -> Date? {
        try await base.earliestSample(of: metric)
    }

    /// The later of what Health lets HealthPane read and the filter's date. Verify only checks months that start at
    /// or after this, and the Mac may hold older samples from before the date was set: sent then, not sent now,
    /// they must not read as a difference.
    public func earliestReadable(_ metric: HealthMetric) async throws -> Date {
        let earliest = try await base.earliestReadable(metric)
        return max(earliest, box.filter.from ?? earliest)
    }

    private func kept(_ changes: SourceChanges) -> SourceChanges {
        let filter = box.filter
        var changes = changes
        changes.upserts.removeAll { !filter.keeps($0) }
        return changes
    }
}
