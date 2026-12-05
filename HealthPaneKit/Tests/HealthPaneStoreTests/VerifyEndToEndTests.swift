import Foundation
import Testing
import HealthPaneSecurity
import HealthPaneSync
@testable import HealthPaneStore

/// A fake Health store that keeps what it holds and a log of changes, read like HealthKit: anchored reads go through
/// the log, three changes a page; period reads go through what it holds now. A change can be made without logging it,
/// as when an anchored query never delivers a deletion: the bugs Verify is for.
private actor Health: ChangeSource {
    private(set) var held: [UUID: HealthSample] = [:]
    private var log: [(sample: HealthSample?, deleted: UUID?)] = []
    /// Called before each period read, to change Health while Verify reads.
    var beforePeriodRead: (@Sendable (isolated Health) -> Void)?
    /// Access off: reads show nothing.
    var accessOff = false
    /// Reads of this metric fail, as HealthKit's do once the iPhone locks.
    var locksAt: HealthMetric?
    struct Locked: Error {}
    /// Lower bound of readable samples, simulating limited-history Health access.
    var window = Date.distantPast

    private func shows(_ sample: HealthSample) -> Bool { !accessOff && sample.end >= window }

    func add(_ samples: [HealthSample], logged: Bool = true) {
        for sample in samples {
            held[sample.id] = sample
            if logged { log.append((sample, nil)) }
        }
    }

    func delete(_ id: UUID, logged: Bool = true) {
        held[id] = nil
        if logged { log.append((nil, id)) }
    }

    func setBeforePeriodRead(_ hook: (@Sendable (isolated Health) -> Void)?) { beforePeriodRead = hook }
    func setAccessOff(_ off: Bool) { accessOff = off }
    func limit(to start: Date) { window = start }
    func lock(at metric: HealthMetric) { locksAt = metric }

    func changes(for metric: HealthMetric, after anchor: Data?) -> SourceChanges {
        let entries = accessOff ? [] : log.enumerated().filter { ($0.element.sample?.metric ?? held[$0.element.deleted!]?.metric ?? metric) == metric
            && $0.element.sample.map(shows) ?? true }
        let offset = anchor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? -1
        let page = entries.filter { $0.offset > offset }.prefix(3)
        guard let last = page.last else { return SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false) }
        return SourceChanges(upserts: page.compactMap(\.element.sample), deletions: page.compactMap(\.element.deleted),
                             anchor: Data(String(last.offset).utf8), hasMore: entries.last!.offset > last.offset)
    }

    func changes(for metric: HealthMetric, overlapping period: DateInterval, after anchor: Data?) throws -> SourceChanges {
        if metric == locksAt { throw Locked() }
        if anchor == nil { beforePeriodRead?(self) }
        let all = held.values.filter { $0.metric == metric && shows($0) && $0.end > period.start && $0.start < period.end }
            .sorted { ($0.start, $0.id.uuidString) < ($1.start, $1.id.uuidString) }
        let offset = anchor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let end = min(offset + 3, all.count)
        return SourceChanges(upserts: Array(all[offset..<end]), deletions: [], anchor: Data(String(end).utf8), hasMore: end < all.count)
    }

    func earliestSample(of metric: HealthMetric) -> Date? {
        held.values.filter { $0.metric == metric && shows($0) }.map(\.start).min()
    }

    func earliestReadable(_ metric: HealthMetric) -> Date { window }
}

/// The last progress a run reported, from whichever thread it reports on.
private final class LastProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var last: SyncEngine.Progress?
    func set(_ progress: SyncEngine.Progress) { lock.withLock { last = progress } }
    var value: SyncEngine.Progress? { lock.withLock { last } }
}

private let october = UTCMonth.interval(UTCMonth.index(of: Date(timeIntervalSince1970: 1_791_000_000)))
private let november = UTCMonth.interval(UTCMonth.index(of: october.end))
private let both = DateInterval(start: october.start, end: november.end)

