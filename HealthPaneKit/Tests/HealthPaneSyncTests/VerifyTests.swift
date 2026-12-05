import Foundation
import HealthPaneSecurity
import Testing
@testable import HealthPaneSync

private func sample(_ metric: HealthMetric = .heartRate, value: Double = 60, at seconds: TimeInterval,
                    source: String? = "com.apple.health") -> HealthSample {
    let start = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
    return HealthSample(id: UUID(), metric: metric, start: start, end: start.addingTimeInterval(30), value: value, source: source)
}

private func tally(_ samples: [HealthSample]) -> PeriodSummary.Tally {
    var tally = PeriodSummary.Tally()
    for sample in samples { tally.add(sample) }
    return tally
}

@Suite struct SummaryTests {
    @Test func doesNotDependOnOrder() {
        let samples = (0..<200).map { sample(value: Double($0) * 0.1, at: Double($0)) }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<5 {
            #expect(tally(samples.shuffled(using: &generator)) == tally(samples))
        }
    }

    @Test func ignoresTheLastBitsOfValuesAndTimes() {
        var a = sample(value: 0.1 + 0.2, at: 0)
        var b = a
        b.value = 0.3
        #expect(a.value != b.value)
        #expect(tally([a]) == tally([b]), "0.1 + 0.2 and 0.3 are the same reading")
        a.value = -0.0
        b.value = 0
        #expect(tally([a]) == tally([b]), "SQLite reads -0.0 back as 0")
        b = a
        b.start = Date(timeIntervalSince1970: a.start.timeIntervalSince1970.nextUp)
        #expect(tally([a]) == tally([b]), "times are compared in whole milliseconds")
    }

    @Test func aValueWithAnotherMeaningChangesTheChecksumButNotTheFingerprint() {
        let samples = [sample(value: 60, at: 0), sample(value: 64, at: 60)]
        var scaled = samples
        scaled[1].value *= 100
        #expect(tally(scaled).checksum != tally(samples).checksum)
        #expect(tally(scaled).fingerprint == tally(samples).fingerprint)
        #expect(tally(scaled).count == tally(samples).count)
    }

    @Test func aMissingSourceDiffersFromAnEmptyOne() {
        let a = sample(at: 0, source: nil)
        var b = a
        b.source = ""
        #expect(tally([a]) != tally([b]))
    }

    @Test func travelsAsHexAndBack() throws {
        let summary = PeriodSummary(metric: .stepCount, period: UTCMonth.interval(24_318), tally: tally([sample(.stepCount, at: 0)]))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let json = try encoder.encode(summary)
        #expect(String(decoding: json, as: UTF8.self).contains("\"checksum\":\"\(PeriodSummary.hex(summary.checksum))\""))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        #expect(try decoder.decode(PeriodSummary.self, from: json) == summary)
    }
}

@Suite struct UTCMonthTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    @Test func agreesWithTheCalendar() {
        var generator = SystemRandomNumberGenerator()
        // From 1900 to 2100, and the edges of months and leap days.
        var dates = (0..<2_000).map { _ in Date(timeIntervalSince1970: .random(in: -2_208_988_800...4_102_444_800, using: &generator)) }
        dates += [Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: -0.001), Date(timeIntervalSince1970: 951_782_400),
                  Date(timeIntervalSince1970: 951_782_399.999)]
        for date in dates {
            let expected = calendar.dateInterval(of: .month, for: date)!
            #expect(UTCMonth.interval(UTCMonth.index(of: date)) == expected, "\(date)")
        }
    }

    @Test func monthsOverlappingAPeriod() {
        let march = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let thirtyDays = DateInterval(start: march.addingTimeInterval(-86_400 * 10), end: march.addingTimeInterval(86_400 * 20))
        #expect(UTCMonth.months(overlapping: thirtyDays).map(\.start)
                == [calendar.date(from: DateComponents(year: 2026, month: 2, day: 1))!, march])
        // A period that ends exactly where a month starts doesn't reach into it.
        #expect(UTCMonth.months(overlapping: DateInterval(start: march.addingTimeInterval(-1), end: march)).count == 1)
    }
}

@Suite struct ManifestSplitTests {
    @Test func coversThePeriodWithoutSplittingOneStartTime() {
        let period = DateInterval(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 100))
        // Seven samples, three of them at the same millisecond.
        let starts: [Int64] = [1000, 2000, 3000, 3000, 3000, 4000, 99_000]
        let samples = starts.map { (id: UUID(), start: $0) }
        let manifests = PeriodManifest.split(.heartRate, period: period, samples: samples.shuffled(), limit: 2)
        #expect(manifests.first?.start == period.start)
        #expect(manifests.last?.end == period.end)
        for (earlier, later) in zip(manifests, manifests.dropFirst()) { #expect(earlier.end == later.start) }
        #expect(Set(manifests.flatMap(\.ids)) == Set(samples.map(\.id)))
        #expect(manifests.flatMap(\.ids).count == samples.count)
        // Each sample is listed by the manifest whose range holds its start.
        for sample in samples {
            let holder = manifests.first { (milliseconds($0.start)..<milliseconds($0.end)).contains(sample.start) }
            #expect(holder?.ids.contains(sample.id) == true)
        }
        #expect(manifests.contains { Set($0.ids).isSuperset(of: samples[2...4].map(\.id)) }, "one start time stays together")
    }

