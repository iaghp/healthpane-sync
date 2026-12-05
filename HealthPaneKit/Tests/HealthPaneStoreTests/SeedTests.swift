#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
import HealthPaneSecurity
import HealthPaneSync
@testable import HealthPaneStore

// Seeding a device added beside others from one that has the history (docs/devices.md): pages cut from one database
// and applied to another, with each sample's own version, so the stream and the seed together end in the same data.

private let stream = UUID()

private func batch(_ sequence: UInt64, upserts: [HealthSample] = [], deletions: [UUID] = []) -> ChangeBatch {
    ChangeBatch(streamID: stream, sequence: sequence, deviceID: "iphone", createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(sequence)),
                upserts: upserts, deletions: deletions)
}

private func heartRate(_ value: Double, id: UUID = UUID(), at seconds: Double = 0) -> HealthSample {
    let start = Date(timeIntervalSince1970: 1_699_000_000 + seconds)
    return HealthSample(id: id, metric: .heartRate, start: start, end: start, value: value, source: "watch")
}

/// Every page from `database`, as the new device asks for them.
private func seed(from database: HealthDatabase, limit: Int) async throws -> [SeedPage] {
    var pages: [SeedPage] = []
    var after: UUID?
    repeat {
        let page = try await database.seedPage(after: after, limit: limit)
        pages.append(page)
        after = page.next
    } while after != nil
    return pages
}

private func everything(in database: HealthDatabase) async throws -> [UUID: Double] {
    let all = try await database.samples(.heartRate, in: DateInterval(start: .distantPast, end: .distantFuture))
    return Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.value) })
}

@Suite struct SeedTests {
    let kept = UUID(), changed = UUID(), deleted = UUID()
    /// What the iPhone sent the first device: ten samples, one changed later and one deleted later.
    let stream: [ChangeBatch]

    init() {
        stream = [batch(1, upserts: [heartRate(60, id: kept), heartRate(61, id: changed, at: 1), heartRate(62, id: deleted, at: 2)]
                            + (0..<7).map { heartRate(70, at: Double(10 + $0)) }),
                  batch(2, upserts: [heartRate(99, id: changed, at: 1)]),
                  batch(3, deletions: [deleted])]
    }

    private func firstDevice() async throws -> HealthDatabase {
        let database = try HealthDatabase.inMemory()
        for batch in stream { try await database.apply(batch) }
        try await database.commit()
        return database
    }

    @Test func aSeedCopiesSamplesAndTombstonesPageByPage() async throws {
        let first = try await firstDevice()
        let pages = try await seed(from: first, limit: 4)
        #expect(pages.count == 3, "nine samples and a tombstone, four at a time")
        #expect(pages.map(\.count).reduce(0, +) == 10)
        #expect(pages.map(\.total) == [10, 0, 0], "counted once, on the first page")

        let second = try HealthDatabase.inMemory()
        for page in pages { try await second.apply(page) }
        try await second.commit()
        #expect(try await everything(in: second) == everything(in: first))
        #expect(try await everything(in: second)[changed] == 99)
    }

    /// The stream may still deliver what the seed already has, older or newer, in any order: a sample the iPhone deleted
    /// must not come back from an older batch still on the relay, and the result is the same either way.
    @Test func aSeedAndTheStreamInAnyOrderEndTheSame() async throws {
        let first = try await firstDevice()
        let pages = try await seed(from: first, limit: 3)

        let seedFirst = try HealthDatabase.inMemory()
        for page in pages { try await seedFirst.apply(page) }
        for batch in stream.reversed() { try await seedFirst.apply(batch) }
        try await seedFirst.commit()
        #expect(try await everything(in: seedFirst)[deleted] == nil, "an older batch doesn't bring back a deleted sample")
        #expect(try await everything(in: seedFirst)[changed] == 99, "nor an older value")

        let streamFirst = try HealthDatabase.inMemory()
        try await streamFirst.apply(stream[0])
        for page in pages.reversed() { try await streamFirst.apply(page) }
        try await streamFirst.commit()

        #expect(try await everything(in: seedFirst) == everything(in: first))
        #expect(try await everything(in: streamFirst) == everything(in: first))
    }

    /// A sample removed on the first Mac leaves a tombstone with the version of the batch that stored it.
    /// A newly seeded Mac ends without the sample whether that batch arrives from the relay before or after the seed.
    @Test func aSampleRemovedOnTheOtherDeviceStaysRemovedWhicheverComesFirst() async throws {
        let removed = SeedPage(after: nil, next: nil, total: 1, batches: [batch(1, deletions: [kept])])

        let streamFirst = try HealthDatabase.inMemory()
        try await streamFirst.apply(stream[0])
        #expect(try await everything(in: streamFirst)[kept] == 60)
        try await streamFirst.apply(removed)
        #expect(try await everything(in: streamFirst)[kept] == nil)

        let seedFirst = try HealthDatabase.inMemory()
        try await seedFirst.apply(removed)
        try await seedFirst.apply(stream[0])
        #expect(try await everything(in: seedFirst)[kept] == nil)
        // Only a seed's deletion wins a tie: the iPhone's own batches keep the rule that the first of a version stays.
        try await streamFirst.apply(stream[0])
        #expect(try await everything(in: streamFirst)[kept] == nil)
    }