private func sample(_ metric: HealthMetric = .heartRate, at start: Date, value: Double = 60) -> HealthSample {
    HealthSample(id: UUID(), metric: metric, start: start, end: start.addingTimeInterval(60), value: value, source: "watch")
}

/// An iPhone and a Mac, paired, with the iPhone's engine sending straight into the Mac's inbox and database.
private struct Pair {
    let health = Health()
    let phone = SoftwareSigner(deviceID: UUID())
    let mac = SoftwareSigner(deviceID: UUID())
    let key = DatasetKey.generate(version: 1)
    let datasetID = UUID()
    let transport = InMemoryTransport()
    let database: HealthDatabase
    let engine: SyncEngine
    let inbox: Inbox

    init(metrics: [HealthMetric] = [.heartRate, .stepCount]) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try HealthDatabase.inMemory()
        engine = try SyncEngine(source: health, outbox: Outbox(directory: folder.appendingPathComponent("outbox")),
                                state: SyncState(file: folder.appendingPathComponent("state.json")), transport: transport,
                                sealer: EnvelopeSealer(datasetID: datasetID, key: key, signer: phone), metrics: metrics)
        inbox = try Inbox(transport: transport, keyring: Keyring(datasetID: datasetID, datasetKeys: [key],
                                                                   trustedProducers: [phone.deviceID: phone.publicKey]),
                          store: database, directory: folder.appendingPathComponent("inbox"))
    }

    /// The Mac's report, sealed by the Mac and opened by the iPhone.
    func report() async throws -> VerifyReport {
        _ = try await inbox.receive()
        let sealed = try await database.verifyReport(macID: mac.deviceID).sealed(by: EnvelopeSealer(datasetID: datasetID, key: key, signer: mac))
        return try VerifyReport(opening: sealed, keyring: Keyring(datasetID: datasetID, datasetKeys: [key],
                                                                   trustedProducers: [mac.deviceID: mac.publicKey]), macID: mac.deviceID)
    }

    func macHolds(_ id: UUID) async throws -> Bool { try await macHolds().contains(id) }

    func repair(_ report: VerifyReport) async throws -> SyncEngine.VerifyResult {
        try await engine.repair(report.differences.map { ($0.metric, $0.period) })
    }

    func macHolds() async throws -> Set<UUID> {
        var ids = Set<UUID>()
        for metric in [HealthMetric.heartRate, .stepCount] {
            ids.formUnion(try await database.samples(metric, in: DateInterval(start: .distantPast, end: .distantFuture)).map(\.id))
        }
        return ids
    }
}

@Suite struct VerifyEndToEndTests {
    @Test func aMacThatMatchesIsVerified() async throws {
        let pair = try Pair()
        // An instant exactly at a month's start, which this store, like HealthKit may, leaves out of a read starting there.
        var instant = sample(at: october.start)
        instant.end = instant.start
        await pair.health.add([instant, sample(at: november.start.addingTimeInterval(-0.001)),
                               sample(.stepCount, at: november.start), sample(at: november.start.addingTimeInterval(86_400))])
        let result = try await pair.engine.verify(both)
        #expect(result.checks == 4 && result.unsteady.isEmpty && result.unreadable.isEmpty)
        #expect(result.flush.error == nil && result.flush.remaining == 0)
        // What the run covered, as the iPhone shows it under Verify: two months of two kinds, all in 2026.
        var ledger = VerifyLedger()
        ledger.ran(result)
        #expect(ledger.covered.map { [$0.months, $0.kinds, $0.firstYear, $0.lastYear] } == [4, 2, 2026, 2026])
        let report = try await pair.report()
        #expect(report.differences.isEmpty)
        let stream = try #require(result.stream)
        #expect(Set(report.checked[stream.uuidString] ?? []) == Set(result.checked))
        let verification = try await pair.database.verification()
        #expect((verification.checkedKinds, verification.verifiedKinds) == (2, 2))
    }

