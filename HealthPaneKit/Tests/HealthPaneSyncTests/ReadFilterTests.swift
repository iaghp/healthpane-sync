import Foundation
import HealthPaneSecurity
import Testing
@testable import HealthPaneSync

private let noon = Date(timeIntervalSince1970: 1_800_000_000)

private func sample(_ metric: HealthMetric = .heartRate, at seconds: TimeInterval, from source: String? = "watch") -> HealthSample {
    let start = noon.addingTimeInterval(seconds)
    return HealthSample(id: UUID(), metric: metric, start: start, end: start, value: 60, source: source)
}

/// A fake Health store with its own answer to each question, so a test can tell which one the wrapper asked.
private struct Health: ChangeSource {
    var changed: [HealthSample] = []
    var inPeriod: [HealthSample] = []
    var first: Date?
    var readable = Date.distantPast
    let deleted = UUID()

    func changes(for metric: HealthMetric, after anchor: Data?) -> SourceChanges {
        SourceChanges(upserts: changed, deletions: [deleted], anchor: Data("changed".utf8), hasMore: false)
    }

    func changes(for metric: HealthMetric, overlapping period: DateInterval, after anchor: Data?) -> SourceChanges {
        SourceChanges(upserts: inPeriod, deletions: [deleted], anchor: Data("period".utf8), hasMore: true)
    }

    func earliestSample(of metric: HealthMetric) -> Date? { first }
    func earliestReadable(_ metric: HealthMetric) -> Date { readable }
}

@Suite struct ReadFilterTests {
    @Test func nothingSetKeepsEverything() {
        #expect(ReadFilter().keeps(sample(at: -1_000_000)))
        #expect(ReadFilter().keeps(sample(at: 0, from: nil)))
    }

    @Test func samplesThatStartBeforeTheDateArentSent() {
        var filter = ReadFilter()
        filter.from = noon
        #expect(!filter.keeps(sample(at: -1)))
        #expect(filter.keeps(sample(at: 0)), "the date itself is in")
        #expect(!filter.keeps(sample(at: -1, from: nil)), "whoever wrote it")
    }

    @Test func aSourceTurnedOffStopsFromThenOn() {
        var filter = ReadFilter()
        filter.off = ["watch": noon]
        #expect(filter.keeps(sample(at: -1)), "sent before it was turned off, and stays as it is")
        #expect(!filter.keeps(sample(at: 0)))
        #expect(!filter.keeps(sample(at: 60)))
        #expect(filter.keeps(sample(at: 60, from: "scale")), "another source")
        #expect(filter.keeps(sample(at: 60, from: nil)), "no source to turn off")
    }

    @Test func aNewSourceIsOffOnceUserChoseNotToSendNewOnes() {
        var filter = ReadFilter()
        filter.known = ["watch"]
        #expect(filter.keeps(sample(at: 60, from: "scale")), "new sources are sent until opted out")

        filter.newSourcesOffSince = noon
        #expect(!filter.keeps(sample(at: 0, from: "scale")))
        #expect(filter.keeps(sample(at: -1, from: "scale")), "from before the choice")
        #expect(filter.keeps(sample(at: 60)), "a source already known")
        #expect(filter.keeps(sample(at: 60, from: nil)))

        filter.known.insert("scale")
        #expect(filter.keeps(sample(at: 0, from: "scale")), "enabled explicitly")
    }

    /// The medication list carries the time it was read, not a date of its own.
    @Test func theMedicationListIsKeptWhole() {
        var filter = ReadFilter()
        filter.from = noon
        filter.off = ["watch": .distantPast]
        #expect(filter.keeps(sample(.medication, at: -1)))
        #expect(!filter.keeps(sample(.medicationDoseEvent, at: -1)), "a dose has its date")
    }