    @Test func anEmptyPeriodIsOneEmptyManifest() {
        let period = DateInterval(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 100))
        #expect(PeriodManifest.split(.heartRate, period: period, samples: [])
                == [PeriodManifest(metric: .heartRate, start: period.start, end: period.end, ids: [])])
    }
}

@Suite struct ManifestReplicaTests {
    private let stream = UUID()

    private func batch(_ sequence: UInt64, upserts: [HealthSample] = [], manifest: PeriodManifest? = nil) -> ChangeBatch {
        var batch = ChangeBatch(streamID: stream, sequence: sequence, deviceID: "iphone", createdAt: Date(timeIntervalSince1970: Double(sequence)),
                                upserts: upserts, deletions: [])
        batch.manifest = manifest
        return batch
    }

    /// A manifest is information for the Mac, never an instruction: it removes nothing, in any order, with the resend
    /// before it or after.
    @Test func aManifestRemovesNothing() {
        let kept = sample(at: 10), notInHealth = sample(at: 20), outside = sample(at: 200), otherMetric = sample(.stepCount, at: 20)
        let manifest = PeriodManifest(metric: .heartRate, start: kept.start, end: kept.start.addingTimeInterval(100), ids: [kept.id])
        let resend = batch(1, upserts: [kept, notInHealth, outside, otherMetric]), repair = batch(2, manifest: manifest)
        for order in [[resend, repair], [repair, resend], [repair, resend, repair, resend]] {
            var replica = Replica()
            for batch in order { replica.apply(batch) }
            #expect(Set(replica.samples.keys) == [kept.id, notInHealth.id, outside.id, otherMetric.id], "in the order \(order.map(\.sequence))")
        }
    }

    @Test func aBatchWithoutVerifyKeysEncodesAsBefore() throws {
        let json = String(decoding: try BatchCodec.encode(batch(1, upserts: [sample(at: 0)])), as: UTF8.self)
        #expect(!json.contains("summaries") && !json.contains("listing"))
        var withBoth = batch(2)
        withBoth.summaries = [PeriodSummary(metric: .heartRate, period: UTCMonth.interval(24_300), tally: tally([sample(at: 0)]))]
        withBoth.manifest = PeriodManifest(metric: .heartRate, start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1), ids: [UUID()])
        #expect(try BatchCodec.decode(BatchCodec.encode(withBoth)) == withBoth)
    }

    /// Encodes period listings under the `listing` key rather than the legacy `manifest` key so older receivers
    /// that treated `manifest` as destructive never act on it.
    @Test func anEarlierVerifyMacSeesNoManifest() throws {
        struct EarlierReader: Decodable { var manifest: PeriodManifest? }
        var repair = batch(1)
        repair.manifest = PeriodManifest(metric: .heartRate, start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1),
                                         ids: [UUID()])
        let bytes = try BatchCodec.encode(repair)
        #expect(try JSONDecoder().decode(EarlierReader.self, from: bytes).manifest == nil)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("\"manifest\""))
    }

    /// Decodes legacy batches using the `manifest` key into the informational period listing.
    @Test func aManifestFromAnEarlierVerifyIPhoneIsReadAsAListing() throws {
        var repair = batch(1)
        repair.manifest = PeriodManifest(metric: .heartRate, start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1),
                                         ids: [UUID()])
        let earlier = String(decoding: try BatchCodec.encode(repair), as: UTF8.self).replacingOccurrences(of: "\"listing\"", with: "\"manifest\"")
        #expect(try BatchCodec.decode(Data(earlier.utf8)) == repair)
    }
}

@Suite struct VerifyReportTests {
    private let mac = SoftwareSigner(deviceID: UUID())
    private let phone = SoftwareSigner(deviceID: UUID())
    private let key = DatasetKey.generate(version: 1)
    private let datasetID = UUID()
    private let stream = UUID()
    private var phoneKeyring: Keyring { Keyring(datasetID: datasetID, datasetKeys: [key], trustedProducers: [mac.deviceID: mac.publicKey]) }
    private var report: VerifyReport {
        VerifyReport(macID: mac.deviceID, createdAt: Date(timeIntervalSince1970: 1_800_000_000), checked: [stream.uuidString: [3, 5]], differences: [
            .init(metric: .heartRate, start: UTCMonth.interval(24_300).start, end: UTCMonth.interval(24_300).end,
                  phoneCount: 10, macCount: 12, checked: Date(timeIntervalSince1970: 1_799_000_000)),
        ], notRepaired: 1, holdsSince: Date(timeIntervalSince1970: 1_500_000_000))
    }

    @Test func opensAReportFromThePairedMac() throws {
        let sealed = try report.sealed(by: EnvelopeSealer(datasetID: datasetID, key: key, signer: mac))
        #expect(try VerifyReport(opening: sealed, keyring: phoneKeyring, macID: mac.deviceID) == report)
    }