    /// A missed sample is repaired automatically; a missed deletion is only listed for manual removal on the Mac.
    @Test func repairsAMissedSampleAndListsAMissedDeletion() async throws {
        let pair = try Pair()
        let kept = [sample(at: october.start.addingTimeInterval(3_600)), sample(at: november.start.addingTimeInterval(3_600))]
        let deleted = sample(at: october.start.addingTimeInterval(7_200))
        await pair.health.add(kept + [deleted, sample(.stepCount, at: november.start)])
        try await pair.engine.sync()
        _ = try await pair.inbox.receive()
        // Health deletes one sample and gains another, and the anchored query delivers neither.
        await pair.health.delete(deleted.id, logged: false)
        let unseen = sample(at: november.start.addingTimeInterval(7_200))
        await pair.health.add([unseen], logged: false)

        _ = try await pair.engine.verify(both)
        let report = try await pair.report()
        #expect(Set(report.differences.map(\.start)) == [october.start, november.start])
        #expect(report.differences.allSatisfy { $0.metric == .heartRate })

        let repaired = try await pair.repair(report)
        #expect(repaired.manifests == 2 && repaired.checks == 2)
        let after = try await pair.report()
        #expect(after.differences.isEmpty && after.notRepaired == 1, "October: the Mac has more")
        let healthHolds = Set(await pair.health.held.keys)
        #expect(try await pair.macHolds() == healthHolds.union([deleted.id]), "the missed sample added, nothing removed")
        let differing = try #require(try await pair.database.verification().differences.first)
        #expect(differing.period == october && differing.extras == 1)
        #expect(try await pair.database.verification().verifiedKinds == 1)

        #expect(try await pair.database.removeShown(of: .heartRate, in: october) == 1)
        #expect(try await pair.macHolds() == healthHolds)
        #expect(try await pair.database.verification().verifiedKinds == 2)
        #expect(try await pair.report().notRepaired == 0)
    }

    @Test func aDifferenceIsRepairedOnceEvenIfTheReportArrivesTwice() async throws {
        let pair = try Pair()
        let deleted = sample(at: october.start.addingTimeInterval(60))
        await pair.health.add([deleted, sample(at: november.start)])
        try await pair.engine.sync()
        await pair.health.delete(deleted.id, logged: false)
        _ = try await pair.engine.verify(both)
        let report = try await pair.report()
        var ledger = VerifyLedger()
        let differences = ledger.take(report)
        #expect(differences.count == 1)
        let repaired = try await pair.repair(report)
        ledger.finished(differences[0], with: repaired)
        #expect(ledger.take(report).isEmpty, "the same report again")
    }

    @Test func leavesAMetricThatKeepsChangingForNextTime() async throws {
        let pair = try Pair(metrics: [.heartRate])
        await pair.health.add([sample(at: october.start)])
        await pair.health.setBeforePeriodRead { health in health.add([sample(at: november.start.addingTimeInterval(.random(in: 0..<86_400)))]) }
        let result = try await pair.engine.verify(both)
        #expect(result.unsteady == [.heartRate] && result.checks == 0)
        #expect(try await pair.report().differences.isEmpty)
    }

    @Test func aMetricThatChangesOnceIsSentThenChecked() async throws {
        let pair = try Pair(metrics: [.heartRate])
        await pair.health.add([sample(at: october.start)])
        await pair.health.setBeforePeriodRead { health in
            health.add([sample(at: november.start)])
            health.setBeforePeriodRead(nil)
        }
        let result = try await pair.engine.verify(both)
        #expect(result.unsteady.isEmpty && result.checks == 2)
        #expect(try await pair.report().differences.isEmpty)
    }

    /// HealthKit shows nothing of a type whose access is off. That mustn't read as "Health deleted everything".
    @Test func neverChecksOrEmptiesAKindHealthShowsNothingOf() async throws {
        let pair = try Pair(metrics: [.heartRate])
        await pair.health.add([sample(at: october.start), sample(at: november.start)])
        try await pair.engine.sync()
        _ = try await pair.inbox.receive()
        await pair.health.setAccessOff(true)
        let result = try await pair.engine.verify(both)
        #expect(result.unreadable == [.heartRate] && result.checks == 0)
        let repaired = try await pair.engine.repair([(.heartRate, october)])
        #expect(repaired.manifests == 0 && repaired.unreadable == [.heartRate])
        _ = try await pair.inbox.receive()
        #expect(try await pair.macHolds().count == 2)
    }