    /// A looser filter lets older samples through, which no later sync reads by itself. The stretch is owed, saved with
    /// the filter, until every kind of it has been read: an app stopped partway still owes it.
    @Test func whatALooserFilterLetsThroughIsOwedUntilItIsRead() throws {
        var filter = ReadFilter()
        filter.owe(from: noon, to: noon.addingTimeInterval(100))
        filter.owe(from: noon.addingTimeInterval(-50), to: noon.addingTimeInterval(20))
        #expect(filter.owed == DateInterval(start: noon.addingTimeInterval(-50), end: noon.addingTimeInterval(100)), "both stretches")
        let relaunched = try JSONDecoder().decode(ReadFilter.self, from: JSONEncoder().encode(filter))
        #expect(relaunched.owed == filter.owed)
        filter.read(DateInterval(start: noon, end: noon.addingTimeInterval(100)))
        #expect(filter.owed != nil, "a read of part of it settles nothing")
        filter.read(DateInterval(start: noon.addingTimeInterval(-50), end: noon.addingTimeInterval(100)))
        #expect(filter.owed == nil)
        // A filter saved before this decodes, owing nothing.
        let old = try JSONDecoder().decode(ReadFilter.self, from: Data(#"{"off":{},"known":[]}"#.utf8))
        #expect(old.owed == nil)
    }

    @Test func theFilterTravelsAsJSON() throws {
        var filter = ReadFilter()
        filter.from = noon
        filter.off = ["watch": noon]
        filter.known = ["watch", "scale"]
        filter.newSourcesOffSince = noon
        #expect(try JSONDecoder().decode(ReadFilter.self, from: JSONEncoder().encode(filter)) == filter)
    }
}

@Suite struct FilteredSourceTests {
    private let old = sample(at: -60), new = sample(at: 60), other = sample(at: 120, from: "scale")

    private var box: ReadFilterBox {
        var filter = ReadFilter()
        filter.from = noon
        return ReadFilterBox(filter)
    }

    @Test func changesKeepOnlyWhatTheFilterKeeps() async throws {
        let health = Health(changed: [old, new])
        let page = try await FilteredSource(health, filter: box).changes(for: .heartRate, after: nil)
        #expect(page.upserts == [new])
        #expect(page.deletions == [health.deleted], "a deletion of something never sent is harmless")
        #expect(page.anchor == Data("changed".utf8) && !page.hasMore)
    }

    /// The source's own read of a period, not the slow one that reads every change and keeps what overlaps.
    @Test func aPeriodIsReadTheSourcesOwnWayAndFiltered() async throws {
        let health = Health(changed: [sample(at: 0)], inPeriod: [old, new])
        let period = DateInterval(start: noon.addingTimeInterval(-3600), duration: 7200)
        let page = try await FilteredSource(health, filter: box).changes(for: .heartRate, overlapping: period, after: nil)
        #expect(page.upserts == [new])
        #expect(page.deletions == [health.deleted])
        #expect(page.anchor == Data("period".utf8) && page.hasMore)
    }

    @Test func aChangeToTheFilterTakesEffectOnTheNextPage() async throws {
        let box = ReadFilterBox()
        let source = FilteredSource(Health(changed: [new, other]), filter: box)
        #expect(try await source.changes(for: .heartRate, after: nil).upserts == [new, other])

        box.filter.off = ["scale": noon]
        #expect(try await source.changes(for: .heartRate, after: nil).upserts == [new])
    }

    /// The Mac may hold samples from before the date was set. Verify only checks from here on, so they don't read
    /// as a difference.
    @Test func nothingBeforeTheDateIsReadable() async throws {
        let box = box
        let earlier = noon.addingTimeInterval(-86_400), later = noon.addingTimeInterval(86_400)
        #expect(try await FilteredSource(Health(readable: earlier), filter: box).earliestReadable(.heartRate) == noon)
        #expect(try await FilteredSource(Health(readable: later), filter: box).earliestReadable(.heartRate) == later)
        #expect(try await FilteredSource(Health(readable: earlier), filter: ReadFilterBox()).earliestReadable(.heartRate) == earlier)
    }

    @Test func theEarliestSampleIsTheSourcesOwn() async throws {
        let health = Health(changed: [new], first: noon.addingTimeInterval(-86_400))
        #expect(try await FilteredSource(health, filter: box).earliestSample(of: .heartRate) == health.first)
    }

    @Test func aSampleFilteredOutNeverReachesTheOutbox() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let signer = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let sealer = EnvelopeSealer(datasetID: UUID(), key: key, signer: signer)
        let outbox = try Outbox(directory: directory.appendingPathComponent("outbox"))
        let state = try SyncState(file: directory.appendingPathComponent("state.json"))
        var filter = ReadFilter()
        filter.from = noon
        filter.off = ["scale": noon]
        let health = Health(changed: [old, new, other])
        let engine = SyncEngine(source: FilteredSource(health, filter: ReadFilterBox(filter)), outbox: outbox, state: state,
                                transport: InMemoryTransport(), sealer: sealer, metrics: [.heartRate])

        #expect(try await engine.collect() == 1)
        let opener = EnvelopeOpener(keyring: Keyring(datasetID: sealer.datasetID, datasetKeys: [key],
                                                     trustedProducers: [signer.deviceID: signer.publicKey]))
        let batch = try opener.openBatch(try #require(try await outbox.oldest()))
        #expect(batch.upserts == [new])
        #expect(batch.deletions == [health.deleted])
        #expect(await state.anchor(for: .heartRate) == Data("changed".utf8), "read past what the filter left out")
    }
}
