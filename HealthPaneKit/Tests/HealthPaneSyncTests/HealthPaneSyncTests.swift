import Foundation
#if canImport(Darwin)
import Darwin
#endif
import HealthPaneSecurity
import Testing
@testable import HealthPaneSync

private func sample(_ metric: HealthMetric = .heartRate, value: Double = 60, at seconds: TimeInterval = 0) -> HealthSample {
    let start = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
    return HealthSample(id: UUID(), metric: metric, start: start, end: start, value: value, source: "com.apple.health")
}

private let testStream = UUID()

private func batch(
    _ sequence: UInt64,
    upserts: [HealthSample] = [],
    deletions: [UUID] = [],
    stream: UUID = testStream,
    at seconds: TimeInterval = 0
) -> ChangeBatch {
    ChangeBatch(
        streamID: stream,
        sequence: sequence,
        deviceID: "iphone-1",
        createdAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
        upserts: upserts,
        deletions: deletions
    )
}

extension Inbox.ReceiveResult {
    /// What became of the envelopes, without the counts kept for the diagnostics log.
    var outcomes: Inbox.ReceiveResult {
        Inbox.ReceiveResult(applied: applied, held: held, rejected: rejected)
    }
}

/// The keys of one paired iPhone and Mac, shared by every test.
private let iPhone = SoftwareSigner(deviceID: UUID())
private let datasetKey = DatasetKey.generate(version: 1)
private let sealer = EnvelopeSealer(datasetID: UUID(), key: datasetKey, signer: iPhone)
private let keyring = Keyring(
    datasetID: sealer.datasetID,
    datasetKeys: [datasetKey],
    trustedProducers: [iPhone.deviceID: iPhone.publicKey]
)

private func sealed(_ batch: ChangeBatch) throws -> SealedEnvelope {
    try sealer.seal(batch)
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Everything an engine needs, stored under one temporary folder so a test can "restart" it.
private struct Fixture {
    let directory: URL
    let transport: any SyncTransport

    init(transport: any SyncTransport = InMemoryTransport()) throws {
        directory = try temporaryDirectory()
        self.transport = transport
    }

    func outbox() throws -> Outbox { try Outbox(directory: directory.appendingPathComponent("outbox")) }
    func state() throws -> SyncState { try SyncState(file: directory.appendingPathComponent("state.json")) }

    /// What the Mac would get: every envelope on the transport, opened.
    func sentBatches() async throws -> [ChangeBatch] {
        let opener = EnvelopeOpener(keyring: keyring)
        return try await transport.pull(after: nil).envelopes.map { try opener.openBatch(SealedEnvelope(encoded: $0)) }
    }

    func engine(_ source: any ChangeSource, metrics: [HealthMetric] = [.heartRate], now: TimeInterval = 100) throws -> SyncEngine {
        try SyncEngine(
            source: source,
            outbox: outbox(),
            state: state(),
            transport: transport,
            sealer: sealer,
            metrics: metrics,
            now: { Date(timeIntervalSince1970: now) }
        )
    }
}

/// A fake Health store that hands out a fixed list of pages, one per call, per metric.
private actor FakeSource: ChangeSource {
    private var pages: [HealthMetric: [SourceChanges]]
    private(set) var anchorsSeen: [HealthMetric: [Data?]] = [:]

    init(_ pages: [HealthMetric: [SourceChanges]] = [:]) {
        self.pages = pages
    }

    func changes(for metric: HealthMetric, after anchor: Data?) -> SourceChanges {
        anchorsSeen[metric, default: []].append(anchor)
        guard var remaining = pages[metric], !remaining.isEmpty else {
            return SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false)
        }
        let page = remaining.removeFirst()
        pages[metric] = remaining
        return page
    }
}

/// A fake Health store holding a fixed history per metric, read like HealthKit: oldest first, two samples a page,
/// anchored by how many have been read, from any anchor as often as asked. The first page also has a deletion.
private actor ListSource: ChangeSource {
    let history: [HealthMetric: [HealthSample]]
    let deleted = UUID()
    private(set) var anchorsSeen: [HealthMetric: [Data?]] = [:]

    init(_ history: [HealthMetric: [HealthSample]]) {
        self.history = history
    }

    func forgetAnchorsSeen() {
        anchorsSeen = [:]
    }

    func changes(for metric: HealthMetric, after anchor: Data?) -> SourceChanges {
        anchorsSeen[metric, default: []].append(anchor)
        let all = history[metric] ?? []
        let offset = anchor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        guard offset < all.count else { return SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false) }
        let end = min(offset + 2, all.count)
        return SourceChanges(upserts: Array(all[offset..<end]), deletions: offset == 0 ? [deleted] : [],
                             anchor: Data(String(end).utf8), hasMore: end < all.count)
    }
}

/// A source whose reads always fail, like HealthKit while the phone is locked.
private struct LockedSource: ChangeSource {
    struct Locked: Error {}
    func changes(for metric: HealthMetric, after anchor: Data?) throws -> SourceChanges { throw Locked() }
}

/// A source that takes a moment to answer and records how many reads overlap.
private actor SlowSource: ChangeSource {
    private var active = 0
    private var reads = 0
    private(set) var mostAtOnce = 0
    private(set) var anchorsSeen: [Data?] = []

    func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        anchorsSeen.append(anchor)
        active += 1
        mostAtOnce = max(mostAtOnce, active)
        try await Task.sleep(for: .milliseconds(20))
        active -= 1
        reads += 1
        return SourceChanges(upserts: [sample(at: Double(reads))], deletions: [], anchor: Data(String(reads).utf8), hasMore: false)
    }
}

/// A transport that fails the first `failures` pushes, then behaves like `InMemoryTransport`.
private actor FlakyTransport: SyncTransport {
    struct Offline: Error {}
    private var failures: Int
    private(set) var attempts = 0
    let inner = InMemoryTransport()

    init(failures: Int) {
        self.failures = failures
    }

    func push(_ envelope: SealedEnvelope) async throws {
        attempts += 1
        if failures > 0 {
            failures -= 1
            throw Offline()
        }
        await inner.push(envelope)
    }

    func pull(after cursor: SyncCursor?) async -> PullResult {
        await inner.pull(after: cursor)
    }
}

/// A transport whose first push hangs until `release()`, to make flushes overlap.
private actor HeldTransport: SyncTransport {
    private var calls = 0
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var completed: [UUID] = []

    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        held?.resume()
        held = nil
    }

    func push(_ envelope: SealedEnvelope) async {
        calls += 1
        if calls == 1 {
            await withCheckedContinuation { continuation in
                held = continuation
                waiter?.resume()
                waiter = nil
            }
        }
        completed.append(envelope.header.batchID)
    }

    func pull(after cursor: SyncCursor?) -> PullResult { PullResult(envelopes: [], cursor: nil, hasMore: false) }
}

@Suite struct BatchCodecTests {
    @Test func roundTripsABatch() throws {
        let original = batch(7, upserts: [sample(), sample(.sleepAnalysis, value: 3)], deletions: [UUID()], at: 0.123)
        #expect(try BatchCodec.decode(BatchCodec.encode(original)) == original)
    }

    @Test func roundTripsAWorkout() throws {
        var run = sample(.workout, value: 32)
        run.workout = Workout(activityType: 37, energy: 340, distance: 5_200)
        #expect(try BatchCodec.decode(BatchCodec.encode(batch(1, upserts: [run]))).upserts == [run])
    }

    /// Older readers ignore keys they don't know, so a sample without a workout must encode exactly as before.
    @Test func leavesOutTheWorkoutKeyWhenThereIsNone() throws {
        let json = try #require(JSONSerialization.jsonObject(with: BatchCodec.encode(batch(1, upserts: [sample()]))) as? [String: Any])
        let upsert = try #require((json["upserts"] as? [[String: Any]])?.first)
        #expect(upsert["workout"] == nil)
    }

    @Test func roundTripsEveryKind() throws {
        var dose = sample(.medicationDoseEvent, value: 2)
        dose.medicationDose = MedicationDose(medication: "c0ffee", status: "taken", quantity: 2, unit: "count",
                                             scheduledDate: Date(timeIntervalSince1970: 1_800_000_000))
        let ibuprofen = Medication(conceptIdentifier: "c0ffee", name: "Ibuprofen 200 mg", nickname: "Ibu",
                                   form: "tablet", isArchived: false, hasSchedule: true)
        let listed = HealthSample(id: ibuprofen.sampleID, metric: .medication, start: .init(timeIntervalSince1970: 0),
                                  end: .init(timeIntervalSince1970: 0), value: 0, medication: ibuprofen)
        let skipped = HealthSample(id: UUID(), metric: .medicationDoseEvent, start: .init(timeIntervalSince1970: 60),
                                   end: .init(timeIntervalSince1970: 60), value: 0,
                                   medicationDose: MedicationDose(medication: "c0ffee", status: "skipped"))
        let upserts = [sample(), sample(.headache, value: 3), sample(.bodyTemperature, value: 36.8), dose, listed, skipped]
        #expect(try BatchCodec.decode(BatchCodec.encode(batch(1, upserts: upserts))).upserts == upserts)
    }

    /// A batch written before the new payloads existed, exactly as the format document shows it, still decodes.
    @Test func decodesABatchFromBeforeThePayloads() throws {
        let legacy = Data("""
            {"version": 1, "id": "6F1C2D1E-0B7A-4E7B-9C2F-3D7C1B2A9E10", "streamID": "A0B1C2D3-E4F5-4A6B-8C7D-9E0F1A2B3C4D",
             "sequence": 42, "deviceID": "7A41C0DE-5B6A-4C3D-9E8F-1A2B3C4D5E6F", "createdAt": 1793650000123,
             "upserts": [{"id": "0E9F3B7C-2A55-4C1D-8E3B-5A6F7C8D9E01", "metric": "heartRate", "start": 1793649940000,
                          "end": 1793649940000, "value": 62, "source": "com.apple.health.8A1B"},
                         {"id": "1E9F3B7C-2A55-4C1D-8E3B-5A6F7C8D9E01", "metric": "workout", "start": 0, "end": 60000,
                          "value": 1, "workout": {"activityType": 37}}],
             "deletions": ["5B2C3D4E-1F2A-4B3C-9D8E-7F6A5B4C3D2E"]}
            """.utf8)
        let decoded = try BatchCodec.decode(legacy)
        #expect(decoded.upserts.map(\.metric) == [.heartRate, .workout])
        #expect(decoded.upserts[1].workout == Workout(activityType: 37))
        #expect(decoded.upserts.allSatisfy { $0.medicationDose == nil && $0.medication == nil })
        #expect(decoded.unsupportedSampleCount == 0)
    }

    /// Version 1 sent stand hours as 1 stood / 0 idle and mindful sessions as minutes.
    @Test func convertsVersion1CategoryValuesToHealthKits() throws {
        var old = batch(1, upserts: [sample(.appleStandHour, value: 1), sample(.appleStandHour, value: 0),
                                     sample(.mindfulSession, value: 12), sample(.headache, value: 3)])
        old.version = 1
        let decoded = try BatchCodec.decode(BatchCodec.encode(old))
        #expect(decoded.upserts.map(\.value) == [0, 1, 0, 3], "stood is HealthKit's 0; other metrics untouched")
    }