    @Test func ignoresAReportFromAnythingElse() throws {
        let stranger = SoftwareSigner(deviceID: mac.deviceID)
        let attempts: [(String, Data)] = try [
            ("signed by the iPhone", report.sealed(by: EnvelopeSealer(datasetID: datasetID, key: key, signer: phone))),
            ("signed by a key claiming the Mac's ID", report.sealed(by: EnvelopeSealer(datasetID: datasetID, key: key, signer: stranger))),
            ("for another dataset", report.sealed(by: EnvelopeSealer(datasetID: UUID(), key: key, signer: mac))),
            ("sealed with another key", report.sealed(by: EnvelopeSealer(datasetID: datasetID, key: .generate(version: 1), signer: mac))),
            ("a batch, not a report", EnvelopeSealer(datasetID: datasetID, key: key, signer: mac).seal(ChangeBatch(
                streamID: UUID(), sequence: 1, deviceID: "x", createdAt: Date(), upserts: [], deletions: [])).encoded),
        ]
        for (what, sealed) in attempts {
            #expect(throws: (any Error).self, "\(what)") { try VerifyReport(opening: sealed, keyring: phoneKeyring, macID: mac.deviceID) }
        }
        var tampered = try report.sealed(by: EnvelopeSealer(datasetID: datasetID, key: key, signer: mac))
        tampered[tampered.count - 70] ^= 1
        #expect(throws: (any Error).self) { try VerifyReport(opening: tampered, keyring: phoneKeyring, macID: mac.deviceID) }
    }

    /// What the Mac has received and whether it missed history travel inside the signed report, so they are the
    /// Mac's word and not a relay's.
    @Test func carriesWhatTheMacReceivedAndWhetherItMissedHistory() throws {
        var report = report
        report.received = [stream.uuidString: [1...1, 3...41]]
        report.missedHistory = Date(timeIntervalSince1970: 1_799_500_000)
        let sealed = try report.sealed(by: EnvelopeSealer(datasetID: datasetID, key: key, signer: mac))
        let opened = try VerifyReport(opening: sealed, keyring: phoneKeyring, macID: mac.deviceID)
        #expect(opened == report)
        #expect(opened.hasReceived(1, of: stream) && opened.hasReceived(3, of: stream) && opened.hasReceived(41, of: stream))
        #expect(!opened.hasReceived(2, of: stream), "a later batch arrived, which says nothing about this one")
        #expect(!opened.hasReceived(42, of: stream))
        #expect(!opened.hasReceived(1, of: UUID()), "another stream")
    }

    /// Receiving a later sequence number directly does not confirm an earlier sequence number still queued on the relay.
    @Test func aLaterBatchDoesNotVouchForOneStillOnTheRelay() {
        var left = LeftOnRelay()
        left.left(2, of: stream)
        var report = report
        report.received = [stream.uuidString: [1...1, 3...3]]
        left.confirm(with: report)
        #expect(!left.isEmpty)
        report.received = [stream.uuidString: [1...3]]
        left.confirm(with: report)
        #expect(left.isEmpty, "the Mac collected it from the relay")
    }

    @Test func ticksOffEachBatchLeftOnTheRelayByItsOwnNumber() {
        var left = LeftOnRelay()
        for sequence in [5, 6, 7, 9, 10, 20, 8] as [UInt64] { left.left(sequence, of: stream) }
        #expect(left.runs == [5...10, 20...20], "runs, however they arrive")
        var report = report

        report.received = nil
        left.confirm(with: report)
        report.received = [UUID().uuidString: [1...99]]
        left.confirm(with: report)
        #expect(left.runs == [5...10, 20...20], "a Mac that doesn't say, or speaks of another stream, vouches for nothing")

        report.received = [stream.uuidString: [7...8, 1...5]]
        left.confirm(with: report)
        #expect(left.runs == [6...6, 9...10, 20...20])
        report.received = [stream.uuidString: [9...30]]
        left.confirm(with: report)
        #expect(left.runs == [6...6])
        report.received = [stream.uuidString: [1...UInt64.max]]
        left.confirm(with: report)
        #expect(left.isEmpty)

        // The iPhone started over: the old stream's batches no longer matter.
        left.left(3, of: stream)
        let fresh = UUID()
        left.left(1, of: fresh)
        #expect(left.stream == fresh && left.runs == [1...1])
    }

    @Test func whatIsLeftOnTheRelaySurvivesARelaunch() throws {
        var left = LeftOnRelay()
        for sequence in [4, 5, 9] as [UInt64] { left.left(sequence, of: stream) }
        #expect(try JSONDecoder().decode(LeftOnRelay.self, from: JSONEncoder().encode(left)) == left)
    }

    /// A Mac from before these keys says nothing, so nothing is taken as received or asked for.
    @Test func aReportWithoutThemClaimsNothing() throws {
        let sealed = try report.sealed(by: EnvelopeSealer(datasetID: datasetID, key: key, signer: mac))
        let opened = try VerifyReport(opening: sealed, keyring: phoneKeyring, macID: mac.deviceID)
        #expect(!opened.hasReceived(1, of: stream))
        #expect(!VerifyLedger().owesEverything(to: opened))
    }