    @Test func anEmptyMonthBesideOthersIsTheTruth() async throws {
        let pair = try Pair(metrics: [.heartRate])
        let gone = sample(at: october.start.addingTimeInterval(60))
        await pair.health.add([sample(at: october.start.addingTimeInterval(-86_400)), gone, sample(at: november.start)])
        try await pair.engine.sync()
        await pair.health.delete(gone.id, logged: false)
        _ = try await pair.engine.verify(both)
        let report = try await pair.report()
        #expect(report.differences.map(\.start) == [october.start])
        _ = try await pair.repair(report)
        #expect(try await pair.report().differences.isEmpty)
        #expect(try await pair.macHolds().count == 3, "nothing removed")
        #expect(try await pair.database.verification().differences.first?.extras == 1, "the empty month's sample is listed")
    }

    /// With access limited to recent history, older months outside the readable window read as empty
    /// and must be neither verified nor repaired.
    @Test func neverChecksOrEmptiesMonthsOutsideTheReadableWindow() async throws {
        let pair = try Pair(metrics: [.heartRate])
        let older = sample(at: october.start.addingTimeInterval(86_400))
        await pair.health.add([older, sample(at: october.start.addingTimeInterval(20 * 86_400)), sample(at: november.start.addingTimeInterval(60))])
        try await pair.engine.sync()
        _ = try await pair.inbox.receive()
        // Limited from the middle of October: October isn't readable in full.
        await pair.health.limit(to: october.start.addingTimeInterval(10 * 86_400))
        let result = try await pair.engine.verify(both)
        #expect(result.checks == 1, "November only")
        #expect(try await pair.report().differences.isEmpty)
        let repaired = try await pair.engine.repair([(.heartRate, october)])
        #expect(repaired.manifests == 0 && repaired.unreadable == [.heartRate])
        _ = try await pair.inbox.receive()
        #expect(try await pair.macHolds(older.id))
    }

    /// Access can change after a check, even while its repair reads: the repair looks again once it has read.
    @Test func aWindowThatNarrowsDuringARepairStopsIt() async throws {
        let pair = try Pair(metrics: [.heartRate])
        let older = sample(at: october.start.addingTimeInterval(86_400)), gone = sample(at: october.start.addingTimeInterval(2 * 86_400))
        await pair.health.add([older, gone, sample(at: october.start.addingTimeInterval(20 * 86_400)), sample(at: november.start.addingTimeInterval(60))])
        try await pair.engine.sync()
        await pair.health.delete(gone.id, logged: false)
        _ = try await pair.engine.verify(both)
        let report = try await pair.report()
        #expect(report.differences.map(\.start) == [october.start])
        await pair.health.setBeforePeriodRead { health in
            health.limit(to: october.start.addingTimeInterval(10 * 86_400))
            health.setBeforePeriodRead(nil)
        }
        let repaired = try await pair.repair(report)
        #expect(repaired.manifests == 0 && repaired.unreadable == [.heartRate])
        _ = try await pair.inbox.receive()
        #expect(try await pair.macHolds(older.id))
    }