    /// Re-encoding a decoded version 1 batch uses the current version so category value conversion is idempotent.
    @Test func convertsVersion1BatchesOnlyOnce() throws {
        var old = batch(1, upserts: [sample(.appleStandHour, value: 1)])
        old.version = 1
        let decoded = try BatchCodec.decode(BatchCodec.encode(old))
        #expect(decoded.version == 3, "a batch without a roster is version 3")
        #expect(try BatchCodec.decode(BatchCodec.encode(decoded)).upserts.map(\.value) == [0], "still stood")
    }

    @Test func passesCurrentCategoryValuesThrough() throws {
        let current = batch(1, upserts: [sample(.appleStandHour, value: 1), sample(.appleStandHour, value: 0)])
        #expect(current.version >= 2)
        #expect(try BatchCodec.decode(BatchCodec.encode(current)).upserts.map(\.value) == [1, 0])
    }

    @Test func leavesOutEveryMissingPayload() throws {
        let json = String(decoding: try BatchCodec.encode(batch(1, upserts: [sample()])), as: UTF8.self)
        #expect(!json.contains("workout") && !json.contains("medication"))
    }

    @Test func givesAMedicationTheSameIDEveryTime() {
        func medication(_ concept: String) -> Medication {
            Medication(conceptIdentifier: concept, name: "Name", form: "tablet", isArchived: false, hasSchedule: false)
        }
        var archived = medication("a")
        archived.isArchived = true
        archived.name = "Renamed"
        #expect(medication("a").sampleID == archived.sampleID, "made from the concept alone")
        #expect(medication("a").sampleID != medication("b").sampleID)
        #expect(medication("a").sampleID.uuidString.dropFirst(14).first == "8", "a version 8 UUID")
    }

    @Test func rejectsBatchesFromANewerVersion() throws {
        var newer = batch(1)
        newer.version = ChangeBatch.currentVersion + 1
        #expect(throws: BatchCodec.DecodingError.unsupportedVersion(newer.version)) {
            try BatchCodec.decode(BatchCodec.encode(newer))
        }
    }

    @Test func checksTheVersionBeforeTheRestOfTheLayout() throws {
        let future = Data(#"{"version": 99, "somethingNew": true}"#.utf8)
        #expect(throws: BatchCodec.DecodingError.unsupportedVersion(99)) {
            try BatchCodec.decode(future)
        }
    }

    @Test func skipsUnknownMetricsButKeepsTheRestOfTheBatch() throws {
        let known = sample()
        let deleted = UUID()
        var json = try #require(JSONSerialization.jsonObject(with: BatchCodec.encode(batch(1, upserts: [known], deletions: [deleted]))) as? [String: Any])
        var upserts = try #require(json["upserts"] as? [[String: Any]])
        var future = upserts[0]
        future["id"] = UUID().uuidString
        future["metric"] = "futureMetric"
        upserts.append(future)
        json["upserts"] = upserts

        let decoded = try BatchCodec.decode(JSONSerialization.data(withJSONObject: json))

        #expect(decoded.upserts == [known])
        #expect(decoded.deletions == [deleted])
        #expect(decoded.unsupportedSampleCount == 1)
    }
}

@Suite struct OutboxTests {
    @Test func keepsBatchesInSequenceOrderAcrossReopens() async throws {
        let fixture = try Fixture()
        let first = batch(9, upserts: [sample()])
        let second = batch(10, upserts: [sample()])

        try await fixture.outbox().enqueue(sealed(second))
        let firstEnvelope = try sealed(first)
        try await fixture.outbox().enqueue(firstEnvelope)

        let reopened = try fixture.outbox()
        #expect(try await reopened.pending().map(\.header.batchID) == [first.id, second.id])
        #expect(try await reopened.oldest() == firstEnvelope, "the stored bytes are resent unchanged")

        try await reopened.remove(firstEnvelope)
        #expect(try await reopened.pending().map(\.header.batchID) == [second.id])
    }

    #if canImport(Darwin)
    /// Repeated outbox inspections must not accumulate autoreleased Foundation objects across async hops.
    @Test func lookingAtTheQueueAgainAndAgainLeavesNoMemoryBehind() async throws {
        let outbox = try Outbox(directory: temporaryDirectory())
        for sequence in 1...200 { try await outbox.enqueue(sealed(batch(UInt64(sequence)))) }
        let before = footprint()
        for _ in 0..<200 { _ = try await outbox.count() }
        #expect(footprint() - before < 100_000_000, "it grew by \((footprint() - before) / 1_000_000) MB")
    }
    #endif
}

#if canImport(Darwin)
/// The process's physical footprint, the memory figure Activity Monitor shows.
private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return Int(info.phys_footprint)
}
#endif

@Suite struct SyncStateTests {
    @Test func sequenceNumbersSurviveRestarts() async throws {
        let fixture = try Fixture()
        let first = try fixture.state()
        #expect(try await first.nextSequence() == 1)
        #expect(try await first.nextSequence() == 2)

        let restarted = try fixture.state()
        #expect(try await restarted.nextSequence() == 3)
        #expect(await restarted.streamID == first.streamID)
    }

    @Test func aFailedWriteLeavesTheStateUnchanged() async throws {
        let missingFolder = try temporaryDirectory().appendingPathComponent("missing/state.json")
        let state = try SyncState(file: missingFolder)

        await #expect(throws: (any Error).self) { try await state.save(Data("new".utf8), for: .heartRate) }
        await #expect(throws: (any Error).self) { try await state.nextSequence() }

        #expect(await state.anchor(for: .heartRate) == nil)
    }

    @Test func savingTheSameAnchorAgainWritesNothing() async throws {
        let file = try temporaryDirectory().appendingPathComponent("state.json")
        let state = try SyncState(file: file)
        let anchorFile = SyncState.anchorFolder(next: file, stream: await state.streamID).appendingPathComponent("heartRate")
        try await state.save(Data("a1".utf8), for: .heartRate)
        try FileManager.default.removeItem(at: anchorFile)

        try await state.save(Data("a1".utf8), for: .heartRate)
        #expect(!FileManager.default.fileExists(atPath: anchorFile.path))
        try await state.save(Data("a2".utf8), for: .heartRate)
        #expect(FileManager.default.fileExists(atPath: anchorFile.path))
    }

    /// A page with no changes saves its anchor without reserving a batch. On a fresh state that must still
    /// save the stream, or reopening starts a new one and the anchor is lost.
    @Test func anAnchorSavedBeforeAnyBatchSurvivesReopening() async throws {
        let fixture = try Fixture()
        let first = try fixture.state()
        try await first.save(Data("a1".utf8), for: .heartRate)

        let reopened = try fixture.state()
        #expect(await reopened.streamID == first.streamID)
        #expect(await reopened.anchor(for: .heartRate) == Data("a1".utf8))
    }

    /// Reserving a sequence number and saving one anchor must not rewrite unrelated metrics' anchors.
    @Test func aBatchWritesOnlyItsNumberAndItsAnchor() async throws {
        let file = try temporaryDirectory().appendingPathComponent("state.json")
        let state = try SyncState(file: file)
        let realSized = Data(repeating: 0xA5, count: 417)
        for metric in HealthMetric.allCases { try await state.save(realSized, for: metric) }

        _ = try await state.reserveBatch(at: Date())
        try await state.save(Data(repeating: 0x5A, count: 417), for: .heartRate)

        let anchorFile = SyncState.anchorFolder(next: file, stream: await state.streamID).appendingPathComponent("heartRate")
        #expect(try Data(contentsOf: file).count < 200)
        #expect(try Data(contentsOf: anchorFile).count == 417)
        let restarted = try SyncState(file: file)
        #expect(await restarted.anchor(for: .heartRate) == Data(repeating: 0x5A, count: 417))
        #expect(await restarted.anchor(for: .stepCount) == realSized)
    }

    /// Version 1 kept every anchor in `state.json`. Opening one keeps the stream, its numbering and every anchor,
    /// including one for a type this version doesn't know.
    @Test(arguments: [true, false]) func convertsAVersion1File(withCreatedAt: Bool) async throws {
        let file = try temporaryDirectory().appendingPathComponent("state.json")
        let stream = UUID()
        let createdAt = withCreatedAt ? #""lastCreatedAt":1000,"# : ""
        let anchors = #""anchors":{"heartRate":"aGVhcnQ=","futureType":"bmV3"}"#
        try Data(#"{"streamID":"\#(stream.uuidString)","lastSequence":41,\#(createdAt)\#(anchors)}"#.utf8).write(to: file)

        let state = try SyncState(file: file)
        #expect(await state.streamID == stream)
        #expect(await state.anchor(for: .heartRate) == Data("heart".utf8))
        #expect(await state.anchor(for: HealthMetric(rawValue: "futureType")) == Data("new".utf8))
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("anchors"))

        // A clock that went back still doesn't move the next batch's time before the last one's.
        let next = try await state.reserveBatch(at: Date(timeIntervalSinceReferenceDate: 10))
        #expect(next.sequence == 42)
        #expect(next.createdAt == Date(timeIntervalSinceReferenceDate: withCreatedAt ? 1000 : 10))

        let restarted = try SyncState(file: file)
        #expect(await restarted.anchor(for: .heartRate) == Data("heart".utf8))
        #expect(try await restarted.nextSequence() == 43)
    }

    /// Starting over deletes `state.json`. Even if the anchors stay behind, the new stream must read
    /// everything again, not carry on from the old stream's anchors.
    @Test func aNewStreamSeesNoAnchorsFromAnEarlierOne() async throws {
        let file = try temporaryDirectory().appendingPathComponent("state.json")
        let first = try SyncState(file: file)
        _ = try await first.nextSequence()
        try await first.save(Data("old".utf8), for: .heartRate)
        try FileManager.default.removeItem(at: file)

        let second = try SyncState(file: file)
        #expect(await second.streamID != first.streamID)
        #expect(await second.anchor(for: .heartRate) == nil)
    }

    @Test func refusesToStartOverWhenTheFileIsCorrupt() throws {
        let file = try temporaryDirectory().appendingPathComponent("state.json")
        try Data("not json".utf8).write(to: file)
        #expect(throws: SyncState.LoadError.self) { try SyncState(file: file) }
    }
}

@Suite struct InMemoryTransportTests {
    @Test func pagesThroughEnvelopesAndIgnoresDuplicates() async throws {
        let transport = InMemoryTransport(pageSize: 2)
        let envelopes = try (1...3).map { try sealed(batch(UInt64($0))) }
        for envelope in envelopes { await transport.push(envelope) }
        await transport.push(envelopes[0])

        let firstPage = await transport.pull(after: nil)
        #expect(firstPage.envelopes == envelopes[0..<2].map(\.encoded))
        #expect(firstPage.hasMore)

        let secondPage = await transport.pull(after: firstPage.cursor)
        #expect(secondPage.envelopes == [envelopes[2].encoded])
        #expect(!secondPage.hasMore)
    }
}