    @Test func aMacAsksForEverythingAtMostOnceADay() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        func later(_ seconds: TimeInterval) -> Date { first.addingTimeInterval(seconds) }
        #expect(VerifyReport.missedHistory(published: nil, lastGap: nil, now: first) == nil, "no gap, no request")
        #expect(VerifyReport.missedHistory(published: nil, lastGap: first, now: first) == first)
        #expect(VerifyReport.missedHistory(published: first, lastGap: first, now: later(200_000)) == first, "already asked for that gap")
        // A relay that keeps saying history is missing gets one request a day, not one a poll.
        #expect(VerifyReport.missedHistory(published: first, lastGap: later(60), now: later(60)) == first)
        #expect(VerifyReport.missedHistory(published: first, lastGap: later(60), now: later(86_399)) == first)
    }

    /// A second history gap detected within the 24-hour cooldown is deferred until the cooldown elapses rather than dropped.
    @Test func aGapFoundDuringTheDayIsAskedForWhenTheDayIsUp() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let gap = first.addingTimeInterval(3_600), dayUp = first.addingTimeInterval(86_400)
        #expect(VerifyReport.missedHistory(published: first, lastGap: gap, now: gap) == first, "waits")
        let second = VerifyReport.missedHistory(published: first, lastGap: gap, now: dayUp)
        #expect(second == dayUp, "a new request, which the iPhone hasn't answered")
        #expect(VerifyReport.missedHistory(published: second, lastGap: gap, now: dayUp.addingTimeInterval(60)) == second, "and only one")
    }
}