    /// The Mac's report names the batches it applied in its newest streams, so the iPhone knows what reached it from the
    /// relay. Seeded batches of older streams, applied after the current stream's, mustn't push the current one out.
    @Test func seededOldStreamsDontHideTheCurrentOneFromTheReport() async throws {
        let first = try await firstDevice()
        let pages = try await seed(from: first, limit: 4)
        let current = UUID()
        let second = try HealthDatabase.inMemory()
        try await second.apply(ChangeBatch(streamID: current, sequence: 1, deviceID: "iphone", createdAt: Date(timeIntervalSince1970: 1_900_000_000),
                                           upserts: [heartRate(1, at: 500)], deletions: []))
        for page in pages { try await second.apply(page) }
        // Older streams of the first device's history, as a long-lived dataset would have.
        for old in 0..<5 {
            try await second.apply(ChangeBatch(streamID: UUID(), sequence: 1, deviceID: "iphone",
                                               createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(old)),
                                               upserts: [heartRate(2, at: 600 + Double(old))], deletions: []))
        }
        try await second.commit()
        let report = try await second.verifyReport(macID: UUID())
        #expect(report.hasReceived(1, of: current))
    }

    @Test func aPageStaysUnderItsSizeLimit() async throws {
        let first = try await firstDevice()
        let small = try await first.seedPage(after: nil, limit: 2_000, maxBytes: 1_000)
        #expect(small.count < 10)
        #expect(try small.encoded.count <= 1_000 || small.count == 1)
        #expect(small.next != nil)
    }

    /// A page opens only as the device the roster names sent it, and nothing else sealed with the dataset key reads as one.
    @Test func aPageOpensOnlyFromThePeerTheRosterNames() async throws {
        let first = try await firstDevice()
        let page = try await first.seedPage(after: nil)
        let key = DatasetKey.generate(version: 1), datasetID = UUID()
        let peer = SoftwareSigner(deviceID: UUID()), phone = SoftwareSigner(deviceID: UUID())
        let keyring = Keyring(datasetID: datasetID, datasetKeys: [key], trustedProducers: [phone.deviceID: phone.publicKey])
        let asking = SoftwareSigner(deviceID: UUID())
        let request = try SeedRequest(asking: peer.deviceID, datasetID: datasetID, after: nil, signer: asking)
        let sealed = try page.sealed(with: EnvelopeSealer(datasetID: datasetID, key: key, signer: peer), answering: request).encoded

        let opened = try SeedPage(opening: sealed, from: peer.deviceID, peerKey: peer.publicKey, keyring: keyring, answering: request)
        #expect(opened.batches == page.batches)
        #expect(opened.next == page.next)
        let other = SoftwareSigner(deviceID: UUID())
        #expect(throws: (any Error).self) {
            try SeedPage(opening: sealed, from: other.deviceID, peerKey: other.publicKey, keyring: keyring, answering: request)
        }
        // The iPhone's keyring doesn't trust the peer, so its page never opens as a batch.
        #expect(throws: (any Error).self) { try EnvelopeOpener(keyring: keyring).open(SealedEnvelope(encoded: sealed)) }
        // And a batch from the iPhone doesn't open as a seed.
        let fromPhone = try EnvelopeSealer(datasetID: datasetID, key: key, signer: phone).seal(batch(9)).encoded
        #expect(throws: (any Error).self) {
            try SeedPage(opening: fromPhone, from: phone.deviceID, peerKey: phone.publicKey, keyring: keyring, answering: request)
        }
    }

    /// Anything on the network can answer in the other device's place with a page it recorded before. The last page of
    /// an earlier copy would end this one with most of the history missing, so a page counts only as the answer to the
    /// request it was sealed for.
    @Test func aPageIsTheAnswerOnlyToTheRequestItWasSealedFor() async throws {
        let first = try await firstDevice()
        let key = DatasetKey.generate(version: 1), datasetID = UUID()
        let peer = SoftwareSigner(deviceID: UUID()), asking = SoftwareSigner(deviceID: UUID())
        let keyring = Keyring(datasetID: datasetID, datasetKeys: [key], trustedProducers: [:])
        let sealer = EnvelopeSealer(datasetID: datasetID, key: key, signer: peer)

        let earlier = try SeedRequest(asking: peer.deviceID, datasetID: datasetID, after: nil, signer: asking)
        let lastPage = try await first.seedPage(after: nil).sealed(with: sealer, answering: earlier).encoded
        // The same question asked again is a new request: its signature differs.
        let now = try SeedRequest(asking: peer.deviceID, datasetID: datasetID, after: nil, signer: asking)
        #expect(throws: (any Error).self) {
            try SeedPage(opening: lastPage, from: peer.deviceID, peerKey: peer.publicKey, keyring: keyring, answering: now)
        }
        #expect(throws: Never.self) {
            try SeedPage(opening: lastPage, from: peer.deviceID, peerKey: peer.publicKey, keyring: keyring, answering: earlier)
        }
    }
}