@Suite struct ReplicaTests {
    @Test func endsTheSameWhateverTheOrderOrRepeats() {
        let kept = sample(at: 0)
        let removed = sample(at: 60)
        let first = batch(1, upserts: [kept, removed])
        let second = batch(2, deletions: [removed.id])

        var inOrder = Replica()
        [first, second].forEach { inOrder.apply($0) }

        var shuffled = Replica()
        [second, first, first, second].forEach { shuffled.apply($0) }

        #expect(inOrder.samples == [kept.id: kept])
        #expect(shuffled == inOrder)
    }

    @Test func aNewStreamOverridesAnOldOne() {
        let old = sample()
        var updated = old
        updated.value = 75

        var replica = Replica()
        replica.apply(batch(500, upserts: [old], stream: UUID(), at: 0))
        replica.apply(batch(1, upserts: [updated], stream: UUID(), at: 60))

        #expect(replica.samples[old.id]?.value == 75)
    }

    @Test func crossStreamClockRollbackStillConverges() {
        let id = UUID(), a = UUID(), b = UUID()
        let original = HealthSample(id: id, metric: .heartRate, start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 0), value: 60)
        var replacement = original
        replacement.value = 80
        let batches = [
            ChangeBatch(streamID: a, sequence: 1, deviceID: "phone", createdAt: Date(timeIntervalSince1970: 100), upserts: [original], deletions: []),
            ChangeBatch(streamID: a, sequence: 2, deviceID: "phone", createdAt: Date(timeIntervalSince1970: 10), upserts: [], deletions: [id]),
            ChangeBatch(streamID: b, sequence: 1, deviceID: "phone", createdAt: Date(timeIntervalSince1970: 50), upserts: [replacement], deletions: []),
        ]
        var first = Replica(), second = Replica()
        for i in [0, 1, 2] { first.apply(batches[i]) }
        for i in [2, 0, 1] { second.apply(batches[i]) }
        #expect(first.samples == second.samples)
    }
}

/// A source that notes how many envelopes the Mac already has each time it is read, then reads `inner`.
private actor WatchedSource: ChangeSource {
    let inner: any ChangeSource
    let transport: any SyncTransport
    private(set) var sentBeforeEachRead: [Int] = []

    init(_ inner: any ChangeSource, watching transport: any SyncTransport) {
        self.inner = inner
        self.transport = transport
    }

    func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        sentBeforeEachRead.append(try await transport.pull(after: nil).envelopes.count)
        return try await inner.changes(for: metric, after: anchor)
    }
}

/// A source that reads `inner` but fails for `locked`, like a phone that locks partway through a sync.
private struct PartlyLockedSource: ChangeSource {
    let inner: FakeSource
    let locked: HealthMetric

    func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        if metric == locked { throw LockedSource.Locked() }
        return await inner.changes(for: metric, after: anchor)
    }
}

/// Collects what a sync reports, from whatever thread it reports on.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [SyncEngine.Progress] = []
    var all: [SyncEngine.Progress] { lock.withLock { entries } }
    func append(_ progress: SyncEngine.Progress) { lock.withLock { entries.append(progress) } }
}

/// `count` pages of one sample each, anchored "1", "2"…
private func pages(_ count: Int, _ metric: HealthMetric = .heartRate) -> [SourceChanges] {
    (1...count).map { page in
        SourceChanges(upserts: [sample(metric, at: Double(page))], deletions: [], anchor: Data(String(page).utf8), hasMore: page < count)
    }
}

@Suite struct SyncEngineTests {
    @Test func readsAllPagesSendsThemAndRemembersTheAnchor() async throws {
        let fixture = try Fixture()
        let deleted = UUID()
        let source = FakeSource([
            .heartRate: [
                SourceChanges(upserts: [sample(at: 0)], deletions: [], anchor: Data("a1".utf8), hasMore: true),
                SourceChanges(upserts: [sample(at: 60)], deletions: [deleted], anchor: Data("a2".utf8), hasMore: false),
            ],
        ])

        let result = try await fixture.engine(source).sync()

        #expect(result.sent == 2 && result.remaining == 0 && result.error == nil)
        let sent = try await fixture.sentBatches()
        #expect(sent.map(\.sequence) == [1, 2])
        #expect(sent[1].deletions == [deleted])
        #expect(await source.anchorsSeen[.heartRate] == [nil, Data("a1".utf8)])
        #expect(try await fixture.state().anchor(for: .heartRate) == Data("a2".utf8))
    }

    @Test func sequenceKeepsGrowingAfterTheQueueDrainsAndTheClockMovesBack() async throws {
        let fixture = try Fixture()
        let original = sample()
        let upsert = FakeSource([.heartRate: [SourceChanges(upserts: [original], deletions: [], anchor: Data("a1".utf8), hasMore: false)]])
        try await fixture.engine(upsert, now: 1_000).sync()
        #expect(try await fixture.outbox().pending().isEmpty)

        let deletion = FakeSource([.heartRate: [SourceChanges(upserts: [], deletions: [original.id], anchor: Data("a2".utf8), hasMore: false)]])
        try await fixture.engine(deletion, now: 10).sync()

        let sent = try await fixture.sentBatches()
        #expect(sent.map(\.sequence) == [1, 2])
        var replica = Replica()
        sent.reversed().forEach { replica.apply($0) }
        #expect(replica.samples.isEmpty, "the deletion wins even if the batches arrive out of order")
    }

    @Test func keepsUnsentBatchesWhenTheTransportFails() async throws {
        // A sync tries twice: as it reads, and once more at the end.
        let fixture = try Fixture(transport: FlakyTransport(failures: 2))
        let source = FakeSource([.stepCount: [SourceChanges(upserts: [sample(.stepCount, value: 120)], deletions: [], anchor: Data("s1".utf8), hasMore: false)]])
        let engine = try fixture.engine(source, metrics: [.stepCount])

        let failed = try await engine.sync()
        #expect(failed.sent == 0 && failed.remaining == 1 && failed.error != nil)

        let retried = try await engine.sync()
        #expect(retried.sent == 1 && retried.error == nil)
        #expect(try await fixture.outbox().pending().isEmpty)
        #expect(try await fixture.sentBatches().count == 1)
    }

    @Test func sendsTheBacklogEvenWhenHealthDataCantBeRead() async throws {
        let fixture = try Fixture()
        try await fixture.outbox().enqueue(sealed(batch(1, upserts: [sample()])))

        await #expect(throws: LockedSource.Locked.self) { try await fixture.engine(LockedSource()).sync() }

        #expect(try await fixture.sentBatches().count == 1)
        #expect(try await fixture.outbox().pending().isEmpty)
    }

    @Test func overlappingCollectsRunOneAfterAnother() async throws {
        let fixture = try Fixture()
        let source = SlowSource()
        let engine = try fixture.engine(source)

        async let first = engine.collect()
        async let second = engine.collect()
        _ = try await (first, second)

        #expect(await source.mostAtOnce == 1)
        #expect(await source.anchorsSeen == [nil, Data("1".utf8)], "the second read starts where the first stopped")
    }

    /// iOS stopping the sync (its time ran out) cancels the flush; it mustn't go on to send the next batch.
    @Test func aCancelledFlushStopsBetweenBatches() async throws {
        let transport = HeldTransport()
        let fixture = try Fixture(transport: transport)
        try await fixture.outbox().enqueue(sealed(batch(1, upserts: [sample()])))
        try await fixture.outbox().enqueue(sealed(batch(2, upserts: [sample()])))
        let engine = try fixture.engine(FakeSource())

        let flush = Task { await engine.flush() }
        await transport.waitUntilHeld()
        flush.cancel()
        await transport.release()
        let result = await flush.value

        #expect(result.sent == 1 && result.remaining == 1)
        #expect(result.error is CancellationError)
        #expect(await transport.completed.count == 1)
    }

    @Test func overlappingFlushesNeverResendAnEarlierBatchAfterALaterOne() async throws {
        let transport = HeldTransport()
        let fixture = try Fixture(transport: transport)
        let upsert = batch(1, upserts: [sample()])
        let deletion = batch(2, deletions: [upsert.upserts[0].id])
        try await fixture.outbox().enqueue(sealed(upsert))
        let engine = try fixture.engine(FakeSource())

        let first = Task { await engine.flush() }
        await transport.waitUntilHeld()
        try await fixture.outbox().enqueue(sealed(deletion))
        let second = await engine.flush()
        await transport.release()
        let finished = await first.value

        #expect(second.alreadyRunning)
        #expect(finished.sent == 2)
        #expect(await transport.completed == [upsert.id, deletion.id])
    }

    @Test func skipsMetricsWithNoChanges() async throws {
        let fixture = try Fixture()
        #expect(try await fixture.engine(FakeSource(), metrics: HealthMetric.allCases).collect() == 0)
    }

    @Test func sendsEachBatchBeforeReadingTheNext() async throws {
        let fixture = try Fixture()
        try await fixture.outbox().enqueue(sealed(batch(1, upserts: [sample()])))
        let source = WatchedSource(FakeSource([.heartRate: pages(3)]), watching: fixture.transport)

        let result = try await fixture.engine(source).sync()

        #expect(await source.sentBeforeEachRead == [1, 2, 3], "the backlog, then each page, is on the transport before the next read")
        #expect(result.sent == 4 && result.remaining == 0 && result.error == nil, "sent counts the whole sync")
        #expect(try await fixture.outbox().pending().isEmpty)
    }

    @Test func aReadThatFailsPartwayHasAlreadySentWhatItRead() async throws {
        let fixture = try Fixture()
        let source = PartlyLockedSource(inner: FakeSource([.heartRate: pages(2)]), locked: .stepCount)
        let engine = try fixture.engine(source, metrics: [.heartRate, .stepCount])

        await #expect(throws: LockedSource.Locked.self) { try await engine.sync() }

        #expect(try await fixture.sentBatches().map(\.sequence) == [1, 2])
        #expect(try await fixture.outbox().pending().isEmpty)
        #expect(try await fixture.state().anchor(for: .heartRate) == Data("2".utf8))
    }

    @Test func stopsSendingAlongAfterAFailureButReadsEverything() async throws {
        let transport = FlakyTransport(failures: .max)
        let fixture = try Fixture(transport: transport)
        let source = FakeSource([.heartRate: pages(3)])

        let result = try await fixture.engine(source).sync()

        #expect(await transport.attempts == 2, "one try while reading, one at the end: not one per batch")
        #expect(try await fixture.outbox().pending().map(\.header.sequence) == [1, 2, 3])
        #expect(result.sent == 0 && result.remaining == 3 && result.error is FlakyTransport.Offline)
        #expect(try await fixture.state().anchor(for: .heartRate) == Data("3".utf8))
    }

    @Test func aFailedBacklogMeansTheReadOnlyQueues() async throws {
        let transport = FlakyTransport(failures: .max)
        let fixture = try Fixture(transport: transport)
        try await fixture.outbox().enqueue(sealed(batch(1, upserts: [sample()])))
        let source = FakeSource([.heartRate: pages(2)])

        let result = try await fixture.engine(source).sync()

        #expect(await transport.attempts == 2, "the backlog try, then one at the end")
        #expect(result.sent == 0 && result.remaining == 3 && result.error != nil)
    }