@Suite struct VerifyInboxTests {
    /// The Mac inbox filters out a demo's samples so made-up data never enters a real store: by the ending of
    /// their source, since a demo of another build writes another prefix.
    @Test(arguments: [HealthSample.demoSource, "com.example.HealthPane.demo"])
    func refusesADemosMadeUpSamples(source: String) async throws {
        let phone = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let sealer = EnvelopeSealer(datasetID: UUID(), key: key, signer: phone)
        let real = sample(at: 10), madeUp = sample(at: 20, source: source)
        let transport = InMemoryTransport()
        await transport.push(try sealer.seal(ChangeBatch(streamID: UUID(), sequence: 1, deviceID: "phone", createdAt: Date(),
                                                          upserts: [real, madeUp], deletions: [])))
        let store = ReplicaStore()
        let inbox = try Inbox(transport: transport, keyring: Keyring(datasetID: sealer.datasetID, datasetKeys: [key],
                                                                      trustedProducers: [phone.deviceID: phone.publicKey]),
                              store: store, directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let result = try await inbox.receive()
        #expect(result.applied == 1 && result.upserts == 1)
        #expect(await store.replica.samples == [real.id: real])
    }

    /// With two iPhones on one dataset, one's summaries would miss the other's samples and its manifest would list them as
    /// ones Health doesn't have: Verify's parts are ignored.
    @Test func ignoresVerifyWhileTwoIPhonesShareTheDataset() async throws {
        let first = SoftwareSigner(deviceID: UUID()), second = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let sealer = EnvelopeSealer(datasetID: UUID(), key: key, signer: first)
        let fromSecond = sample(at: 10)
        var repair = ChangeBatch(streamID: UUID(), sequence: 2, deviceID: "first", createdAt: Date(timeIntervalSince1970: 2),
                                 upserts: [], deletions: [])
        repair.manifest = PeriodManifest(metric: .heartRate, start: fromSecond.start.addingTimeInterval(-60),
                                         end: fromSecond.start.addingTimeInterval(60), ids: [])
        repair.summaries = [PeriodSummary(metric: .heartRate, period: UTCMonth.interval(UTCMonth.index(of: fromSecond.start)),
                                          tally: PeriodSummary.Tally())]
        for (phones, ignored) in [([first, second], true), ([first], false)] {
            let transport = InMemoryTransport()
            let store = ReplicaStore()
            await store.apply(ChangeBatch(streamID: UUID(), sequence: 1, deviceID: "second", createdAt: Date(timeIntervalSince1970: 1),
                                          upserts: [fromSecond], deletions: []))
            await transport.push(try sealer.seal(repair))
            let keyring = Keyring(datasetID: sealer.datasetID, datasetKeys: [key],
                                  trustedProducers: Dictionary(uniqueKeysWithValues: phones.map { ($0.deviceID, $0.publicKey) }))
            let inbox = try Inbox(transport: transport, keyring: keyring, store: store,
                                  directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let result = try await inbox.receive()
            #expect((result.manifests, result.checks) == (ignored ? (0, 0) : (1, 1)), "\(phones.count) iPhones")
            #expect(await store.replica.samples[fromSecond.id] != nil, "a manifest never removes")
        }
    }
}

/// A transport whose report fetch answers as told, and whose pushes say whether the direct link was skipped.
private actor ReportRoute: SyncTransport {
    struct Unreachable: Error {}
    let report: Data?
    let fails: Bool
    private(set) var pushes = 0
    private(set) var fetches = 0

    init(report: Data?, fails: Bool = false) {
        self.report = report
        self.fails = fails
    }

    func push(_ envelope: SealedEnvelope) throws {
        pushes += 1
        if fails { throw Unreachable() }
    }
    func pull(after cursor: SyncCursor?) -> PullResult { PullResult(envelopes: [], cursor: cursor, hasMore: false) }
    func fetchReport(from macID: UUID) throws -> Data? {
        fetches += 1
        if fails { throw Unreachable() }
        return report
    }
}

@Suite struct ReportFetchTests {
    @Test func asksTheMacThenTheRelay() async throws {
        let fromMac = Data("mac".utf8), fromRelay = Data("relay".utf8), mac = UUID()
        func route(_ direct: ReportRoute) -> DeviceFanout {
            DeviceFanout(routes: [.init(deviceID: mac, direct: direct, usesRelay: true)], relay: ReportRoute(report: fromRelay))
        }
        #expect(try await route(ReportRoute(report: fromMac)).fetchReport(from: mac) == fromMac)
        #expect(try await route(ReportRoute(report: nil)).fetchReport(from: mac) == fromRelay)
        // An older Mac drops the connection at a message it doesn't know: that's no report, and sends still go to it.
        let direct = ReportRoute(report: nil, fails: true)
        let fanout = route(direct)
        #expect(try await fanout.fetchReport(from: mac) == fromRelay)
        let sealer = EnvelopeSealer(datasetID: UUID(), key: .generate(version: 1), signer: SoftwareSigner(deviceID: UUID()))
        try await fanout.push(sealer.seal(Data(), streamID: UUID(), sequence: 1, batchID: UUID()))
        #expect(await direct.pushes == 1)
        // That push failed too, so sends skip the direct link for a while; so does asking, rather than wait it out.
        #expect(try await fanout.fetchReport(from: mac) == fromRelay)
        #expect(await direct.fetches == 1)
    }
}

@Suite struct VerifyLedgerTests {
    private let mac = UUID()
    private let stream = UUID()

    private func difference(_ month: Int64, checked: TimeInterval = 100) -> VerifyReport.Difference {
        .init(metric: .heartRate, start: UTCMonth.interval(month).start, end: UTCMonth.interval(month).end, phoneCount: 1, macCount: 2,
              checked: Date(timeIntervalSince1970: checked))
    }

    private func report(at seconds: TimeInterval, answering checks: [UInt64], _ differences: [VerifyReport.Difference],
                        notRepaired: Int = 0) -> VerifyReport {
        VerifyReport(macID: mac, createdAt: Date(timeIntervalSince1970: seconds), checked: [stream.uuidString: checks],
                     differences: differences, notRepaired: notRepaired)
    }

    private func result(manifests: Int = 0, unsteady: Bool = false, unreadable: Bool = false) -> SyncEngine.VerifyResult {
        var result = SyncEngine.VerifyResult(flush: SyncEngine.FlushResult(sent: 0, remaining: 0, error: nil))
        result.manifests = manifests
        if unsteady { result.unsteady = [.heartRate] }
        if unreadable { result.unreadable = [.heartRate] }
        return result
    }

    @Test func waitsUntilAReportAnswersTheChecks() {
        var ledger = VerifyLedger()
        ledger.sent(checks: [10, 11], in: stream)
        _ = ledger.take(report(at: 150, answering: [9], []))
        #expect(ledger.awaiting != nil && ledger.answer == nil, "the Mac hasn't compared them yet")
        _ = ledger.take(report(at: 160, answering: [9, 10, 11], []))
        #expect(ledger.awaiting == nil)
        #expect(ledger.answer == VerifyLedger.Answer(at: Date(timeIntervalSince1970: 160), differences: 0, notRepaired: 0))
    }

    /// A later check can reach the Mac over Wi-Fi while an earlier one is still on the relay: the Mac has then compared
    /// a newer check than the earlier, but not the earlier.
    @Test func aLaterCheckAnsweredFirstDoesNotAnswerAnEarlierOne() {
        var ledger = VerifyLedger()
        ledger.sent(checks: [10], in: stream)
        ledger.sent(checks: [20], in: stream)
        _ = ledger.take(report(at: 150, answering: [20], []))
        #expect(ledger.awaiting != nil && ledger.answer == nil)
        _ = ledger.take(report(at: 160, answering: [20, 10], []))
        #expect(ledger.awaiting == nil && ledger.answer != nil)
    }

    @Test func checksOfAnOlderStreamNoLongerWait() {
        var ledger = VerifyLedger()
        ledger.sent(checks: [10], in: UUID())
        ledger.sent(checks: [1], in: stream)
        _ = ledger.take(report(at: 150, answering: [1], []))
        #expect(ledger.awaiting == nil)
    }

    /// The years drawn under Verify: each keeps its last result across runs, a year with a month that differs is
    /// amber wherever it is, and a run that checked nothing keeps what the last one covered.
    @Test func eachYearKeepsItsLastResult() {
        var ledger = VerifyLedger()
        // Months 24 299 to 24 301 are December 2024 to February 2025; 24 324 is January 2027.
        var run = result()
        run.checks = 6
        run.kinds = 2
        run.months = 24_299...24_301
        ledger.ran(run)
        ledger.ran(result())
        #expect(ledger.covered.map { [$0.months, $0.kinds, $0.firstYear, $0.lastYear] } == [6, 2, 2024, 2025])
        ledger.sent(checks: [10], in: stream)
        #expect(ledger.checkedYears == nil, "no answer yet")
        _ = ledger.take(report(at: 200, answering: [10], [difference(24_300), difference(24_324)]))
        #expect(ledger.checkedYears == [2024: true, 2025: false, 2027: false])

        // A later check of 2027 alone, with nothing differing any more: 2024 keeps its result, and 2025 is repaired.
        run.months = 24_324...24_324
        ledger.ran(run)
        ledger.sent(checks: [11], in: stream)
        _ = ledger.take(report(at: 210, answering: [10, 11], []))
        #expect(ledger.checkedYears == [2024: true, 2025: true, 2027: true])

        // A month the Mac gave up on, in a year it names, beside a difference it wants repaired: only those two years.
        ledger.sent(checks: [12], in: stream)
        var named = report(at: 220, answering: [10, 11, 12], [difference(24_300)], notRepaired: 1)
        named.unrepaired = [2024]
        _ = ledger.take(named)
        #expect(ledger.checkedYears == [2024: false, 2025: false, 2027: true])

        // A Mac that only counts them: the month may be in any year, so none is shown as matching, even with a
        // difference named elsewhere.
        _ = ledger.take(report(at: 230, answering: [10, 11, 12], [], notRepaired: 0))
        #expect(ledger.checkedYears == [2024: true, 2025: true, 2027: true])
        _ = ledger.take(report(at: 240, answering: [10, 11, 12], [difference(24_300, checked: 300)], notRepaired: 1))
        #expect(ledger.checkedYears == [2024: false, 2025: false, 2027: false])
    }

    @Test func repairsAFewAtATimeAndEachOnceItIsQueued() {
        var ledger = VerifyLedger()
        ledger.sent(checks: [10], in: stream)
        let differences = (0..<6).map { difference(24_300 + $0) }
        let first = ledger.take(report(at: 200, answering: [10], differences), limit: 4)
        #expect(first == Array(differences.prefix(4)))
        for difference in first { ledger.finished(difference, with: result(manifests: 1)) }
        #expect(ledger.awaiting != nil, "two are left, so the next sync asks again")
        let rest = ledger.take(report(at: 200, answering: [10], differences), limit: 4)
        #expect(rest == Array(differences.suffix(2)))
        for difference in rest { ledger.finished(difference, with: result(manifests: 1)) }
        #expect(ledger.awaiting == nil)
        #expect(ledger.take(report(at: 210, answering: [10], differences)).isEmpty)
        // A new check of a period repaired before is a new difference.
        #expect(ledger.take(report(at: 220, answering: [10], [difference(24_300, checked: 300)])).count == 1)
    }

    /// With more than one device, each one's reports are told old from new by its own clock: one whose clock runs
    /// ahead mustn't make every other device's report look out of date.
    @Test func oneDevicesClockAheadDoesNotHideAnothersReport() {
        var ledger = VerifyLedger()
        ledger.sent(checks: [10], in: stream)
        let ahead = VerifyReport(macID: UUID(), createdAt: Date(timeIntervalSince1970: 9_000), checked: [:], differences: [], notRepaired: 0)
        _ = ledger.take(ahead)
        let differing = difference(24_300)
        #expect(ledger.take(report(at: 200, answering: [10], [differing])) == [differing])
        // Its own earlier report is still out of date.
        #expect(ledger.take(report(at: 150, answering: [10], [difference(24_301)])).isEmpty)
    }

    /// The phone locked, or Health kept changing, before a repair was queued: the difference is tried again.
    @Test func aRepairThatWasNotQueuedIsTriedAgain() {
        var ledger = VerifyLedger()
        ledger.sent(checks: [10], in: stream)
        let differing = difference(24_300)
        #expect(ledger.take(report(at: 200, answering: [10], [differing])) == [differing])
        // Cut short: nothing finished.
        #expect(ledger.take(report(at: 201, answering: [10], [differing])) == [differing])
        ledger.finished(differing, with: result(unsteady: true))
        #expect(ledger.awaiting != nil)
        #expect(ledger.take(report(at: 202, answering: [10], [differing])) == [differing])
        ledger.finished(differing, with: result(manifests: 1))
        #expect(ledger.take(report(at: 203, answering: [10], [differing])).isEmpty)
        #expect(ledger.awaiting == nil)
    }

    /// Months the Mac gave up on, or the iPhone can't vouch for, still differ: never "every month matches".
    @Test func periodsNotRepairedAreNotAMatch() {
        var ledger = VerifyLedger()
        ledger.sent(checks: [10], in: stream)
        #expect(ledger.take(report(at: 200, answering: [10], [], notRepaired: 2)).isEmpty)
        #expect(ledger.answer == VerifyLedger.Answer(at: Date(timeIntervalSince1970: 200), differences: 0, notRepaired: 2))
        #expect(ledger.awaiting == nil)

        let outside = difference(24_300)
        ledger.sent(checks: [11], in: stream)
        #expect(ledger.take(report(at: 300, answering: [10, 11], [outside])) == [outside])
        ledger.finished(outside, with: result(unreadable: true))
        #expect(ledger.answer?.notRepaired == 1 && ledger.answer?.differences == 0)
        #expect(ledger.awaiting == nil)
        #expect(ledger.take(report(at: 310, answering: [10, 11], [outside])).isEmpty, "not tried again for this check")
        #expect(ledger.answer?.notRepaired == 1)
    }

    /// Reports retain at most the newest 1,000 check sequences. An older unconfirmed check stops waiting once evicted,
    /// but remains marked unconfirmed rather than matching.
    @Test func aCheckRetiredByAFullReportIsNotAMatch() {
        var ledger = VerifyLedger()
        ledger.sent(checks: Array(1...1_001), in: stream)
        _ = ledger.take(report(at: 200, answering: Array(2...1_001), []))
        #expect(ledger.awaiting == nil)
        #expect(ledger.answer?.unconfirmed == 1)
        #expect(ledger.answer?.isMatch == false)
        // A later run, whose every check is listed, is a match again.
        ledger.sent(checks: [1_002], in: stream)
        _ = ledger.take(report(at: 300, answering: [1_002], []))
        #expect(ledger.answer?.isMatch == true)
    }

    /// An evicted check stays unconfirmed across subsequent repair reports until a new verify run replaces the answer.
    @Test func aRetiredCheckStaysUnconfirmedThroughRepairs() {
        var ledger = VerifyLedger()
        ledger.sent(checks: Array(1...1_001), in: stream)
        let differing = difference(24_300)
        #expect(ledger.take(report(at: 200, answering: Array(2...1_001), [differing])) == [differing])
        #expect(ledger.answer?.unconfirmed == 1)
        ledger.sent(checks: [1_002], in: stream, repair: true)
        ledger.finished(differing, with: result(manifests: 1))
        _ = ledger.take(report(at: 300, answering: Array(3...1_002), []))
        #expect(ledger.answer?.differences == 0 && ledger.answer?.unconfirmed == 1)
        #expect(ledger.answer?.isMatch == false)
        ledger.sent(checks: [1_003], in: stream)
        _ = ledger.take(report(at: 400, answering: Array(4...1_003), []))
        #expect(ledger.answer?.isMatch == true, "a new run's answer")
    }

    @Test func rollsBackAMonthAtATimeAndRechecksRecentMonthsDaily() {
        var rolling = VerifyLedger.Rolling()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let current = UTCMonth.index(of: now)
        let earliest = UTCMonth.interval(current - 4).start
        #expect(rolling.next(now: now, earliest: earliest) == DateInterval(start: UTCMonth.interval(current - 1).start, end: now))
        let later = now.addingTimeInterval(3_600)
        #expect([0, 1, 2, 3].map { _ in rolling.next(now: later, earliest: earliest) }
                == [current - 2, current - 3, current - 4, current - 2].map(UTCMonth.interval), "back to the start, then over")
        #expect(rolling.next(now: now.addingTimeInterval(86_400), earliest: earliest).end == now.addingTimeInterval(86_400),
                "a day on, the recent months again")
    }