    /// If Health data changes while a repair reads a period, no manifest is sent (to avoid omitting newly added samples);
    /// the repair retries and defers the period if it remains unsteady.
    @Test func aRepairWaitsForASteadyRead() async throws {
        let pair = try Pair(metrics: [.heartRate])
        let kept = sample(at: october.start.addingTimeInterval(60)), gone = sample(at: october.start.addingTimeInterval(120))
        await pair.health.add([kept, gone, sample(at: november.start)])
        try await pair.engine.sync()
        await pair.health.delete(gone.id, logged: false)
        _ = try await pair.engine.verify(both)
        let report = try await pair.report()
        await pair.health.setBeforePeriodRead { health in health.add([sample(at: october.start.addingTimeInterval(.random(in: 0..<86_400)))]) }
        let unsteady = try await pair.repair(report)
        #expect(unsteady.manifests == 0 && unsteady.unsteady == [.heartRate])
        _ = try await pair.inbox.receive()
        #expect(try await pair.macHolds(gone.id), "nothing removed")

        await pair.health.setBeforePeriodRead { health in
            health.add([sample(at: october.start.addingTimeInterval(300))])
            health.setBeforePeriodRead(nil)
        }
        let steady = try await pair.repair(report)
        #expect(steady.manifests == 1 && steady.unsteady.isEmpty)
        _ = try await pair.inbox.receive()
        #expect(try await pair.macHolds() == Set(await pair.health.held.keys).union([gone.id]))
        #expect(try await pair.database.verification().differences.first?.extras == 1)
    }

    /// If the earliest month's samples were deleted in Health without reaching the Mac, verifying everything
    /// still checks back to the earliest synced date, but repair will not clear months before Health's current earliest sample.
    @Test func everythingChecksOlderMonthsOnlyTheMacStillHolds() async throws {
        let pair = try Pair(metrics: [.heartRate])
        let gone = sample(at: october.start.addingTimeInterval(60))
        await pair.health.add([gone, sample(at: november.start.addingTimeInterval(60))])
        try await pair.engine.sync()
        await pair.health.delete(gone.id, logged: false)
        let everything = DateInterval(start: .distantPast, end: november.end)
        #expect(try await pair.engine.verify(everything).checks == 1, "without a bound, October goes unchecked")
        #expect(try await pair.engine.verify(everything, since: gone.start).checks == 2)
        let report = try await pair.report()
        #expect(report.differences.map(\.start) == [october.start])
        #expect(report.holdsSince == gone.start)
        let repaired = try await pair.repair(report)
        #expect(repaired.manifests == 0 && repaired.unreadable == [.heartRate])
        _ = try await pair.inbox.receive()
        #expect(try await pair.macHolds(gone.id))
    }

    /// A verify cut short (the iPhone locked) has still sent the checks it made, and its progress says when, so the
    /// iPhone asks the Mac about them.
    @Test func aVerifyCutShortStillKnowsItsChecks() async throws {
        let pair = try Pair()
        await pair.health.add([sample(at: october.start.addingTimeInterval(60)), sample(.stepCount, at: november.start)])
        await pair.health.lock(at: .stepCount)
        let last = LastProgress()
        await #expect(throws: (any Error).self) { try await pair.engine.verify(both) { last.set($0) } }
        let made = try #require(last.value?.checked)
        #expect(!made.isEmpty)
        let report = try await pair.report()
        #expect(Set(made).isSubset(of: report.checked[try #require(last.value?.stream).uuidString] ?? []))
    }

    @Test func anEmptyRangeChecksTheMonthItStartsIn() async throws {
        let pair = try Pair(metrics: [.heartRate])
        await pair.health.add([sample(at: october.start.addingTimeInterval(60))])
        #expect(try await pair.engine.verify(DateInterval(start: october.start, duration: 0)).checks == 1)
    }

    @Test func everythingStartsAtEachKindsFirstMonth() async throws {
        let pair = try Pair()
        await pair.health.add([sample(at: october.start), sample(.stepCount, at: november.start)])
        let result = try await pair.engine.verify(DateInterval(start: .distantPast, end: november.end))
        #expect(result.checks == 3, "heart rate October and November, steps November")
    }

    /// Verify sends what changed since the last sync before it reads, so it moves the anchors like a sync.
    @Test func sendsWhatChangedFirst() async throws {
        let pair = try Pair(metrics: [.heartRate])
        let new = sample(at: november.start)
        await pair.health.add([new])
        _ = try await pair.engine.verify(both)
        _ = try await pair.inbox.receive()
        #expect(try await pair.macHolds() == [new.id])
        #expect(try await pair.report().differences.isEmpty)
    }
}
