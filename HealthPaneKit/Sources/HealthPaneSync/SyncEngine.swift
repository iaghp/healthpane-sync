import Foundation
import HealthPaneSecurity

public protocol ChangeSource: Sendable {
    func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges

    /// `anchor` is this resend's own, never a saved sync anchor. Deletions are ignored: a resend only adds or updates.
    func changes(for metric: HealthMetric, overlapping period: DateInterval, after anchor: Data?) async throws -> SourceChanges

    /// When the earliest sample of `metric` that Health shows starts, or `nil` when it shows none. HealthKit shows
    /// nothing of a type whose access is off, so Verify only takes "none in this period" for the truth when Health
    /// shows some from before it.
    func earliestSample(of metric: HealthMetric) async throws -> Date?

    /// The earliest time from which Health lets HealthPane read `metric`. Samples before it aren't shown, which must
    /// not look like deletions, so Verify checks and repairs only months that start at or after it.
    func earliestReadable(_ metric: HealthMetric) async throws -> Date
}

extension ChangeSource {
    public func earliestSample(of metric: HealthMetric) async throws -> Date? {
        var earliest: Date?
        var anchor: Data?
        var hasMore = true
        while hasMore {
            let page = try await changes(for: metric, after: anchor)
            earliest = ([earliest].compactMap { $0 } + page.upserts.map(\.start)).min()
            anchor = page.anchor
            hasMore = page.hasMore && anchor != nil
        }
        return earliest
    }

    public func earliestReadable(_ metric: HealthMetric) async throws -> Date { .distantPast }
}

extension ChangeSource {
    /// Reads every change and keeps the samples that overlap `period`. Right for any source, if slow;
    /// `HealthKitSource` asks HealthKit for the period instead. The medication list has no date of its own,
    /// so it is kept whole.
    public func changes(for metric: HealthMetric, overlapping period: DateInterval, after anchor: Data?) async throws -> SourceChanges {
        var changes = try await changes(for: metric, after: anchor)
        changes.upserts.removeAll { $0.metric.kind != .medication && !$0.overlaps(period) }
        return changes
    }
}

extension HealthSample {
    /// Whether the sample's time overlaps `period`, as HealthKit's date predicate without options asks.
    /// A reading at an instant counts from the period's start up to, not including, its end.
    func overlaps(_ period: DateInterval) -> Bool {
        end >= period.start && start < period.end
    }
}

public struct SourceChanges: Sendable {
    public var upserts: [HealthSample]
    public var deletions: [UUID]
    /// Bookmark to pass next time. `nil` means nothing changed.
    public var anchor: Data?
    public var hasMore: Bool

    public init(upserts: [HealthSample], deletions: [UUID], anchor: Data?, hasMore: Bool) {
        self.upserts = upserts
        self.deletions = deletions
        self.anchor = anchor
        self.hasMore = hasMore
    }
}