/// Verify's parts come from the iPhone alone. A page from another device that carried them is applied without them,
/// so it can't change what Verify reports.
@Test func aSeedPageCarriesNoPartOfVerify() async throws {
    let database = try HealthDatabase.inMemory()
    var seeded = batch(1, upserts: [heartRate(60)])
    let month = DateInterval(start: Date(timeIntervalSince1970: 1_698_000_000), duration: 30 * 86_400)
    seeded.summaries = [PeriodSummary(metric: .heartRate, period: month, tally: .init())]
    seeded.manifest = PeriodManifest(metric: .heartRate, start: month.start, end: month.end, ids: [])
    try await database.apply(SeedPage(after: nil, next: nil, total: 1, batches: [seeded]))
    try await database.commit()
    #expect(try await everything(in: database).count == 1)
    let report = try await database.verifyReport(macID: UUID())
    #expect(report.checked.isEmpty)
    #expect(report.differences.isEmpty)
}

@Suite struct SeedRequestTests {
    let asking = SoftwareSigner(deviceID: UUID()), peer = UUID(), datasetID = UUID(), now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aRequestChecksOutOnlyForItsPeerDatasetAndTime() throws {
        let after = UUID()
        let request = try SeedRequest(encoded: SeedRequest(asking: peer, datasetID: datasetID, after: after, signer: asking, now: now).encoded)
        #expect(request.after == after)
        #expect(request.requesterID == asking.deviceID)
        #expect(request.isValid(for: peer, datasetID: datasetID, requesterKey: asking.publicKey, now: now.addingTimeInterval(60)))
        #expect(!request.isValid(for: UUID(), datasetID: datasetID, requesterKey: asking.publicKey, now: now))
        #expect(!request.isValid(for: peer, datasetID: UUID(), requesterKey: asking.publicKey, now: now))
        #expect(!request.isValid(for: peer, datasetID: datasetID, requesterKey: asking.publicKey, now: now.addingTimeInterval(600)),
                "a recorded request sent again later")
        #expect(!request.isValid(for: peer, datasetID: datasetID, requesterKey: SoftwareSigner(deviceID: UUID()).publicKey, now: now))
    }

    @Test func theFirstPageAsksAfterNothing() throws {
        let request = try SeedRequest(encoded: SeedRequest(asking: peer, datasetID: datasetID, after: nil, signer: asking, now: now).encoded)
        #expect(request.after == nil)
        var tampered = try SeedRequest(asking: peer, datasetID: datasetID, after: nil, signer: asking, now: now).encoded
        tampered[5] ^= 1
        #expect(try !SeedRequest(encoded: tampered).isValid(for: peer, datasetID: datasetID, requesterKey: asking.publicKey, now: now))
    }

    /// A request recorded on the network and sent again while it is still good is answered once.
    @Test func aRequestIsAnsweredOnce() throws {
        let request = try SeedRequest(asking: peer, datasetID: datasetID, after: nil, signer: asking, now: now)
        var log = SeedRequestLog()
        let first = log.isFirst(request, now: now)
        let again = log.isFirst(try SeedRequest(encoded: request.encoded), now: now.addingTimeInterval(60))
        let another = log.isFirst(try SeedRequest(asking: peer, datasetID: datasetID, after: UUID(), signer: asking, now: now), now: now)
        #expect(first)
        #expect(!again, "sent again")
        #expect(another)
    }

    /// A signature has more than one valid form, so a recorded request can be sent again with other bytes. It is
    /// the same request: told by what was signed, not by the signature.
    @Test func aRequestSentAgainUnderAnotherSignatureIsAnsweredOnce() throws {
        let request = try SeedRequest(asking: peer, datasetID: datasetID, after: nil, signer: asking, now: now)
        let resigned = try SeedRequest(asking: peer, datasetID: datasetID, after: nil, signer: asking, now: now)
        #expect(request.encoded != resigned.encoded, "signing is randomized")
        var log = SeedRequestLog()
        let first = log.isFirst(request, now: now)
        let again = log.isFirst(resigned, now: now.addingTimeInterval(1))
        #expect(first)
        #expect(!again)
    }
}