    @Test func ignoresAnOlderReport() {
        var ledger = VerifyLedger()
        _ = ledger.take(report(at: 200, answering: [], []))
        #expect(ledger.take(report(at: 199, answering: [], [difference(24_300)])).isEmpty, "replayed from before")
    }

    /// The Mac repeats its request for the whole history in every report, and a relay can replay any of them.
    @Test func sendsEverythingOncePerRequestFromTheMac() throws {
        var ledger = VerifyLedger()
        var asking = report(at: 300, answering: [], [])
        #expect(!ledger.owesEverything(to: asking), "the Mac asks for nothing")
        asking.missedHistory = Date(timeIntervalSince1970: 250)
        #expect(ledger.owesEverything(to: asking))
        #expect(ledger.owesEverything(to: asking), "still owed until the iPhone has started over")
        ledger.startedOver(for: asking, at: Date(timeIntervalSince1970: 300))
        #expect(!ledger.owesEverything(to: asking), "the same request, in a later report or a replayed one")

        let nextWeek = Date(timeIntervalSince1970: 700_000)
        var again = report(at: 600_900, answering: [], [])
        again.missedHistory = Date(timeIntervalSince1970: 600_800)
        #expect(ledger.owesEverything(to: again, now: nextWeek), "the Mac missed history again")
        ledger.startedOver(for: again, at: nextWeek)
        #expect(!ledger.owesEverything(to: asking, now: nextWeek), "the older request, replayed after the newer one was answered")

        // What was answered survives a relaunch.
        let saved = try JSONDecoder().decode(VerifyLedger.self, from: JSONEncoder().encode(ledger))
        #expect(!saved.owesEverything(to: again, now: nextWeek))
    }