    @Test func reportsProgressAsItReadsAndSends() async throws {
        let fixture = try Fixture()
        try await fixture.outbox().enqueue(sealed(batch(1, upserts: [sample()])))
        let first = sample(at: 500), older = sample(at: -500)
        let source = FakeSource([.heartRate: [
            SourceChanges(upserts: [first], deletions: [], anchor: Data("1".utf8), hasMore: true),
            SourceChanges(upserts: [older], deletions: [UUID()], anchor: Data("2".utf8), hasMore: false),
        ]])
        let log = ProgressLog()

        try await fixture.engine(source, metrics: [.heartRate, .stepCount]).sync { log.append($0) }

        typealias P = SyncEngine.Progress
        let both: [HealthMetric] = [.heartRate, .stepCount]
        func p(_ reading: HealthMetric?, _ sent: Int, _ waiting: Int, _ earliest: Date?, metrics: [HealthMetric] = both,
               finished: Set<HealthMetric> = [], read: Int = 0) -> P {
            var progress = P(reading: reading, sent: sent, waiting: waiting, earliestSample: earliest)
            // The first page's sample ends last: the older one on the second page doesn't move the latest back.
            progress.latestSample = read > 0 ? first.end : nil
            progress.metrics = metrics
            progress.finished = finished
            progress.samplesRead = read > 0 ? [.heartRate: read] : [:]
            // One page per sample here, and the second page also had a deletion.
            progress.pagesRead = read > 0 ? [.heartRate: read] : [:]
            return progress
        }
        // The diagnostics fields are checked in DiagnosticsTests.
        let reported = log.all.map { progress in
            var progress = progress
            progress.stream = nil
            progress.bytesSent = 0
            progress.batchesQueued = 0
            progress.sentSequences = SequenceRuns()
            progress.queuedSequences = SequenceRuns()
            return progress
        }
        #expect(reported == [
            p(nil, 1, 0, nil, metrics: []),
            p(.heartRate, 1, 0, nil),
            p(.heartRate, 1, 1, first.start, read: 1),
            p(.heartRate, 2, 0, first.start, read: 1),
            p(.heartRate, 2, 1, older.start, read: 2),
            p(.heartRate, 3, 0, older.start, read: 2),
            // Heart rate is finished once its last page is read; step count had nothing.
            p(.stepCount, 3, 0, older.start, finished: [.heartRate], read: 2),
            p(nil, 3, 0, older.start, finished: [.heartRate, .stepCount], read: 2),
        ])
    }

    @Test func syncsOnlyTheMetricsAskedFor() async throws {
        let fixture = try Fixture()
        let source = FakeSource([.heartRate: pages(1), .stepCount: pages(1, .stepCount), .bodyMass: pages(1, .bodyMass)])
        let engine = try fixture.engine(source, metrics: [.heartRate, .stepCount, .bodyMass])

        let result = try await engine.sync(only: [.bodyMass, .heartRate, .sleepAnalysis])

        #expect(await Set(source.anchorsSeen.keys) == [.heartRate, .bodyMass], "only metrics the engine reads anyway")
        #expect(try await fixture.sentBatches().map { $0.upserts[0].metric } == [.heartRate, .bodyMass], "in the engine's order")
        #expect(result.sent == 2)
        #expect(try await engine.sync().sent == 1, "no filter reads the rest")
    }

    @Test func aResendReadsItsPeriodFromTheStartAndLeavesTheAnchorsAlone() async throws {
        let fixture = try Fixture()
        let heartRate = [0, 100, 200, 300, 400].map { sample(at: $0) }
        let source = ListSource([.heartRate: heartRate, .stepCount: [sample(.stepCount, at: 150)]])
        let engine = try fixture.engine(source, metrics: [.heartRate, .stepCount])
        try await engine.sync()
        let synced = try await fixture.sentBatches().count
        await source.forgetAnchorsSeen()

        let period = DateInterval(start: heartRate[1].start, end: heartRate[3].start)
        let log = ProgressLog()
        let result = try await engine.sync(only: [.heartRate], resending: period) { log.append($0) }

        #expect(await source.anchorsSeen[.heartRate] == [nil, Data("2".utf8), Data("4".utf8)], "its own pages, not the saved anchor")
        let resent = try await fixture.sentBatches().dropFirst(synced)
        #expect(resent.flatMap(\.upserts) == [heartRate[1], heartRate[2]], "only what overlaps the period")
        #expect(resent.flatMap(\.deletions).isEmpty, "a resend only adds or updates")
        #expect(result.sent == resent.count && result.error == nil)
        #expect(log.all.last?.metrics == [.heartRate])
        let state = try fixture.state()
        #expect(await state.anchor(for: .heartRate) == Data("5".utf8))
        #expect(await state.anchor(for: .stepCount) == Data("1".utf8))
    }

    @Test func aResendBeforeAnySyncLeavesTheWholeHistoryForIt() async throws {
        let fixture = try Fixture()
        let heartRate = [0, 100, 200].map { sample(at: $0) }
        let source = ListSource([.heartRate: heartRate])
        let engine = try fixture.engine(source)

        try await engine.sync(resending: DateInterval(start: heartRate[2].start, duration: 1))
        #expect(try await fixture.sentBatches().flatMap(\.upserts) == [heartRate[2]])
        #expect(try await fixture.state().anchor(for: .heartRate) == nil)

        try await engine.sync()
        let synced = try await fixture.sentBatches().dropFirst()
        #expect(synced.flatMap(\.upserts) == heartRate)
        #expect(synced.flatMap(\.deletions) == [source.deleted])
        #expect(try await fixture.sentBatches().map(\.sequence) == [1, 2, 3], "one stream, in order")
    }

    /// A targeted resend counts batches queued for its period separately from any backlog flushed beforehand.
    @Test func aResendCountsTheBatchesItReadApartFromTheBacklog() async throws {
        let fixture = try Fixture(transport: FlakyTransport(failures: 2))
        let heartRate = [0, 100].map { sample(at: $0) }
        let engine = try fixture.engine(ListSource([.heartRate: heartRate]))
        let failed = try await engine.sync()
        #expect(failed.error != nil && failed.remaining == 1 && failed.queued == 1)

        let empty = DateInterval(start: heartRate[1].start.addingTimeInterval(60), duration: 60)
        let result = try await engine.sync(resending: empty)
        #expect(result.error == nil)
        #expect(result.sent == 1, "the backlog still goes first")
        #expect(result.queued == 0, "nothing in the period")

        let resent = try await engine.sync(resending: DateInterval(start: heartRate[0].start, duration: 1))
        #expect(resent.sent == 1 && resent.queued == 1)
    }

    @Test func aReadOfAPeriodKeepsTheMedicationListWhole() async throws {
        let period = DateInterval(start: sample(at: 0).start, duration: 60)
        let medication = sample(.medication, at: 3_600)
        let source = ListSource([.medication: [medication], .heartRate: [sample(at: 30), sample(at: 90)]])
        #expect(try await source.changes(for: .medication, overlapping: period, after: nil).upserts == [medication])
        #expect(try await source.changes(for: .heartRate, overlapping: period, after: nil).upserts.map(\.start) == [sample(at: 30).start])
    }

    /// Pages that exceed the single-envelope size limit are split across multiple batches before advancing the anchor.
    @Test func splitsAPageTooBigForOneEnvelope() async throws {
        let fixture = try Fixture()
        let bulky = (0..<24).map { index in
            HealthSample(id: UUID(), metric: .heartRate, start: Date(timeIntervalSince1970: Double(index)),
                         end: Date(timeIntervalSince1970: Double(index)), value: 60,
                         source: String(repeating: "x", count: 100_000))
        }
        let deleted = UUID()
        let page = SourceChanges(upserts: bulky, deletions: [deleted], anchor: Data("a1".utf8), hasMore: false)
        let engine = try fixture.engine(FakeSource([.heartRate: [page]]))

        let result = try await engine.sync()

        let sent = try await fixture.sentBatches()
        #expect(sent.count > 1 && result.sent == sent.count && result.error == nil)
        #expect(sent.map(\.sequence) == sent.map(\.sequence).sorted())
        #expect(sent.last?.deletions == [deleted], "deletions travel after every upsert, as in one batch")
        var replica = Replica()
        sent.forEach { replica.apply($0) }
        #expect(Set(replica.samples.keys) == Set(bulky.map(\.id)))
        #expect(try await fixture.state().anchor(for: .heartRate) == Data("a1".utf8))
    }

    /// Multi-decade history across many pages and metrics syncs completely without a date cutoff.
    @Test func sendsTheWholeHistoryHoweverOld() async throws {
        let fixture = try Fixture()
        let calendar = Calendar(identifier: .gregorian)
        let oldest = try #require(calendar.date(from: DateComponents(timeZone: TimeZone(secondsFromGMT: 0), year: 1965, month: 3, day: 1)))
        let today = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        // One sample a month from 1995 to today, plus one from before 1970.
        var monthly = [oldest]
        var month = try #require(calendar.date(from: DateComponents(timeZone: TimeZone(secondsFromGMT: 0), year: 1995, month: 1, day: 1)))
        while month < today {
            monthly.append(month)
            month = try #require(calendar.date(byAdding: .month, value: 1, to: month))
        }
        monthly.append(today)

        let metrics: [HealthMetric] = [.heartRate, .bodyMass, .sleepAnalysis]
        var expected: [UUID: HealthSample] = [:]
        var sourcePages: [HealthMetric: [SourceChanges]] = [:]
        for metric in metrics {
            let samples = monthly.map { HealthSample(id: UUID(), metric: metric, start: $0, end: $0, value: 1, source: "com.apple.health") }
            for sample in samples { expected[sample.id] = sample }
            // Newest first, so the oldest sample is only read on the last page.
            let chunks = stride(from: samples.count, to: 0, by: -100).map { Array(samples[max($0 - 100, 0)..<$0]) }
            sourcePages[metric] = chunks.enumerated().map { index, chunk in
                SourceChanges(upserts: chunk, deletions: [], anchor: Data("\(index)".utf8), hasMore: index < chunks.count - 1)
            }
        }
        let log = ProgressLog()

        let result = try await fixture.engine(FakeSource(sourcePages), metrics: metrics).sync { log.append($0) }

        let store = ReplicaStore()
        while try await Inbox(transport: fixture.transport, keyring: keyring, store: store,
                              directory: fixture.directory.appendingPathComponent("inbox")).receive().applied > 0 {}
        #expect(result.sent == sourcePages.values.map(\.count).reduce(0, +) && result.remaining == 0)
        #expect(await store.replica.samples == expected)
        #expect(log.all.last?.earliestSample == oldest)
    }
}

/// A store that fails its first `failures` applies, like a database that is briefly unavailable.
private actor FlakyStore: BatchStore {
    struct Unavailable: Error {}
    private var failures: Int
    let inner = ReplicaStore()

    init(failures: Int) {
        self.failures = failures
    }

    func apply(_ batch: ChangeBatch) async throws {
        if failures > 0 {
            failures -= 1
            throw Unavailable()
        }
        await inner.apply(batch)
    }
}