/// Each batch gets its sequence number and is sealed before it is queued, and a metric's anchor
/// only moves forward after its batch is safely in the outbox. A batch only leaves
/// the outbox after the transport accepts it. So a sync can be interrupted at any
/// point and simply run again.
public actor SyncEngine {
    public struct FlushResult: Sendable {
        public var sent: Int
        public var remaining: Int
        /// The error that stopped the flush, if any. The failed envelope stays in the outbox.
        public var error: (any Error)?
        /// `true` when another flush was already sending. That flush also sends anything queued since.
        public var alreadyRunning = false
        /// From `sync()`: the batches its read added to the outbox, without what earlier syncs left there. With no
        /// error, all of them were sent. A resend's own count, since `sent` includes the backlog it sent first.
        public var queued = 0
        var lastKept: SealedEnvelope?
    }

    public var lastBatch: (stream: UUID, sequence: UInt64) {
        get async { (await state.streamID, await state.lastSequence) }
    }

    public func waitingSequences() async throws -> [UInt64] {
        try await outbox.sequences()
    }

    private let source: any ChangeSource
    private let outbox: Outbox
    private let state: SyncState
    private let transport: any SyncTransport
    private let sealer: EnvelopeSealer
    private let metrics: [HealthMetric]
    private let now: @Sendable () -> Date
    /// The last read queued or running, so reads run one after another (see `inTurn`).
    private var runningCollect: Task<Void, Never>?
    private var isFlushing = false

    public init(
        source: any ChangeSource,
        outbox: Outbox,
        state: SyncState,
        transport: any SyncTransport,
        sealer: EnvelopeSealer,
        metrics: [HealthMetric] = HealthMetric.allCases,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.source = source
        self.outbox = outbox
        self.state = state
        self.transport = transport
        self.sealer = sealer
        self.metrics = metrics
        self.now = now
    }

    /// The first send doesn't depend on reading Health data, so a backlog still goes out
    /// while the phone is locked or a read fails. Sending while reading means a first sync of
    /// years of history fills the Mac in as it goes and keeps the outbox small, and a read that
    /// fails partway (the phone locked) has already sent what it read before throwing.
    /// Once a send fails in this sync, the rest of the read only queues: a Mac that is out of reach
    /// takes seconds to time out, and waiting for that on every batch would stall the read.
    /// The final send still tries once more and reports the error.
    /// With `period` (a resend), every sample that overlaps it is read instead of what changed, with anchors kept only
    /// for this read: the saved anchors stay, so the next sync carries on where the last one stopped. Deletions aren't sent.
    @discardableResult
    public func sync(only metrics: Set<HealthMetric>? = nil, resending period: DateInterval? = nil,
                     onProgress: (@Sendable (Progress) -> Void)? = nil) async throws -> FlushResult {
        let waiting = (try? await outbox.count()) ?? 0
        var run = Run(progress: Progress(reading: nil, sent: 0, waiting: waiting, earliestSample: nil), onProgress: onProgress)
        await flush(&run)
        let collected = try await collect(only: metrics, resending: period, run)
        run = collected.run ?? run
        run.progress.reading = nil
        run.report()
        var result = await flush(&run, fromOldest: true)
        result.sent = run.progress.sent
        result.queued = collected.added
        return result
    }

    /// Overlapping calls (say, a background wake while "Sync now" is running) run one after another,
    /// so two reads never use the same anchor. Canceling the caller stops the read between pages.
    @discardableResult
    public func collect() async throws -> Int {
        try await collect(only: nil, resending: nil, nil).added
    }

    /// `run` is set during `sync()`, to send each batch as it is queued and report progress.
    private func collect(only filter: Set<HealthMetric>?, resending period: DateInterval?,
                         _ run: Run?) async throws -> (added: Int, run: Run?) {
        let metrics = filter.map { filter in self.metrics.filter(filter.contains) } ?? self.metrics
        return try await inTurn { try await self.collectChanges(of: metrics, resending: period, run) }
    }

    /// Runs `work` after every read queued before it, so two reads never use the same anchor, and Verify's
    /// read-then-check of a metric can't have a sync move its anchor in between. Canceling the caller cancels `work`.
    private func inTurn<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = runningCollect
        let current = Task {
            await previous?.value
            return try await work()
        }
        runningCollect = Task { _ = try? await current.value }
        return try await withTaskCancellationHandler {
            try await current.value
        } onCancel: {
            current.cancel()
        }
    }

    private func collectChanges(of metrics: [HealthMetric], resending period: DateInterval?,
                                _ run: Run?) async throws -> (added: Int, run: Run?) {
        var run = run
        let streamID = await state.streamID
        var added = 0
        run?.progress.metrics = metrics
        run?.progress.stream = streamID
        for metric in metrics {
            run?.progress.reading = metric
            run?.report()
            added += try await read(metric, resending: period, in: streamID, &run) { _ in }
            run?.progress.finished.insert(metric)
        }
        return (added, run)
    }

    private func read(_ metric: HealthMetric, resending period: DateInterval?, in streamID: UUID, _ run: inout Run?,
                      onPage: ([HealthSample]) -> Void) async throws -> Int {
        var added = 0
        var hasMore = true
        // A resend's anchor, from this read's last page. Thrown away with it.
        var resendAnchor: Data?
        while hasMore {
            try Task.checkCancellation()
            var changes: SourceChanges
            if let period {
                changes = try await source.changes(for: metric, overlapping: period, after: resendAnchor)
                changes.deletions = []
                resendAnchor = changes.anchor
            } else {
                changes = try await source.changes(for: metric, after: await state.anchor(for: metric))
            }
            onPage(changes.upserts)
            let isEmpty = changes.upserts.isEmpty && changes.deletions.isEmpty
            var queued: [UInt64] = []
            if !isEmpty {
                queued = try await enqueue(changes.upserts, changes.deletions, in: streamID)
                added += queued.count
            }
            if period == nil, let anchor = changes.anchor {
                try await state.save(anchor, for: metric)
            }
            if !isEmpty, run != nil {
                for sequence in queued { run!.progress.queuedSequences.insert(sequence) }
                run!.queued(changes.upserts, batches: queued.count)
                if run!.sending { await flush(&run!) }
            }
            hasMore = changes.hasMore
        }
        return added
    }

    /// Usually one. A page whose envelope would be over the size limit (many samples with long
    /// details, say) is halved until every part fits, so no data can wedge a metric's anchor.
    /// The parts keep the page's order, upserts before deletions, the order one batch applies them in.
    /// Each part gets its own sequence number; one reserved for an attempt that was too big is left
    /// as a gap, which receivers allow.
    private func enqueue(_ upserts: [HealthSample], _ deletions: [UUID], in streamID: UUID) async throws -> [UInt64] {
        let (sequence, createdAt) = try await state.reserveBatch(at: now())
        let batch = ChangeBatch(
            streamID: streamID,
            sequence: sequence,
            deviceID: sealer.signer.deviceID.uuidString,
            createdAt: createdAt,
            upserts: upserts,
            deletions: deletions
        )
        do {
            try await outbox.enqueue(sealer.seal(batch))
            return [sequence]
        } catch EnvelopeError.tooLarge where upserts.count + deletions.count > 1 {
            let half = (upserts.count + deletions.count) / 2
            let firstDeletions = max(half - upserts.count, 0)
            let first = try await enqueue(Array(upserts.prefix(half)), Array(deletions.prefix(firstDeletions)), in: streamID)
            let second = try await enqueue(Array(upserts.dropFirst(half)), Array(deletions.dropFirst(firstDeletions)), in: streamID)
            return first + second
        }
    }

    // MARK: Verify

    public struct VerifyResult: Sendable {
        public var flush: FlushResult
        /// Summaries queued for the Mac, and the sequence numbers of the batches that carry them, in `stream`: a
        /// report that lists those batches has answered them.
        public var checks = 0
        public var checked: [UInt64] = []
        public var stream: UUID?
        /// Metrics left unchecked because Health kept changing while they were read, or because Health showed no
        /// sample of them at all (access off, or nothing ever recorded), which can't be told from an empty history.
        public var unsteady: [HealthMetric] = []
        public var unreadable: [HealthMetric] = []
        public var kinds = 0
        public var months: ClosedRange<Int64>?
        public var resent = 0
        public var manifests = 0

        public mutating func add(_ other: VerifyResult) {
            let sent = flush.sent + other.flush.sent, queued = flush.queued + other.flush.queued
            flush = other.flush
            flush.sent = sent
            flush.queued = queued
            checks += other.checks
            checked += other.checked
            stream = other.stream ?? stream
            unsteady += other.unsteady
            unreadable += other.unreadable
            resent += other.resent
            manifests += other.manifests
        }
    }

    /// Each metric's pending changes are synced first, then the range is tallied and checked for changes made during
    /// the read (three tries, then the metric is `unsteady`). The medication list has no sample times and is skipped.
    /// `since` is the earliest sample known on any device, so empty months only the Mac holds are checked too.
    public func verify(_ range: DateInterval, since: Date? = nil, only metrics: Set<HealthMetric>? = nil,
                       onProgress: (@Sendable (Progress) -> Void)? = nil) async throws -> VerifyResult {
        let metrics = (metrics.map { filter in self.metrics.filter(filter.contains) } ?? self.metrics).filter { $0.kind != .medication }
        return try await checked(onProgress) { run in
            let streamID = await self.state.streamID
            var result = VerifyResult(flush: FlushResult(sent: 0, remaining: 0, error: nil), stream: streamID)
            run?.progress.metrics = metrics
            run?.progress.stream = streamID
            // An empty range still means the month it starts in.
            let last = UTCMonth.index(ofMilliseconds: max(milliseconds(range.end) - 1, milliseconds(range.start)))
            let first = range.start == .distantPast ? nil : UTCMonth.index(of: range.start)
            let months = DateInterval(start: first.map { UTCMonth.interval($0).start } ?? .distantPast, end: UTCMonth.interval(last).end)
            for metric in metrics {
                run?.progress.reading = metric
                run?.report()
                let readableBefore = await self.firstReadableMonth(of: metric)
                var tallies: [Int64: PeriodSummary.Tally]?
                for _ in 0..<3 where tallies == nil {
                    result.flush.queued += try await self.read(metric, resending: nil, in: streamID, &run) { _ in }
                    let read = try await self.tally(metric, in: months)
                    if try await self.isSteady(metric) { tallies = read }
                }
                defer { run?.progress.finished.insert(metric) }
                guard let tallies else {
                    result.unsteady.append(metric)
                    continue
                }
                guard try await self.isReadable(metric, holding: tallies.values.reduce(0) { $0 + $1.count }) else {
                    result.unreadable.append(metric)
                    continue
                }
                guard let oldest = first ?? [tallies.keys.min(), since.map(UTCMonth.index(of:))].compactMap({ $0 }).min() else { continue }
                let from = max(oldest, readableBefore, await self.firstReadableMonth(of: metric))
                guard from <= last else {
                    result.unreadable.append(metric)
                    continue
                }
                let summaries = (from...last).map {
                    PeriodSummary(metric: metric, period: UTCMonth.interval($0), tally: tallies[$0] ?? PeriodSummary.Tally())
                }
                // About 200 bytes each, so a batch of 500 is about 100 KB.
                for start in stride(from: 0, to: summaries.count, by: 500) {
                    let chunk = Array(summaries[start..<min(start + 500, summaries.count)])
                    result.checked.append(try await self.enqueue(summaries: chunk, in: streamID, &run))
                    result.checks += chunk.count
                }
                result.kinds += 1
                result.months = min(result.months?.lowerBound ?? from, from)...last
            }
            return result
        }
    }

    /// Manifests never trigger automatic deletion on the Mac; they identify Mac-only samples for user
    /// review (docs/verify.md). To avoid false extras, no manifest is emitted when a metric keeps
    /// changing (`unsteady`), falls outside readable bounds (`unreadable`), or returns empty without
    /// any earlier sample proving read access (`unreadable`).
    public func repair(_ periods: [(metric: HealthMetric, period: DateInterval)],
                       onProgress: (@Sendable (Progress) -> Void)? = nil) async throws -> VerifyResult {
        try await checked(onProgress) { run in
            let streamID = await self.state.streamID
            var result = VerifyResult(flush: FlushResult(sent: 0, remaining: 0, error: nil), stream: streamID)
            run?.progress.metrics = periods.map(\.metric)
            run?.progress.stream = streamID
            for (metric, period) in periods where metric.kind != .medication {
                run?.progress.reading = metric
                run?.report()
                defer { run?.progress.finished.insert(metric) }
                let month = UTCMonth.index(of: period.start)
                guard await self.firstReadableMonth(of: metric) <= month else {
                    result.unreadable.append(metric)
                    continue
                }
                let range = milliseconds(period.start)..<milliseconds(period.end)
                var listed: [(id: UUID, start: Int64)] = []
                var tally = PeriodSummary.Tally()
                var steady = false
                for _ in 0..<3 where !steady {
                    result.flush.queued += try await self.read(metric, resending: nil, in: streamID, &run) { _ in }
                    listed = []
                    tally = PeriodSummary.Tally()
                    result.flush.queued += try await self.read(metric, resending: Self.widened(period), in: streamID, &run) { page in
                        result.resent += page.count
                        for sample in page where range.contains(milliseconds(sample.start)) {
                            listed.append((sample.id, milliseconds(sample.start)))
                            tally.add(sample)
                        }
                    }
                    steady = try await self.isSteady(metric)
                }
                // A manifest from a read Health changed during could leave out a sample the Mac hasn't been sent yet.
                guard steady else {
                    result.unsteady.append(metric)
                    continue
                }
                var vouched = !listed.isEmpty
                if !vouched, let earliest = try await self.source.earliestSample(of: metric) { vouched = earliest < period.start }
                guard vouched, await self.firstReadableMonth(of: metric) <= month else {
                    result.unreadable.append(metric)
                    continue
                }
                for manifest in PeriodManifest.split(metric, period: period, samples: listed) {
                    _ = try await self.enqueue(manifest: manifest, in: streamID, &run)
                    result.manifests += 1
                }
                result.checked.append(try await self.enqueue(summaries: [PeriodSummary(metric: metric, period: period, tally: tally)],
                                                             in: streamID, &run))
                result.checks += 1
            }
            return result
        }
    }

    private func checked(_ onProgress: (@Sendable (Progress) -> Void)?,
                         _ work: @escaping @Sendable (inout Run?) async throws -> VerifyResult) async throws -> VerifyResult {
        let waiting = (try? await outbox.count()) ?? 0
        var run = Run(progress: Progress(reading: nil, sent: 0, waiting: waiting, earliestSample: nil), onProgress: onProgress)
        await flush(&run)
        let (done, after) = try await inTurn { [run] in
            var current: Run? = run
            let result = try await work(&current)
            return (result, current ?? run)
        }
        var result = done
        run = after
        run.progress.reading = nil
        run.report()
        let queued = result.flush.queued
        result.flush = await flush(&run, fromOldest: true)
        result.flush.sent = run.progress.sent
        result.flush.queued = queued
        return result
    }

    private func tally(_ metric: HealthMetric, in range: DateInterval) async throws -> [Int64: PeriodSummary.Tally] {
        let bounds = milliseconds(range.start)..<milliseconds(range.end)
        var tallies: [Int64: PeriodSummary.Tally] = [:]
        var anchor: Data?
        var hasMore = true
        while hasMore {
            try Task.checkCancellation()
            let page = try await source.changes(for: metric, overlapping: Self.widened(range), after: anchor)
            for sample in page.upserts {
                let start = milliseconds(sample.start)
                if bounds.contains(start) { tallies[UTCMonth.index(ofMilliseconds: start), default: PeriodSummary.Tally()].add(sample) }
            }
            anchor = page.anchor
            hasMore = page.hasMore
        }
        return tallies
    }

    /// A second either side of `range`, for asking Health for samples that overlap it: an instant exactly at its
    /// start overlaps the wider range whichever way HealthKit compares the ends. Samples are then kept by start.
    private static func widened(_ range: DateInterval) -> DateInterval {
        DateInterval(start: range.start.addingTimeInterval(-1), end: range.end.addingTimeInterval(1))
    }

    /// Whether nothing of `metric` changed since its saved anchor, so what was just read is what the Mac has been sent.
    /// The anchor isn't moved: whatever did change goes with the next read.
    private func isSteady(_ metric: HealthMetric) async throws -> Bool {
        let since = try await source.changes(for: metric, after: await state.anchor(for: metric))
        return since.upserts.isEmpty && since.deletions.isEmpty
    }

    /// Whether a read that found `count` samples can be taken for what Health holds: yes when it found some, or when
    /// Health has some of the metric elsewhere. HealthKit returns nothing at all for a type whose access is off.
    private func isReadable(_ metric: HealthMetric, holding count: Int) async throws -> Bool {
        count > 0 ? true : try await source.earliestSample(of: metric) != nil
    }

    /// The first UTC month that starts inside what Health lets HealthPane read of `metric`. When Health can't say,
    /// none: better unchecked than a month Health hides read as empty.
    private func firstReadableMonth(of metric: HealthMetric) async -> Int64 {
        guard let earliest = try? await source.earliestReadable(metric), earliest < .distantFuture else { return .max }
        let month = UTCMonth.index(of: earliest)
        return UTCMonth.interval(month).start < earliest ? month + 1 : month
    }

    /// Queues a `Roster` batch into the outbox sealed once per dataset key in `keys` (or the current
    /// sealer key if empty) so every paired device can open the roster with whichever key version it holds.
    public func queue(_ roster: Roster, sealedWith keys: [DatasetKey] = []) async throws {
        for key in keys.isEmpty ? [sealer.key] : keys {
            let (sequence, createdAt) = try await state.reserveBatch(at: now())
            var batch = ChangeBatch(streamID: await state.streamID, sequence: sequence, deviceID: sealer.signer.deviceID.uuidString,
                                    createdAt: createdAt, upserts: [], deletions: [])
            batch.roster = roster
            try await outbox.enqueue(EnvelopeSealer(datasetID: sealer.datasetID, key: key, signer: sealer.signer).seal(batch))
        }
    }

    private func enqueue(summaries: [PeriodSummary]? = nil, manifest: PeriodManifest? = nil, in streamID: UUID,
                         _ run: inout Run?) async throws -> UInt64 {
        let (sequence, createdAt) = try await state.reserveBatch(at: now())
        var batch = ChangeBatch(streamID: streamID, sequence: sequence, deviceID: sealer.signer.deviceID.uuidString,
                                createdAt: createdAt, upserts: [], deletions: [])
        batch.summaries = summaries
        batch.manifest = manifest
        // Not halved like a page of samples: a manifest cut in two would no longer list its whole range.
        try await outbox.enqueue(sealer.seal(batch))
        if run != nil {
            run!.progress.queuedSequences.insert(sequence)
            run!.queued([], batches: 1)
            if summaries != nil { run!.progress.checked.append(sequence) }
            if run!.sending { await flush(&run!) }
        }
        return sequence
    }

    /// When only some devices are out of reach (`DeliveryIncomplete`) it keeps sending along, so the others fill in as
    /// the read goes, and each flush while reading starts after what it left queued for them, rather than walk the
    /// whole backlog again for devices that are skipped anyway. `fromOldest`, for the last flush, tries them again.
    @discardableResult
    private func flush(_ run: inout Run, fromOldest: Bool = false) async -> FlushResult {
        let result = await flush(after: fromOldest ? nil : run.kept) { envelope in
            run.progress.sent += 1
            run.progress.waiting -= 1
            run.progress.bytesSent += envelope.byteCount
            run.progress.stream = envelope.header.streamID
            run.progress.sentSequences.insert(envelope.header.sequence)
            run.report()
        }
        run.progress.waiting = result.remaining
        if let kept = result.lastKept { run.kept = kept }
        if result.error != nil, !(result.error is DeliveryIncomplete) { run.sending = false }
        return result
    }

    /// Queues envelopes this iPhone sealed and sent before, for a device that turned out not to have them
    /// (`KeptBatches`, `DeviceFanout.sendAgain`). The same bytes as before, so a device that has one ignores it.
    public func sendAgain(_ envelopes: [SealedEnvelope]) async throws {
        for envelope in envelopes { try await outbox.enqueue(envelope) }
    }

    /// Sends waiting envelopes in sequence order, stopping at the first failure so order is kept.
    /// Only one flush sends at a time. A call made while one is running returns at once,
    /// and the running flush picks up the new envelopes before it finishes.
    public func flush() async -> FlushResult {
        await flush(after: nil, onSent: { _ in })
    }

    private func flush(after start: SealedEnvelope?, onSent: (SealedEnvelope) -> Void) async -> FlushResult {
        guard !isFlushing else {
            return FlushResult(sent: 0, remaining: (try? await outbox.count()) ?? 0, error: nil, alreadyRunning: true)
        }
        isFlushing = true
        defer { isFlushing = false }

        var sent = 0
        // Set when some devices got an envelope and others didn't (`DeliveryIncomplete`). The envelope stays queued for
        // those, and the flush carries on with the next, which the transport sends only to the devices that are keeping up.
        var kept = start
        var lastKept: SealedEnvelope?
        var incomplete: DeliveryIncomplete?
        do {
            while let envelope = try await outbox.oldest(after: kept) {
                // Between batches, so a stopped sync (iOS's time ran out) stops sending too.
                try Task.checkCancellation()
                do {
                    try await transport.push(envelope)
                } catch let error as DeliveryIncomplete {
                    incomplete = error
                    kept = envelope
                    lastKept = envelope
                    continue
                }
                try await outbox.remove(envelope)
                sent += 1
                onSent(envelope)
            }
            return FlushResult(sent: sent, remaining: (try? await outbox.count()) ?? 0, error: incomplete, lastKept: lastKept)
        } catch {
            return FlushResult(sent: sent, remaining: (try? await outbox.count()) ?? 0, error: error)
        }
    }
}