    /// Sending one Mac the batches kept for it answers that Mac only. Another that asked before still lacks what it
    /// missed: counted as answered, it would never be sent it, since a Mac doesn't ask again without a new gap.
    @Test func sendingOneMacWhatItMissedAnswersOnlyThatMac() throws {
        var ledger = VerifyLedger()
        let other = UUID(), now = Date(timeIntervalSince1970: 400)
        var first = report(at: 300, answering: [], []), second = report(at: 300, answering: [], [])
        first.missedHistory = Date(timeIntervalSince1970: 250)
        second.macID = other
        second.missedHistory = Date(timeIntervalSince1970: 260)

        ledger.sentKeptAgain(for: first, at: now)
        #expect(!ledger.owesEverything(to: first, now: now), "answered, in this report or a replayed one")
        #expect(ledger.owesEverything(to: second, now: now), "the other Mac is still owed what it missed")
        ledger.sentKeptAgain(for: second, at: now)
        #expect(!ledger.owesEverything(to: second, now: now))
        #expect(!ledger.owesEverything(to: first, now: now.addingTimeInterval(7 * 86_400)), "nor when the day is up: it was answered")

        // A Mac that dates a new request in every report isn't sent its batches at every sync, and its limit is its own.
        var again = first
        again.missedHistory = Date(timeIntervalSince1970: 500)
        #expect(!ledger.owesEverything(to: again, now: Date(timeIntervalSince1970: 600)))
        #expect(ledger.owesEverything(to: again, now: now.addingTimeInterval(86_400)), "a real new gap, once the day is up")

        // Starting over answers everyone, as before.
        ledger.startedOver(for: again, at: now.addingTimeInterval(86_400))
        var late = second
        late.missedHistory = Date(timeIntervalSince1970: 1_000)
        #expect(!ledger.owesEverything(to: late, now: now.addingTimeInterval(86_400)))

        // What was answered survives a relaunch.
        var kept = VerifyLedger()
        kept.sentKeptAgain(for: first, at: now)
        let saved = try JSONDecoder().decode(VerifyLedger.self, from: JSONEncoder().encode(kept))
        #expect(!saved.owesEverything(to: first, now: now) && saved.owesEverything(to: second, now: now))
    }