/// A transport where, during the first pull, another envelope arrives and its receive is called, as the Mac does.
private actor ArrivingTransport: SyncTransport {
    let inner = InMemoryTransport()
    var late: SealedEnvelope?
    weak var inbox: Inbox?

    init(late: SealedEnvelope) { self.late = late }

    func set(_ inbox: Inbox) { self.inbox = inbox }

    func push(_ envelope: SealedEnvelope) async { await inner.push(envelope) }

    func pull(after cursor: SyncCursor?) async throws -> PullResult {
        let page = await inner.pull(after: cursor)
        if let envelope = late {
            late = nil
            await inner.push(envelope)
            _ = try await inbox?.receive()
        }
        return page
    }
}

@Suite struct InboxTests {
    private func inbox(_ fixture: Fixture, store: any BatchStore, keyring: Keyring = keyring) throws -> Inbox {
        try Inbox(transport: fixture.transport, keyring: keyring, store: store, directory: fixture.directory.appendingPathComponent("inbox"))
    }

    @Test func appliesWhatTheIPhoneSentExactlyOnce() async throws {
        let fixture = try Fixture()
        let kept = sample(at: 0)
        let source = FakeSource([.heartRate: [
            SourceChanges(upserts: [kept, sample(at: 60)], deletions: [], anchor: Data("a1".utf8), hasMore: true),
            SourceChanges(upserts: [], deletions: [UUID()], anchor: Data("a2".utf8), hasMore: false),
        ]])
        try await fixture.engine(source).sync()
        let store = ReplicaStore()

        let first = try await inbox(fixture, store: store).receive()
        let again = try await inbox(fixture, store: store).receive()

        #expect(first.outcomes == Inbox.ReceiveResult(applied: 2, held: 0, rejected: []))
        #expect(again.outcomes == Inbox.ReceiveResult(), "the cursor survives a restart")
        #expect(await store.replica.samples.count == 2)
        #expect(await store.replica.samples[kept.id] == kept)
    }

    @Test func holdsEnvelopesFromADeviceItDoesntKnowYet() async throws {
        let fixture = try Fixture()
        let newPhone = SoftwareSigner(deviceID: UUID())
        let newSealer = EnvelopeSealer(datasetID: sealer.datasetID, key: datasetKey, signer: newPhone)
        try await fixture.transport.push(newSealer.seal(batch(1, upserts: [sample()])))
        let store = ReplicaStore()
        let inbox = try inbox(fixture, store: store)

        #expect(try await inbox.receive().outcomes == Inbox.ReceiveResult(applied: 0, held: 1, rejected: []))

        var paired = keyring
        paired.trustedProducers[newPhone.deviceID] = newPhone.publicKey
        await inbox.update(paired)

        #expect(try await inbox.receive().outcomes == Inbox.ReceiveResult(applied: 1, held: 0, rejected: []))
        #expect(try await inbox.receive().outcomes == Inbox.ReceiveResult(), "a held envelope is applied once")
        #expect(await store.replica.samples.count == 1)
    }

    @Test func holdsBatchesFromANewerAppVersion() async throws {
        let fixture = try Fixture()
        var newer = batch(1)
        newer.version = ChangeBatch.currentVersion + 1
        try await fixture.transport.push(sealed(newer))

        #expect(try await inbox(fixture, store: ReplicaStore()).receive().held == 1)
    }

    @Test func unsupportedMetricEnvelopeIsRetainedForUpgrade() async throws {
        let signer = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let dataset = UUID(), stream = UUID(), batchID = UUID()
        let sealer = EnvelopeSealer(datasetID: dataset, key: key, signer: signer)
        let ring = Keyring(datasetID: dataset, datasetKeys: [key], trustedProducers: [signer.deviceID: signer.publicKey])
        let batch = ChangeBatch(id: batchID, streamID: stream, sequence: 1, deviceID: signer.deviceID.uuidString, createdAt: Date(), upserts: [], deletions: [])
        var object = try #require(JSONSerialization.jsonObject(with: BatchCodec.encode(batch)) as? [String: Any])
        object["upserts"] = [["metric": "futureMetric", "id": UUID().uuidString, "start": 0, "end": 0, "value": 1]]
        let plaintext = try JSONSerialization.data(withJSONObject: object)
        let envelope = try sealer.seal(plaintext, streamID: stream, sequence: 1, batchID: batchID)
        let transport = InMemoryTransport()
        await transport.push(envelope)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let receiver = try Inbox(transport: transport, keyring: ring, store: ReplicaStore(), directory: directory)
        let result = try await receiver.receive()
        #expect(result.held == 1)
    }

    @Test func laterEnvelopeVersionDoesNotBlockFollowingBatch() async throws {
        let signer = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let dataset = UUID(), stream = UUID()
        let sealer = EnvelopeSealer(datasetID: dataset, key: key, signer: signer)
        let ring = Keyring(datasetID: dataset, datasetKeys: [key], trustedProducers: [signer.deviceID: signer.publicKey])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = try EnvelopeFolder(directory: directory.appendingPathComponent("transport"))
        let batch = ChangeBatch(streamID: stream, sequence: 1, deviceID: signer.deviceID.uuidString, createdAt: Date(), upserts: [], deletions: [])
        let original = try sealer.seal(batch)
        var newer = original.encoded
        newer[4] = 2
        try newer.write(to: directory.appendingPathComponent("transport/00000000000000000001-\(original.header.batchID.uuidString).hpen"))
        let next = ChangeBatch(streamID: stream, sequence: 2, deviceID: signer.deviceID.uuidString, createdAt: Date(), upserts: [], deletions: [])
        // Reopen so the folder picks up the manually stored unknown-version envelope.
        let reopened = try EnvelopeFolder(directory: directory.appendingPathComponent("transport"))
        try await reopened.push(sealer.seal(next))
        let receiver = try Inbox(transport: reopened, keyring: ring, store: ReplicaStore(), directory: directory.appendingPathComponent("inbox"))
        let result = try await receiver.receive()
        #expect(result.held == 1 && result.applied == 1)
        _ = transport
    }

    @Test func rejectsATamperedEnvelopeAndKeepsGoing() async throws {
        let fixture = try Fixture()
        var bytes = try sealed(batch(1, upserts: [sample()])).encoded
        bytes[EnvelopeHeader.byteCount + 4] ^= 0x01
        let tampered = try SealedEnvelope(encoded: bytes)
        try await fixture.transport.push(tampered)
        try await fixture.transport.push(sealed(batch(2, upserts: [sample()])))
        let store = ReplicaStore()

        let inbox = try inbox(fixture, store: store)
        let result = try await inbox.receive()

        #expect(result.applied == 1)
        #expect(result.rejected == [Inbox.Rejection(batchID: tampered.header.batchID, reason: .envelope(.badSignature))])
        #expect(await store.replica.samples.count == 1)
        #expect(try await inbox.quarantined() == [tampered], "kept to show the user, not silently dropped")
    }

    @Test func rejectsABatchSealedUnderAnotherHeader() async throws {
        let fixture = try Fixture()
        let original = batch(1, upserts: [sample()])
        let relabelled = try sealer.seal(BatchCodec.encode(original), streamID: original.streamID, sequence: 99, batchID: original.id)
        try await fixture.transport.push(relabelled)

        let result = try await inbox(fixture, store: ReplicaStore()).receive()
        #expect(result.rejected.map(\.reason) == [.headerMismatch])
    }

    /// An envelope that arrives during a receive's last pull, with its own receive call bounced because one
    /// was running, must not wait for the next arrival.
    @Test func aReceiveCalledDuringAnotherIsNotLost() async throws {
        let transport = ArrivingTransport(late: try sealed(batch(2, upserts: [sample()])))
        try await transport.inner.push(sealed(batch(1, upserts: [sample()])))
        let store = ReplicaStore()
        let inbox = try Inbox(transport: transport, keyring: keyring, store: store,
                              directory: temporaryDirectory().appendingPathComponent("inbox"))
        await transport.set(inbox)

        _ = try await inbox.receive()

        #expect(await store.replica.samples.count == 2)
    }

    @Test func aStoreFailureLeavesThePageToRetry() async throws {
        let fixture = try Fixture()
        try await fixture.transport.push(sealed(batch(1, upserts: [sample()])))
        let store = FlakyStore(failures: 1)
        let inbox = try inbox(fixture, store: store)

        await #expect(throws: FlakyStore.Unavailable.self) { try await inbox.receive() }
        #expect(try await inbox.receive().applied == 1)
        #expect(await store.inner.replica.samples.count == 1)
    }
}

@Suite struct WireTests {
    @Test(arguments: [
        WireMessage.pairRequest(Data([1, 2, 3])),
        .pairConfirmation(Data(repeating: 9, count: 300)),
        .envelope(Data()),
        .accepted(receipt: Data(repeating: 7, count: 64)),
        .failed("Not showing a pairing code"),
        .reportRequest(Data()),
        .kemKeyRequest,
        .kemKey(Data(repeating: 7, count: 1216)),
        .report(Data(repeating: 5, count: 200)),
        .report(Data()),
    ])
    func roundTrips(message: WireMessage) throws {
        let bytes = message.encoded
        let (type, length) = try WireMessage.header(bytes.prefix(WireMessage.headerBytes))
        #expect(length == bytes.count - WireMessage.headerBytes)
        #expect(try WireMessage(type: type, body: bytes.dropFirst(WireMessage.headerBytes)) == message)
    }

    @Test func refusesHugeAndUnknownFrames() {
        #expect(throws: WireMessage.DecodingError.tooLarge(0x7FFF_FFFF)) { try WireMessage.header(Data([3, 0x7F, 0xFF, 0xFF, 0xFF])) }
        #expect(throws: WireMessage.DecodingError.unknownType(42)) { try WireMessage(type: 42, body: Data()) }
    }
}

@Suite struct EnvelopeFolderTests {
    @Test func storesInArrivalOrderIgnoresRepeatsAndPages() async throws {
        let directory = try temporaryDirectory()
        let envelopes = try (1...3).map { try sealed(batch(UInt64($0))) }
        let folder = try EnvelopeFolder(directory: directory, pageSize: 2)
        for envelope in envelopes { try await folder.push(envelope) }
        try await folder.push(envelopes[0])

        let reopened = try EnvelopeFolder(directory: directory, pageSize: 2)
        try await reopened.push(envelopes[1])
        let first = try await reopened.pull(after: nil)
        let second = try await reopened.pull(after: first.cursor)
        let empty = try await reopened.pull(after: second.cursor)

        #expect(first.envelopes == envelopes[0..<2].map(\.encoded) && first.hasMore)
        #expect(second.envelopes == [envelopes[2].encoded] && !second.hasMore)
        #expect(empty.envelopes.isEmpty)
    }