extension SyncEngine {
    public struct Progress: Sendable, Equatable {
        public var reading: HealthMetric?
        public var sent: Int
        public var waiting: Int
        public var earliestSample: Date?
        public var latestSample: Date?
        public var metrics: [HealthMetric] = []
        /// The metrics read to the end so far. HealthKit can't count a metric's samples without reading
        /// them all, so how far a sync has got is told in whole metrics, never as a guessed percentage.
        public var finished: Set<HealthMetric> = []
        public var samplesRead: [HealthMetric: Int] = [:]
        /// Pages read so far in this sync that had changes, by metric. Unlike `samplesRead`, a page of
        /// only deletions counts, so a long run of them still shows movement.
        public var pagesRead: [HealthMetric: Int] = [:]
        /// Counted as they happen, so a read that fails partway still says what it had queued.
        public var stream: UUID?
        public var bytesSent = 0
        public var batchesQueued = 0
        /// Verify: the sequence numbers of the batches of summaries this run queued, so a run cut short still knows
        /// which checks to ask the Mac about.
        public var checked: [UInt64] = []
        public var sentSequences = SequenceRuns()
        public var queuedSequences = SequenceRuns()
    }

    struct Run: Sendable {
        var progress: Progress
        /// Cleared once a send fails, so the rest of the read doesn't wait on an unreachable Mac.
        var sending = true
        /// The last envelope left queued for a device that is away. Flushes while reading start after it.
        var kept: SealedEnvelope?
        let onProgress: (@Sendable (Progress) -> Void)?

        func report() {
            onProgress?(progress)
        }

        mutating func queued(_ upserts: [HealthSample], batches: Int) {
            progress.waiting += batches
            progress.batchesQueued += batches
            if let metric = progress.reading {
                progress.samplesRead[metric, default: 0] += upserts.count
                progress.pagesRead[metric, default: 0] += 1
            }
            if let earliest = upserts.lazy.map(\.start).min() {
                progress.earliestSample = min(earliest, progress.earliestSample ?? earliest)
            }
            if let latest = upserts.lazy.map(\.end).max() {
                progress.latestSample = max(latest, progress.latestSample ?? latest)
            }
            report()
        }
    }
}