    /// A Mac asks at most once a day. The iPhone keeps to that too, so a paired device that dates a new request in every
    /// report can't make it read and send the whole history at every sync.
    @Test func sendsEverythingAtMostOnceADayWhateverTheReportsSay() {
        var ledger = VerifyLedger()
        let start = Date(timeIntervalSince1970: 1_000_000)
        var asking = report(at: 1_000_000, answering: [], [])
        asking.missedHistory = start
        #expect(ledger.owesEverything(to: asking, now: start))
        ledger.startedOver(for: asking, at: start)

        var insisting = report(at: 1_000_600, answering: [], [])
        insisting.missedHistory = start.addingTimeInterval(600)
        #expect(!ledger.owesEverything(to: insisting, now: start.addingTimeInterval(601)), "a newer request, ten minutes on")
        #expect(ledger.owesEverything(to: insisting, now: start.addingTimeInterval(86_401)), "answered once the day is up")
    }

    /// Starting over sends everything to every device, so it answers what another device asked before it too.
    @Test func oneStartOverAnswersWhatEveryDeviceAskedBeforeIt() {
        var ledger = VerifyLedger()
        var mini = report(at: 5_000, answering: [], []), air = report(at: 5_000, answering: [], [])
        mini.missedHistory = Date(timeIntervalSince1970: 4_000)
        air.missedHistory = Date(timeIntervalSince1970: 4_500)
        ledger.startedOver(for: mini, at: Date(timeIntervalSince1970: 5_000))
        #expect(!ledger.owesEverything(to: air, now: Date(timeIntervalSince1970: 500_000)))
    }

    /// A new device on the relay finds the history from before it joined gone and asks for everything (docs/devices.md).
    /// The start-over for the first device, or the copy from the others for a later one, already answers that, so the
    /// iPhone doesn't send its whole history again. A request a day later still counts.
    @Test func aNewDevicesFirstRequestIsAlreadyAnswered() {
        var ledger = VerifyLedger()
        var first = report(at: 1_200, answering: [], [])
        ledger.newDeviceAdded(first.macID, at: Date(timeIntervalSince1970: 1_000))
        first.missedHistory = Date(timeIntervalSince1970: 1_100)
        #expect(!ledger.owesEverything(to: first))
        var later = report(at: 100_000, answering: [], [])
        later.missedHistory = Date(timeIntervalSince1970: 1_000 + 86_401)
        #expect(ledger.owesEverything(to: later))

        // Another device's request the same day is its own: it really missed history, and is answered.
        var other = report(at: 1_200, answering: [], [])
        other.macID = UUID()
        other.missedHistory = Date(timeIntervalSince1970: 1_100)
        #expect(ledger.owesEverything(to: other))
    }
}