    private func envelopeCount(in directory: URL) throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".hpen") }.count
    }

    /// The Mac keeps only what it hasn't applied: the database has the rest. What it holds or rejects
    /// lives in the inbox's own folders, so it stays.
    @Test func theInboxDeletesWhatItAppliedButKeepsWhatItHoldsOrRejects() async throws {
        let directory = try temporaryDirectory()
        let folder = try EnvelopeFolder(directory: directory.appendingPathComponent("envelopes"))
        var tampered = try sealed(batch(2, upserts: [sample()])).encoded
        tampered[EnvelopeHeader.byteCount + 4] ^= 0x01
        let stranger = EnvelopeSealer(datasetID: sealer.datasetID, key: datasetKey, signer: SoftwareSigner(deviceID: UUID()))
        try await folder.push(sealed(batch(1, upserts: [sample()])))
        try await folder.push(SealedEnvelope(encoded: tampered))
        try await folder.push(stranger.seal(batch(3, upserts: [sample()])))
        let store = ReplicaStore()
        let inbox = try Inbox(transport: folder, keyring: keyring, store: store, directory: directory.appendingPathComponent("inbox"))

        let result = try await inbox.receive()

        #expect(result.applied == 1 && result.held == 1 && result.rejected.count == 1)
        #expect(try envelopeCount(in: directory.appendingPathComponent("envelopes")) == 0)
        #expect(try await inbox.quarantined().count == 1)
        #expect(try await inbox.receive().held == 1)
    }

    /// With the folder emptied, a restart must still number new arrivals after the inbox's cursor,
    /// or they would never be pulled.
    @Test func numbersArrivalsAfterTheCursorWhenRestartedEmpty() async throws {
        let directory = try temporaryDirectory()
        let envelopes = directory.appendingPathComponent("envelopes")
        let store = ReplicaStore()
        func receive(_ batch: ChangeBatch) async throws -> Int {
            let folder = try EnvelopeFolder(directory: envelopes)
            try await folder.push(sealed(batch))
            let inbox = try Inbox(transport: folder, keyring: keyring, store: store, directory: directory.appendingPathComponent("inbox"))
            return try await inbox.receive().applied
        }
        #expect(try await receive(batch(1, upserts: [sample()])) == 1)
        #expect(try await receive(batch(2, upserts: [sample()])) == 1)
        #expect(await store.replica.samples.count == 2)
    }

    /// If the folder's saved arrival number is lost after all envelopes were applied and discarded,
    /// aligning with the inbox cursor ensures new arrivals are numbered past the cursor and not skipped.
    @Test func arrivalsAreNumberedAfterTheInboxCursorEvenIfTheFolderForgot() async throws {
        let signer = SoftwareSigner(deviceID: UUID()), key = DatasetKey.generate(version: 1)
        let dataset = UUID(), stream = UUID()
        let sealer = EnvelopeSealer(datasetID: dataset, key: key, signer: signer)
        let ring = Keyring(datasetID: dataset, datasetKeys: [key], trustedProducers: [signer.deviceID: signer.publicKey])
        func envelope(_ sequence: UInt64) throws -> (SealedEnvelope, HealthSample) {
            let sample = HealthSample(id: UUID(), metric: .heartRate, start: Date(), end: Date(), value: 60)
            let batch = ChangeBatch(streamID: stream, sequence: sequence, deviceID: signer.deviceID.uuidString,
                                    createdAt: Date(), upserts: [sample], deletions: [])
            return (try sealer.seal(batch), sample)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folderURL = root.appendingPathComponent("transport"), inboxURL = root.appendingPathComponent("inbox")
        let store = ReplicaStore()

        let first = try EnvelopeFolder(directory: folderURL)
        for sequence: UInt64 in 1...3 { try await first.push(try envelope(sequence).0) }
        _ = try await Inbox(transport: first, keyring: ring, store: store, directory: inboxURL).receive()
        try FileManager.default.removeItem(at: folderURL.appendingPathComponent("discarded-through"))

        let reopened = try EnvelopeFolder(directory: folderURL)
        let inbox = try Inbox(transport: reopened, keyring: ring, store: store, directory: inboxURL)
        try await inbox.alignTransport()
        let (next, sample) = try envelope(4)
        try await reopened.push(next)
        _ = try await inbox.receive()
        #expect(await store.replica.samples[sample.id] != nil)
    }

    /// An iPhone that lost the receipt sends the same bytes again. Once the first copy is gone that is a new
    /// arrival, applied again without changing anything.
    @Test func anExactResendAfterDeletingIsStoredAndHarmless() async throws {
        let directory = try temporaryDirectory()
        let folder = try EnvelopeFolder(directory: directory.appendingPathComponent("envelopes"))
        let kept = sample()
        let envelope = try sealed(batch(1, upserts: [kept]))
        let store = ReplicaStore()
        let inbox = try Inbox(transport: folder, keyring: keyring, store: store, directory: directory.appendingPathComponent("inbox"))
        try await folder.push(envelope)
        _ = try await inbox.receive()

        try await folder.push(envelope)
        try await folder.push(envelope)

        #expect(try await inbox.receive().applied == 1, "stored once more, not twice")
        #expect(await store.replica.samples == [kept.id: kept])
    }
}

@Suite struct ReplicaFileTests {
    @Test func keepsWhatTheInboxCommitted() async throws {
        let fixture = try Fixture()
        let kept = sample()
        try await fixture.transport.push(sealed(batch(1, upserts: [kept])))
        let file = fixture.directory.appendingPathComponent("replica.json")

        let inbox = try Inbox(transport: fixture.transport, keyring: keyring, store: ReplicaFile(file: file),
                              directory: fixture.directory.appendingPathComponent("inbox"))
        _ = try await inbox.receive()

        #expect(await (try ReplicaFile(file: file)).replica.samples == [kept.id: kept])
    }
}

@Suite struct VersionOrderTests {
    @Test func aStreamsBatchTimesNeverGoBackwardsEvenAcrossRestarts() async throws {
        let fixture = try Fixture()
        let first = try await fixture.state().reserveBatch(at: Date(timeIntervalSince1970: 1_000))
        let second = try await fixture.state().reserveBatch(at: Date(timeIntervalSince1970: 10))

        #expect(second.sequence == first.sequence + 1)
        #expect(second.createdAt == first.createdAt, "a clock that moved back repeats the last time")
    }

    @Test func breaksTiesByStreamThenSequence() {
        let shared = sample()
        var other = shared
        other.value = 99
        let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let high = UUID(uuidString: "F0000000-0000-0000-0000-000000000000")!

        var replica = Replica()
        replica.apply(batch(7, upserts: [other], stream: high))
        replica.apply(batch(900, upserts: [shared], stream: low))
        #expect(replica.samples[shared.id]?.value == 99, "same time: the higher stream ID wins, whatever the sequence")
    }
}

@Suite struct IngressTests {
    let mac = SoftwareSigner(deviceID: UUID())

    @Test func storesAGenuineEnvelopeAndSignsAReceiptForItsExactBytes() async throws {
        let folder = try EnvelopeFolder(directory: temporaryDirectory())
        let envelope = try sealed(batch(1, upserts: [sample()]))

        let reply = await EnvelopeIngress(folder: folder, mac: mac).accept(envelope.encoded, keyring: keyring)

        guard case .accepted(let receipt) = reply else { Issue.record("expected accepted, got \(reply)"); return }
        #expect(DeliveryReceipt.isValid(receipt, for: envelope.encoded, macID: mac.deviceID, macKey: mac.publicKey))
        #expect(try await folder.pull(after: nil).envelopes == [envelope.encoded])
    }

    @Test func refusesAndDoesNotStoreAForgedEnvelope() async throws {
        let folder = try EnvelopeFolder(directory: temporaryDirectory())
        var bytes = try sealed(batch(1, upserts: [sample()])).encoded
        bytes[bytes.count - 1] ^= 1

        let reply = await EnvelopeIngress(folder: folder, mac: mac).accept(bytes, keyring: keyring)

        guard case .failed = reply else { Issue.record("expected failed, got \(reply)"); return }
        #expect(try await folder.pull(after: nil).envelopes.isEmpty)
    }

    @Test func refusesAnEnvelopeFromAnUnpairedDevice() async throws {
        let folder = try EnvelopeFolder(directory: temporaryDirectory())
        let stranger = EnvelopeSealer(datasetID: keyring.datasetID, key: datasetKey, signer: SoftwareSigner(deviceID: UUID()))

        let reply = await EnvelopeIngress(folder: folder, mac: mac).accept(try stranger.seal(batch(1)).encoded, keyring: keyring)

        guard case .failed = reply else { Issue.record("expected failed, got \(reply)"); return }
        #expect(try await folder.pull(after: nil).envelopes.isEmpty)
    }

    /// Anything that can reach the Mac can send it bytes. Until they check out as a paired iPhone's envelope, the
    /// reply says only that they were refused: not whether the dataset, the device or the signature was wrong.
    @Test func tellsAStrangerNothingAboutWhyItWasRefused() async throws {
        let folder = try EnvelopeFolder(directory: temporaryDirectory())
        let ingress = EnvelopeIngress(folder: folder, mac: mac)
        var forged = try sealed(batch(1, upserts: [sample()])).encoded
        forged[forged.count - 1] ^= 1
        let stranger = EnvelopeSealer(datasetID: keyring.datasetID, key: datasetKey, signer: SoftwareSigner(deviceID: UUID()))
        let otherDataset = EnvelopeSealer(datasetID: UUID(), key: datasetKey, signer: SoftwareSigner(deviceID: UUID()))
        for bytes in [forged, try stranger.seal(batch(1)).encoded, try otherDataset.seal(batch(1)).encoded, Data("junk".utf8)] {
            #expect(await ingress.accept(bytes, keyring: keyring) == .failed(EnvelopeIngress.refusal))
        }
    }

    @Test func folderKeepsADifferentCopyOfAKnownBatch() async throws {
        let folder = try EnvelopeFolder(directory: temporaryDirectory())
        let original = batch(1, upserts: [sample()])
        let first = try sealed(original)
        let resealed = try sealed(original)

        try await folder.push(first)
        try await folder.push(first)
        try await folder.push(resealed)

        #expect(try await folder.pull(after: nil).envelopes == [first.encoded, resealed.encoded])
    }

    /// A forged copy with the same batch ID stored first must not prevent a later genuine envelope from being applied.
    @Test func forgedFirstCopyCannotSuppressTheGenuineEnvelope() async throws {
        let signer = SoftwareSigner(deviceID: UUID()), key = DatasetKey.generate(version: 1)
        let dataset = UUID(), stream = UUID()
        let sealer = EnvelopeSealer(datasetID: dataset, key: key, signer: signer)
        let ring = Keyring(datasetID: dataset, datasetKeys: [key], trustedProducers: [signer.deviceID: signer.publicKey])
        let sample = HealthSample(id: UUID(), metric: .heartRate, start: Date(), end: Date(), value: 60)
        let batch = ChangeBatch(streamID: stream, sequence: 1, deviceID: signer.deviceID.uuidString, createdAt: Date(), upserts: [sample], deletions: [])
        let genuine = try sealer.seal(batch)
        var forgedBytes = genuine.encoded
        forgedBytes[forgedBytes.count - 1] ^= 1
        let forged = try SealedEnvelope(encoded: forgedBytes)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = try EnvelopeFolder(directory: root.appendingPathComponent("transport"))
        // The forged copy passes the layout and dataset checks a Mac makes before storing an envelope.
        #expect(forged.header.datasetID == ring.datasetID)
        try await transport.push(forged)
        try await transport.push(genuine)
        let store = ReplicaStore()
        let inbox = try Inbox(transport: transport, keyring: ring, store: store, directory: root.appendingPathComponent("inbox"))
        _ = try await inbox.receive()
        #expect(await store.replica.samples[sample.id] != nil)
    }
}

@Suite struct WaitingForUpdateTests {
    /// An envelope whose batch has one known sample and one of a metric this version doesn't know.
    func mixedEnvelope(known: HealthSample) throws -> SealedEnvelope {
        let base = batch(1, upserts: [known])
        var object = try #require(JSONSerialization.jsonObject(with: BatchCodec.encode(base)) as? [String: Any])
        var upserts = try #require(object["upserts"] as? [[String: Any]])
        upserts.append(["metric": "futureMetric", "id": UUID().uuidString, "start": 0, "end": 0, "value": 1])
        object["upserts"] = upserts
        return try sealer.seal(JSONSerialization.data(withJSONObject: object), streamID: base.streamID, sequence: 1, batchID: base.id)
    }

    @Test func appliesTheKnownSamplesAndRetriesOncePerLaunch() async throws {
        let fixture = try Fixture()
        let known = sample()
        try await fixture.transport.push(mixedEnvelope(known: known))
        let store = ReplicaStore()
        let directory = fixture.directory.appendingPathComponent("inbox")

        let inbox = try Inbox(transport: fixture.transport, keyring: keyring, store: store, directory: directory)
        let first = try await inbox.receive()
        #expect(first.applied == 1 && first.held == 1)
        #expect(await store.replica.samples[known.id] == known)

        let again = try await inbox.receive()
        #expect(again.applied == 0 && again.held == 1, "not reopened again in the same launch")

        let relaunched = try Inbox(transport: fixture.transport, keyring: keyring, store: store, directory: directory)
        let afterLaunch = try await relaunched.receive()
        #expect(afterLaunch.applied == 1 && afterLaunch.held == 1, "retried after a launch, still waiting")
    }
}

// MARK: - Fallback to the relay

/// A direct link that can be switched off, like a Mac that's asleep or on another network.
private actor SwitchableTransport: SyncTransport {
    struct Unreachable: Error {}
    var reachable: Bool
    private(set) var attempts = 0
    let stored = InMemoryTransport()

    init(reachable: Bool) { self.reachable = reachable }

    func setReachable(_ value: Bool) { reachable = value }

    func push(_ envelope: SealedEnvelope) async throws {
        attempts += 1
        guard reachable else { throw Unreachable() }
        await stored.push(envelope)
    }

    func pull(after cursor: SyncCursor?) async throws -> PullResult {
        await stored.pull(after: cursor)
    }
}

/// A device that is away and takes a while to say so, as a connection that never opens does. Notes how many of them
/// were being tried at the same moment.
private struct SlowToFailTransport: SyncTransport {
    final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var now = 0
        private var highest = 0
        var most: Int { lock.withLock { highest } }
        func enter() { lock.withLock { now += 1; highest = max(highest, now) } }
        func leave() { lock.withLock { now -= 1 } }
    }

    let inFlight: InFlight

    func push(_ envelope: SealedEnvelope) async throws {
        inFlight.enter()
        defer { inFlight.leave() }
        try await Task.sleep(for: .milliseconds(200))
        throw SwitchableTransport.Unreachable()
    }

    func pull(after cursor: SyncCursor?) async throws -> PullResult { PullResult(envelopes: [], cursor: cursor, hasMore: false) }
}

/// Which batches a relay took, as the iPhone notes them for a device (`LeftOnRelay`), from any thread.
private final class LeftBehind: @unchecked Sendable {
    private let lock = NSLock()
    private var left = LeftOnRelay()
    var value: LeftOnRelay { lock.withLock { left } }
    func note(_ envelope: SealedEnvelope) { lock.withLock { left.left(envelope.header.sequence, of: envelope.header.streamID) } }
}

/// A test clock that moves only when told to.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

/// Notes the batches the relay took, and for which devices, from any thread.
private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [(UInt64, [UUID])] = []
    var value: Int { lock.withLock { taken.count } }
    var sequences: [UInt64] { lock.withLock { taken.map(\.0) } }
    var devices: [[UUID]] { lock.withLock { taken.map(\.1) } }
    func add(_ envelope: SealedEnvelope, for devices: [UUID]) { lock.withLock { taken.append((envelope.header.sequence, devices)) } }
}

/// Changing or removing the configured relay clears the saved relay cursor so the Mac does not skip earlier positions on a new relay.
@Test func aRelayPositionGoesWhenTheMacIsGivenAnotherRelay() throws {
    let relay = URL(string: "https://relay.example.com")!, other = URL(string: "https://other.example.com")!
    func left(from earlier: URL?, to new: URL?) throws -> Bool {
        let file = try temporaryDirectory().appendingPathComponent("relay-cursor.json")
        try Data(#"{"token":"MjA="}"#.utf8).write(to: file)
        try RelayInbound.relayChanged(from: earlier, to: new, cursorFile: file)
        return FileManager.default.fileExists(atPath: file.path)
    }
    #expect(try left(from: relay, to: relay), "the same relay, as when the setup token is entered again")
    #expect(try !left(from: relay, to: other))
    #expect(try !left(from: nil, to: relay), "left behind by a relay that was taken away")
    #expect(try !left(from: relay, to: nil))
    // Nothing saved yet is fine.
    try RelayInbound.relayChanged(from: relay, to: other, cursorFile: temporaryDirectory().appendingPathComponent("none.json"))
}

/// A Mac left open mustn't ask the relay every minute all day for nothing.
@Test func theMacAsksTheRelayLessOftenWhileNothingArrives() {
    #expect((0...6).map { RelayPolling.wait(afterEmptyChecks: $0) } == [60, 120, 240, 480, 900, 900, 900].map { Duration.seconds($0) })
    #expect(RelayPolling.wait(afterEmptyChecks: -1) == .seconds(60))
    #expect(RelayPolling.wait(afterEmptyChecks: .max) == .seconds(900))
}

/// What a relay took, kept until the devices it was for have it.
@Suite struct KeptBatchesTests {
    private func left(_ sequences: [UInt64], of stream: UUID = testStream) -> LeftOnRelay {
        var left = LeftOnRelay()
        for sequence in sequences { left.left(sequence, of: stream) }
        return left
    }

    @Test func givesBackWhatADeviceLacksInOrder() throws {
        let kept = try KeptBatches(directory: temporaryDirectory())
        let envelopes = try [3, 1, 2].map { try sealed(batch($0)) }
        for envelope in envelopes { try kept.keep(envelope) }
        #expect(try kept.envelopes(for: left([1, 2, 3])) == [envelopes[1], envelopes[2], envelopes[0]])
        #expect(try kept.envelopes(for: left([2])) == [envelopes[2]])
        #expect(try kept.envelopes(for: left([])) == [])
    }

    /// With one of them gone, sending the rest would leave a gap nobody knows about. The caller sends everything.
    @Test func saysWhenItNoLongerHasAllOfThem() throws {
        let kept = try KeptBatches(directory: temporaryDirectory())
        for sequence: UInt64 in [1, 3] { try kept.keep(sealed(batch(sequence))) }
        #expect(try kept.envelopes(for: left([1, 2, 3])) == nil)
        // The same number in another stream isn't the batch.
        #expect(try kept.envelopes(for: left([1], of: UUID())) == nil)
    }

    @Test func dropsWhatEveryDeviceHasConfirmed() throws {
        let kept = try KeptBatches(directory: temporaryDirectory())
        for sequence: UInt64 in 1...4 { try kept.keep(sealed(batch(sequence))) }
        // One device still waits for 2, another for 4. Nobody waits for 1 or 3.
        try kept.release(keeping: [left([2]), left([4])])
        #expect(try kept.envelopes(for: left([2, 4]))?.map(\.header.sequence) == [2, 4])
        #expect(try kept.envelopes(for: left([1])) == nil)
        #expect(try kept.envelopes(for: left([3])) == nil)
        // After starting over nobody waits for the old stream's batches.
        try kept.release(keeping: [left([2, 4], of: UUID())])
        #expect(try kept.byteCount() == 0)
    }

    /// The copies are for repairs, and mustn't fill the iPhone: past the limit the oldest go.
    @Test func dropsTheOldestPastItsLimit() throws {
        let size = try sealed(batch(1)).encoded.count
        let kept = try KeptBatches(directory: temporaryDirectory(), byteLimit: size * 2 + size / 2)
        for sequence: UInt64 in 1...4 { try kept.keep(sealed(batch(sequence))) }
        #expect(try kept.envelopes(for: left([3, 4]))?.count == 2)
        #expect(try kept.envelopes(for: left([2, 3, 4])) == nil)
        #expect(try kept.byteCount() <= size * 2 + size / 2)
    }
}

/// The iPhone sending to every paired device (docs/devices.md). With one device it is what the fallback to the relay was.
@Suite struct DeviceFanoutTests {
    let mac = UUID(), laptop = UUID()

    private func sequences(on transport: SwitchableTransport) async throws -> [UInt64] {
        try await transport.stored.pull(after: nil).envelopes.map { try SealedEnvelope(encoded: $0).header.sequence }
    }

    @Test func sendsDirectlyWhenTheMacIsReachable() async throws {
        let direct = SwitchableTransport(reachable: true), relay = InMemoryTransport(), relayed = Tally()
        let transport = DeviceFanout(routes: [.init(deviceID: mac, direct: direct, usesRelay: true)], relay: relay, onRelay: relayed.add)
        try await transport.push(sealed(batch(1)))
        #expect(await direct.stored.pull(after: nil).envelopes.count == 1)
        #expect(await relay.pull(after: nil).envelopes.isEmpty)
        #expect(relayed.value == 0)
    }

    @Test func usesTheRelayAndSkipsTheMacForAWhileAfterAFailure() async throws {
        let direct = SwitchableTransport(reachable: false), relay = InMemoryTransport(), clock = ManualClock(), relayed = Tally()
        let transport = DeviceFanout(routes: [.init(deviceID: mac, direct: direct, usesRelay: true)], relay: relay,
                                     retryAfter: 60, now: { clock.now }, onRelay: relayed.add)

        for sequence in 1...3 { try await transport.push(sealed(batch(UInt64(sequence)))) }
        #expect(await relay.pull(after: nil).envelopes.count == 3)
        #expect(relayed.sequences == [1, 2, 3], "told which batches the relay took, not only how many")
        #expect(relayed.devices == [[mac], [mac], [mac]])
        // Only the first push waited for the Mac.
        #expect(await direct.attempts == 1)

        // A minute later it tries the Mac again, and keeps using it once it answers.
        await direct.setReachable(true)
        clock.advance(61)
        try await transport.push(sealed(batch(4)))
        try await transport.push(sealed(batch(5)))
        #expect(await direct.attempts == 3)
        #expect(await direct.stored.pull(after: nil).envelopes.count == 2)
        #expect(relayed.value == 3)
    }

    @Test func failsWhenBothRoutesFail() async throws {
        let relayed = Tally()
        let transport = DeviceFanout(routes: [.init(deviceID: mac, direct: SwitchableTransport(reachable: false), usesRelay: true)],
                                     relay: SwitchableTransport(reachable: false), onRelay: relayed.add)
        await #expect(throws: SwitchableTransport.Unreachable.self) { try await transport.push(sealed(batch(1))) }
        // Nothing reached the relay, so nothing counts as sent there.
        #expect(relayed.value == 0)
    }

    /// One relay push covers every device that uses the relay; a device without it still needs its own copy.
    @Test func theRelayTakesOneCopyForEveryDeviceThatUsesIt() async throws {
        let relay = InMemoryTransport(), relayed = Tally(), third = UUID()
        let away = SwitchableTransport(reachable: false), alsoAway = SwitchableTransport(reachable: false)
        let home = SwitchableTransport(reachable: true)
        let transport = DeviceFanout(routes: [.init(deviceID: mac, direct: away, usesRelay: true),
                                              .init(deviceID: laptop, direct: alsoAway, usesRelay: true),
                                              .init(deviceID: third, direct: home, usesRelay: false)],
                                     relay: relay, onRelay: relayed.add)
        try await transport.push(sealed(batch(1)))
        #expect(await relay.pull(after: nil).envelopes.count == 1)
        #expect(relayed.devices == [[mac, laptop]])
        #expect(try await sequences(on: home) == [1])
    }

    /// Devices are tried at the same time. In turn, each one that is away would wait out its time before the relay got
    /// the batch, and a background wake isn't long enough for two.
    @Test func devicesAreTriedAtTheSameTime() async throws {
        let inFlight = SlowToFailTransport.InFlight(), relay = InMemoryTransport(), relayed = Tally()
        let home = SwitchableTransport(reachable: true), third = UUID()
        let transport = DeviceFanout(routes: [.init(deviceID: mac, direct: SlowToFailTransport(inFlight: inFlight), usesRelay: true),
                                              .init(deviceID: laptop, direct: SlowToFailTransport(inFlight: inFlight), usesRelay: true),
                                              .init(deviceID: third, direct: home, usesRelay: false)],
                                     relay: relay, onRelay: relayed.add)
        try await transport.push(sealed(batch(1)))
        #expect(inFlight.most == 2)
        // And the outcome is as it was: the relay for the two that are away, in the devices' order, and the third directly.
        #expect(relayed.devices == [[mac, laptop]])
        #expect(try await sequences(on: home) == [1])
    }

    /// When a relay drops batches before an offline device collects them, the iPhone resends only the kept sealed
    /// envelopes to that device rather than restarting a full history sync.
    @Test func aDeviceThatMissedWhatTheRelayTookGetsOnlyThatAgain() async throws {
        let home = SwitchableTransport(reachable: true), away = SwitchableTransport(reachable: false), clock = ManualClock()
        let kept = try KeptBatches(directory: temporaryDirectory()), left = LeftBehind()
        let fanout = DeviceFanout(routes: [.init(deviceID: mac, direct: home, usesRelay: true),
                                           .init(deviceID: laptop, direct: away, usesRelay: true)],
                                  relay: InMemoryTransport(), now: { clock.now },
                                  onRelay: { envelope, _ in
            try? kept.keep(envelope)
            left.note(envelope)
        })
        let fixture = try Fixture(transport: fanout)
        let outbox = try fixture.outbox(), engine = try fixture.engine(FakeSource())
        for sequence: UInt64 in 1...3 { try await outbox.enqueue(sealed(batch(sequence))) }
        #expect(await engine.flush().error == nil)
        #expect(try await outbox.count() == 0, "the relay took them for the one away")
        #expect(left.value.runs == [1...3])

        // The device is back, and says the relay had none of it. Only what it lacks is queued again.
        let lacking = try #require(try kept.envelopes(for: left.value))
        try await engine.sendAgain(lacking)
        await fanout.sendAgain(to: laptop, from: 1, of: testStream)
        await away.setReachable(true)
        clock.advance(61)
        #expect(await engine.flush().error == nil)
        #expect(try await sequences(on: away) == [1, 2, 3])
        #expect(try await sequences(on: home) == [1, 2, 3], "the device that had them isn't sent them twice")
        #expect(await home.attempts == 3)
        #expect(try await outbox.count() == 0)
    }

    /// Asking for a batch to be sent again never moves a device forward: it would then skip what it hasn't got.
    @Test func sendingAgainNeverMovesADeviceForward() async throws {
        let away = SwitchableTransport(reachable: false)
        let fanout = DeviceFanout(routes: [.init(deviceID: mac, direct: away, usesRelay: true)], relay: InMemoryTransport())
        try await fanout.push(sealed(batch(1)))
        await fanout.sendAgain(to: mac, from: 5, of: testStream)
        #expect(await fanout.marks.marks[mac]?.sequence == 1)
        await fanout.sendAgain(to: mac, from: 1, of: UUID())
        #expect(await fanout.marks.marks[mac]?.sequence == 1, "another stream's numbers mean nothing here")
        await fanout.sendAgain(to: mac, from: 1, of: testStream)
        #expect(await fanout.marks.marks[mac]?.sequence == 0)
    }

    /// A device that is away doesn't hold the others back, and gets everything it missed, in order, once it is back.
    @Test func aDeviceThatIsAwayDoesntHoldBackTheOthers() async throws {
        let home = SwitchableTransport(reachable: true), away = SwitchableTransport(reachable: false), clock = ManualClock()
        let fixture = try Fixture(transport: DeviceFanout(routes: [.init(deviceID: mac, direct: home, usesRelay: false),
                                                                   .init(deviceID: laptop, direct: away, usesRelay: false)],
                                                          relay: nil, now: { clock.now }))
        let outbox = try fixture.outbox()
        for sequence: UInt64 in 1...3 { try await outbox.enqueue(sealed(batch(sequence))) }
        let engine = try fixture.engine(FakeSource())

        let first = await engine.flush()
        #expect(try await sequences(on: home) == [1, 2, 3])
        #expect(await away.attempts == 1, "tried once, then given nothing after what it missed")
        #expect(first.sent == 0, "sent counts only what every device has")
        #expect(first.error is DeliveryIncomplete)
        #expect(try await outbox.count() == 3, "kept for the device that is away")

        // Within the minute nothing is tried again; after it, the device gets all three, oldest first.
        try await outbox.enqueue(sealed(batch(4)))
        _ = await engine.flush()
        #expect(try await sequences(on: home) == [1, 2, 3, 4])
        #expect(await away.attempts == 1)
        await away.setReachable(true)
        clock.advance(61)
        let second = await engine.flush()
        #expect(try await sequences(on: away) == [1, 2, 3, 4])
        #expect(second.error == nil)
        #expect(try await outbox.count() == 0)
    }

    /// Sending while reading goes on for the devices in reach while one is away, so a long first sync fills them in as
    /// it goes rather than at the end (sync-format.md, rule 6).
    @Test func aDeviceThatIsAwayDoesntStopSendingWhileReading() async throws {
        let home = SwitchableTransport(reachable: true), away = SwitchableTransport(reachable: false)
        let fixture = try Fixture(transport: DeviceFanout(routes: [.init(deviceID: mac, direct: home, usesRelay: false),
                                                                   .init(deviceID: laptop, direct: away, usesRelay: false)],
                                                          relay: nil))
        let source = WatchingSource(home, pages: 3)
        let result = try await fixture.engine(source).sync()
        #expect(await source.sentBeforeEachPage == [0, 1, 2], "each batch reached the Mac in reach before the next page was read")
        #expect(try await sequences(on: home) == [1, 2, 3])
        #expect(await away.attempts == 1, "the one away is tried once, not once a batch")
        #expect(result.error is DeliveryIncomplete)
        #expect(result.remaining == 3)
    }

    /// With every device out of reach the flush stops at the first envelope, as with one Mac.
    @Test func noDeviceReachableStopsTheFlush() async throws {
        let away = SwitchableTransport(reachable: false), alsoAway = SwitchableTransport(reachable: false)
        let fixture = try Fixture(transport: DeviceFanout(routes: [.init(deviceID: mac, direct: away, usesRelay: false),
                                                                   .init(deviceID: laptop, direct: alsoAway, usesRelay: false)],
                                                          relay: nil))
        for sequence: UInt64 in 1...3 { try await fixture.outbox().enqueue(sealed(batch(sequence))) }
        let result = try await fixture.engine(FakeSource()).flush()
        #expect(result.error is SwitchableTransport.Unreachable)
        #expect(await away.attempts == 1)
        #expect(await alsoAway.attempts == 1)
    }

    /// What each device has survives a relaunch, so a device that has an envelope isn't sent it again.
    @Test func remembersWhatEachDeviceHasAcrossLaunches() async throws {
        let file = try temporaryDirectory().appendingPathComponent("delivered.json")
        let home = SwitchableTransport(reachable: true), away = SwitchableTransport(reachable: false)
        let routes: [DeviceFanout.Route] = [.init(deviceID: mac, direct: home, usesRelay: false),
                                            .init(deviceID: laptop, direct: away, usesRelay: false)]
        await #expect(throws: DeliveryIncomplete.self) { try await DeviceFanout(routes: routes, relay: nil, marksFile: file).push(sealed(batch(1))) }

        await away.setReachable(true)
        try await DeviceFanout(routes: routes, relay: nil, marksFile: file).push(sealed(batch(1)))
        #expect(try await sequences(on: home) == [1], "not sent again to the device that had it")
        #expect(try await sequences(on: away) == [1])
        let marks = await DeviceFanout(routes: routes, relay: nil, marksFile: file).marks
        #expect(marks.waiting(for: laptop, of: [1, 2], in: testStream) == 1)
        #expect(marks.waiting(for: mac, of: [1, 2], in: UUID()) == 2, "a mark in another stream covers nothing")
    }
}

/// Hands out `pages` pages of one sample each, noting how many batches the watched device held as each was asked for.
private actor WatchingSource: ChangeSource {
    let watched: SwitchableTransport
    var pagesLeft: Int
    private(set) var sentBeforeEachPage: [Int] = []

    init(_ watched: SwitchableTransport, pages: Int) {
        self.watched = watched
        pagesLeft = pages
    }

    func changes(for metric: HealthMetric, after anchor: Data?) async -> SourceChanges {
        sentBeforeEachPage.append(await watched.stored.pull(after: nil).envelopes.count)
        pagesLeft -= 1
        return SourceChanges(upserts: [sample(.heartRate, value: Double(pagesLeft))], deletions: [],
                             anchor: Data([UInt8(pagesLeft)]), hasMore: pagesLeft > 0)
    }
}

/// A stopped sync mustn't wait out a relay request: cancelling the caller cancels the request.
@Test func cancellingARelayRequestStopsIt() async throws {
    // A private address nothing answers on, so the request would otherwise wait for its timeout.
    let relay = try #require(URL(string: "http://10.255.255.1:9"))
    let started = Date()
    let request = Task { try await RelayTransport(baseURL: relay, datasetID: UUID(), token: "token").status() }
    try await Task.sleep(for: .milliseconds(200))
    request.cancel()
    await #expect(throws: (any Error).self) { try await request.value }
    #expect(Date().timeIntervalSince(started) < 5)
}
