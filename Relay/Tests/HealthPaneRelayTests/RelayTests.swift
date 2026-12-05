import Foundation
@testable import HealthPaneRelay
import HealthPaneSecurity
import Hummingbird
import HummingbirdTesting
import Testing

/// A dataset with a phone that seals envelopes, as the iPhone app would.
struct Fixture {
    let datasetID = UUID()
    let streamID = UUID()
    let key = DatasetKey.generate(version: 1)
    let phone = SoftwareSigner(deviceID: UUID())
    let phoneToken = RelayToken.generate()
    let macID = UUID()
    let macToken = RelayToken.generate()

    var datasetPath: String { "/v1/datasets/\(datasetID.uuidString)" }

    func seal(_ text: String, sequence: UInt64, batchID: UUID = UUID()) throws -> Data {
        let sealer = EnvelopeSealer(datasetID: datasetID, key: key, signer: phone)
        return try sealer.seal(Data(text.utf8), streamID: streamID, sequence: sequence, batchID: batchID).encoded
    }
}

/// A clock the tests can move forward.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current += seconds }
    }
}

let setupToken = "test-setup-token-0123456789"

/// Runs `body` against a relay with an in-memory database, in-process (`.router`) or on a real port (`.live`).
/// Without `sendPush` the relay has no Apple push key.
func withRelay(
    _ setup: TestingSetup = .router,
    clock: TestClock = TestClock(),
    retentionDays: Double = 90,
    sendPush: APNs.Send? = nil,
    _ body: @escaping @Sendable (any TestClientProtocol) async throws -> Void
) async throws {
    let store = try await RelayStore.open(path: nil, retention: retentionDays * 86_400, now: { clock.now })
    let app = Application(
        router: Relay.router(store: store, setupToken: setupToken, sendPush: sendPush),
        configuration: .init(address: .hostname("127.0.0.1", port: 0))
    )
    do {
        try await app.test(setup, body)
    } catch {
        try await store.close()
        throw error
    }
    try await store.close()
}

/// Where the tests that use the apps' own client (`RelayTransport`) find the relay: the one `withRelay(.live)`
/// started, or, with `HEALTHPANE_RELAY_URL` set (such as `http://127.0.0.1:8787`), a relay already running there.
/// That is how another implementation of the relay (`RelayWorker/`) is checked against the same client. It must
/// use `setupToken`, and only tests that need no clock and no push key make sense against it.
func relayURL(_ client: any TestClientProtocol) -> URL {
    // By name, not 127.0.0.1: the test library listens on `localhost` whatever address the relay asks for, and where
    // that means the IPv6 loopback alone, nothing answers at 127.0.0.1.
    ProcessInfo.processInfo.environment["HEALTHPANE_RELAY_URL"].flatMap(URL.init(string:))
        ?? URL(string: "http://localhost:\(client.port!)")!
}

func bearer(_ token: String) -> HTTPFields {
    [.authorization: "Bearer \(token)"]
}

func json(_ object: [String: Any]) -> ByteBuffer {
    ByteBuffer(bytes: try! JSONSerialization.data(withJSONObject: object))
}

extension TestClientProtocol {
    /// Registers the fixture's Mac with the setup token, then its phone with the Mac's token, as the apps do.
    func registerPhoneAndMac(_ f: Fixture) async throws {
        try await register(f, device: f.macID, role: "mac", tokenHash: RelayToken.hash(f.macToken), using: setupToken)
        try await register(f, device: f.phone.deviceID, role: "phone", tokenHash: RelayToken.hash(f.phoneToken), using: f.macToken)
    }

    func register(_ f: Fixture, device: UUID, role: String, tokenHash: String, using token: String,
                  expect status: HTTPResponse.Status = .noContent) async throws {
        try await execute(
            uri: "\(f.datasetPath)/devices", method: .post, headers: bearer(token),
            body: json(["deviceID": device.uuidString, "role": role, "tokenHash": tokenHash])
        ) { #expect($0.status == status) }
    }

    func push(_ f: Fixture, _ envelope: Data, token: String? = nil) async throws -> TestResponse {
        try await execute(uri: "\(f.datasetPath)/envelopes", method: .post, headers: bearer(token ?? f.phoneToken),
                          body: ByteBuffer(bytes: envelope))
    }

    func pull(_ f: Fixture, after: Int64 = 0, limit: Int = 100, token: String? = nil) async throws
        -> (positions: [Int64], data: [Data], next: Int64, hasMore: Bool)
    {
        try await execute(uri: "\(f.datasetPath)/envelopes?after=\(after)&limit=\(limit)", method: .get, headers: bearer(token ?? f.macToken)) {
            #expect($0.status == .ok)
            let page = try JSONSerialization.jsonObject(with: Data($0.body.readableBytesView)) as! [String: Any]
            let entries = page["envelopes"] as! [[String: Any]]
            return (
                entries.map { ($0["position"] as! NSNumber).int64Value },
                entries.map { Data(base64Encoded: $0["data"] as! String)! },
                (page["next"] as! NSNumber).int64Value,
                page["hasMore"] as! Bool
            )
        }
    }

    /// What the relay still holds: everything after its history floor.
    func remaining(_ f: Fixture) async throws -> [Int64] {
        try await pull(f, after: status(f).floor).positions
    }

    func status(_ f: Fixture) async throws -> (floor: Int64, latest: Int64, resyncRequested: Bool, acknowledged: Int64) {
        try await execute(uri: f.datasetPath, method: .get, headers: bearer(f.macToken)) {
            #expect($0.status == .ok)
            let status = try JSONSerialization.jsonObject(with: Data($0.body.readableBytesView)) as! [String: Any]
            return ((status["floor"] as! NSNumber).int64Value, (status["latest"] as! NSNumber).int64Value, status["resyncRequested"] as! Bool,
                    (status["acknowledged"] as! NSNumber).int64Value)
        }
    }

    /// Pulls expecting `410 Gone`, and returns where the relay says to resume.
    func pullExpectingGone(_ f: Fixture, after: Int64, token: String? = nil) async throws -> Int64? {
        try await execute(uri: "\(f.datasetPath)/envelopes?after=\(after)", method: .get, headers: bearer(token ?? f.macToken)) {
            #expect($0.status == .gone)
            let body = try? JSONSerialization.jsonObject(with: Data($0.body.readableBytesView)) as? [String: Any]
            return (body?["resumeAfter"] as? NSNumber)?.int64Value
        }
    }

    func ack(_ f: Fixture, _ position: Int64, token: String? = nil) async throws -> HTTPResponse.Status {
        try await execute(uri: "\(f.datasetPath)/acks", method: .post, headers: bearer(token ?? f.macToken),
                          body: json(["position": position])).status
    }
}

// MARK: Devices and tokens

@Test func healthNeedsNoToken() async throws {
    try await withRelay { client in
        try await client.execute(uri: "/v1/health", method: .get) { #expect(String(buffer: $0.body) == "ok") }
    }
}

@Test func setupTokenOnlyRegistersDevices() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        // It can add a second Mac to a dataset that has devices, or give a Mac that lost its token a new one.
        let secondMac = "second-mac-token"
        try await client.register(f, device: UUID(), role: "mac", tokenHash: RelayToken.hash(secondMac), using: setupToken)
        #expect(try await client.pull(f, token: secondMac).positions.isEmpty)
        // But it is never a device token itself.
        #expect(try await client.push(f, f.seal("a", sequence: 1), token: setupToken).status == .unauthorized)
    }
}

@Test func requestsNeedATokenFromThatDataset() async throws {
    let f = Fixture(), other = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        try await client.registerPhoneAndMac(other)
        let envelope = try f.seal("a", sequence: 1)
        try await client.execute(uri: "\(f.datasetPath)/envelopes", method: .post, body: ByteBuffer(bytes: envelope)) {
            #expect($0.status == .unauthorized)
        }
        #expect(try await client.push(f, envelope, token: "wrong").status == .unauthorized)
        #expect(try await client.push(f, envelope, token: other.phoneToken).status == .unauthorized)
        #expect(try await client.push(f, envelope).status == .created)
    }
}

/// An iPhone's token only sends. One that leaks mustn't be able to replace the Mac's token, make itself a Mac
/// (and acknowledge what the real Mac hasn't collected), or remove the Mac.
@Test func onlyAMacOrTheSetupTokenManagesDevices() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        let stolen = RelayToken.hash("attacker")
        try await client.register(f, device: f.macID, role: "mac", tokenHash: stolen, using: f.phoneToken, expect: .forbidden)
        try await client.register(f, device: f.phone.deviceID, role: "mac", tokenHash: stolen, using: f.phoneToken, expect: .forbidden)
        try await client.register(f, device: UUID(), role: "mac", tokenHash: stolen, using: f.phoneToken, expect: .forbidden)
        try await client.execute(uri: "\(f.datasetPath)/devices/\(f.macID.uuidString)", method: .delete,
                                 headers: bearer(f.phoneToken)) { #expect($0.status == .forbidden) }
        // The Mac still has its token and its role, and the phone is still only a phone.
        #expect(try await client.pull(f).positions.isEmpty)
        #expect(try await client.ack(f, 0, token: f.phoneToken) == .forbidden)
    }
}

@Test func revokedDevicesAreLockedOut() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        try await client.execute(uri: "\(f.datasetPath)/devices/\(f.phone.deviceID.uuidString)", method: .delete,
                                 headers: bearer(f.macToken)) { #expect($0.status == .noContent) }
        #expect(try await client.push(f, f.seal("a", sequence: 1)).status == .unauthorized)
    }
}

@Test func rejectsMalformedRegistrations() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.register(f, device: UUID(), role: "phone", tokenHash: f.phoneToken, using: setupToken, expect: .badRequest)
        try await client.register(f, device: UUID(), role: "watch", tokenHash: RelayToken.hash("x"), using: setupToken, expect: .badRequest)
    }
}

// MARK: Envelopes

@Test func repeatPushesAreHarmlessButConflictingBytesAreRefused() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        let batchID = UUID()
        let envelope = try f.seal("steps", sequence: 1, batchID: batchID)
        #expect(try await client.push(f, envelope).status == .created)
        #expect(try await client.push(f, envelope).status == .ok)
        // Same batch ID sealed again gives different bytes (fresh nonce): that's a bug or tampering.
        let resealed = try f.seal("steps", sequence: 1, batchID: batchID)
        #expect(try await client.push(f, resealed).status == .conflict)
        #expect(try await client.pull(f).data == [envelope])
    }
}

/// The relay has no key to tell which of two copies of a batch the iPhone signed. Someone with a token for the dataset
/// who saw an envelope could upload a copy under another signature first; refusing the second would keep the iPhone's
/// own out. Both are kept, and a Mac skips the one that doesn't verify.
@Test func theSameBatchUnderAnotherSignatureIsKeptBesideTheFirst() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        let envelope = try f.seal("steps", sequence: 1)
        var copy = envelope
        copy[copy.count - 1] ^= 1
        #expect(try await client.push(f, copy, token: f.macToken).status == .created)
        #expect(try await client.push(f, envelope).status == .created)
        #expect(try await client.push(f, envelope).status == .ok)
        #expect(try await client.push(f, copy).status == .ok)
        #expect(try await client.pull(f).data == [copy, envelope])
    }
}

/// Asking from a later position sends nothing, and must not count as having been sent what lies before it: a Mac
/// could then acknowledge, and the relay delete, envelopes that Mac never got.
@Test func askingFromALaterPositionDoesNotLetAMacAcknowledgeWhatItWasNotSent() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        for sequence in 1...2 { _ = try await client.push(f, f.seal("batch", sequence: UInt64(sequence))) }
        #expect(try await client.pull(f, after: 2).data.isEmpty)
        #expect(try await client.ack(f, 2) == .badRequest)
        #expect(try await client.pull(f).data.count == 2)
        #expect(try await client.ack(f, 2) == .noContent)
    }
}

@Test func refusesAnythingThatIsNotAnEnvelopeForThisDataset() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        #expect(try await client.push(f, Data("hello".utf8)).status == .badRequest)

        var truncated = try f.seal("a", sequence: 1)
        truncated.removeLast()
        #expect(try await client.push(f, truncated).status == .badRequest)

        let elsewhere = try Fixture().seal("a", sequence: 1)
        #expect(try await client.push(f, elsewhere).status == .badRequest)

        let huge = Data(count: SealedEnvelope.maxByteCount + 1)
        #expect(try await client.push(f, huge).status == .contentTooLarge)
    }
}

@Test func pullsPageInArrivalOrder() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        // Arrival order, not sequence order: the Mac's Replica rules handle sequence.
        let envelopes = try [3, 1, 2, 4, 5].map { try f.seal("batch \($0)", sequence: UInt64($0)) }
        for envelope in envelopes { _ = try await client.push(f, envelope) }

        let first = try await client.pull(f, limit: 2)
        #expect(first.data == Array(envelopes[0..<2]))
        #expect(first.hasMore)
        let second = try await client.pull(f, after: first.next, limit: 2)
        #expect(second.data == Array(envelopes[2..<4]))
        let third = try await client.pull(f, after: second.next, limit: 2)
        #expect(third.data == [envelopes[4]])
        #expect(!third.hasMore)
        let empty = try await client.pull(f, after: third.next)
        #expect(empty.data.isEmpty && empty.next == third.next)
    }
}

@Test func datasetsAreKeptApart() async throws {
    let f = Fixture(), other = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        try await client.registerPhoneAndMac(other)
        _ = try await client.push(other, other.seal("theirs", sequence: 1))
        let mine = try f.seal("mine", sequence: 1)
        _ = try await client.push(f, mine)
        #expect(try await client.pull(f).data == [mine])
    }
}

// MARK: Acks and clean-up

@Test func deletesEnvelopesOnceEveryMacHasAppliedThem() async throws {
    let f = Fixture()
    let secondMac = UUID(), secondToken = RelayToken.generate()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        try await client.register(f, device: secondMac, role: "mac", tokenHash: RelayToken.hash(secondToken), using: f.macToken)
        for sequence in 1...3 { _ = try await client.push(f, f.seal("b\(sequence)", sequence: UInt64(sequence))) }
        let all = try await client.pull(f)
        _ = try await client.pull(f, token: secondToken)

        #expect(try await client.ack(f, all.positions[1]) == .noContent)
        #expect(try await client.remaining(f) == all.positions, "the second Mac hasn't applied them yet")

        #expect(try await client.ack(f, all.positions[0], token: secondToken) == .noContent)
        #expect(try await client.remaining(f) == Array(all.positions[1...]))

        // Removing the second Mac stops it holding envelopes back.
        try await client.execute(uri: "\(f.datasetPath)/devices/\(secondMac.uuidString)", method: .delete, headers: bearer(f.macToken))
        #expect(try await client.remaining(f) == [all.positions[2]])

        // An older ack never moves a Mac backwards.
        #expect(try await client.ack(f, all.positions[0]) == .noContent)
        #expect(try await client.remaining(f) == [all.positions[2]])
    }
}

/// A Mac inactive for more than two weeks stops pinning envelopes for active Macs; if it later reconnects,
/// it receives 410 Gone and recovers via resync.
@Test func aMacAwayForLongStopsHoldingEnvelopesBack() async throws {
    let f = Fixture(), clock = TestClock()
    let awayToken = RelayToken.generate()
    try await withRelay(clock: clock) { client in
        try await client.registerPhoneAndMac(f)
        try await client.register(f, device: UUID(), role: "mac", tokenHash: RelayToken.hash(awayToken), using: f.macToken)
        _ = try await client.push(f, f.seal("one", sequence: 1))
        let first = try await client.pull(f)
        #expect(try await client.ack(f, first.next) == .noContent)
        #expect(try await client.remaining(f) == first.positions, "kept for the Mac that hasn't collected")

        // Thirteen days on, it is still kept.
        clock.advance(by: 13 * 86_400)
        _ = try await client.push(f, f.seal("two", sequence: 2))
        let second = try await client.pull(f, after: first.next)
        #expect(try await client.ack(f, second.next) == .noContent)
        #expect(try await client.remaining(f).count == 2)

        // After fourteen without a word from it, what the Mac in use has applied goes.
        clock.advance(by: 2 * 86_400)
        _ = try await client.push(f, f.seal("three", sequence: 3))
        let third = try await client.pull(f, after: second.next)
        #expect(try await client.ack(f, third.next) == .noContent)
        #expect(try await client.remaining(f).isEmpty)

        // Back again, it is told it missed history, and from then on envelopes are kept for it as before.
        #expect(try await client.pullExpectingGone(f, after: 0, token: awayToken) == third.next)
        _ = try await client.push(f, f.seal("four", sequence: 4))
        let fourth = try await client.pull(f, after: third.next)
        #expect(try await client.ack(f, fourth.next) == .noContent)
        #expect(try await client.remaining(f) == fourth.positions)
    }
}

/// When active Macs are caught up and send no new acknowledgments, the next upload triggers pruning of envelopes
/// held only by an absent Mac.
@Test func whatAnAbsentMacHeldGoesAtTheNextUpload() async throws {
    let f = Fixture(), clock = TestClock()
    try await withRelay(clock: clock) { client in
        try await client.registerPhoneAndMac(f)
        try await client.register(f, device: UUID(), role: "mac", tokenHash: RelayToken.hash(RelayToken.generate()), using: f.macToken)
        _ = try await client.push(f, f.seal("one", sequence: 1))
        let first = try await client.pull(f)
        #expect(try await client.ack(f, first.next) == .noContent)
        #expect(try await client.status(f).floor == 0, "held for the other Mac")

        // The Mac in use keeps asking, finds nothing new, and so acknowledges nothing.
        clock.advance(by: 15 * 86_400)
        #expect(try await client.pull(f, after: first.next).positions.isEmpty)
        #expect(try await client.status(f).floor == 0)
        _ = try await client.push(f, f.seal("two", sequence: 2))
        #expect(try await client.status(f).floor == first.next)
    }
}

/// A request's body is read after its sender was checked. A Mac removed in between mustn't finish a request that
/// registers it again, so the device is only written while the sender is still a Mac of the dataset.
@Test func aMacRemovedMeanwhileRegistersNothing() async throws {
    let store = try await RelayStore.open(path: nil, retention: 86_400)
    try await store.register(dataset: "d", device: "mac", role: .mac, tokenHash: "mac-hash")
    try await store.register(dataset: "d", device: "phone", role: .phone, tokenHash: "phone-hash", by: "mac-hash")
    #expect(try await store.device(dataset: "d", tokenHash: "phone-hash") != nil)
    // A Mac may replace its own token.
    #expect(try await store.register(dataset: "d", device: "mac", role: .mac, tokenHash: "new-mac-hash", by: "mac-hash"))

    try await store.remove(dataset: "d", device: "mac")
    #expect(try await !store.register(dataset: "d", device: "again", role: .mac, tokenHash: "sneaked-in", by: "new-mac-hash"))
    #expect(try await store.device(dataset: "d", tokenHash: "sneaked-in") == nil)
    // Nor with a phone's token, or another dataset's Mac.
    #expect(try await !store.register(dataset: "d", device: "again", role: .mac, tokenHash: "sneaked-in", by: "phone-hash"))
    try await store.register(dataset: "other", device: "mac", role: .mac, tokenHash: "other-hash")
    #expect(try await !store.register(dataset: "d", device: "again", role: .mac, tokenHash: "sneaked-in", by: "other-hash"))
    try await store.close()
}

/// A relay's database from before it kept when each device was last seen: after the update every device counts as
/// seen now, so none is taken for absent, and its envelopes dropped, because of the update.
@Test func devicesFromBeforeTheyWereTimedCountAsSeenAtTheUpdate() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let clock = TestClock()
    let earlier = try await RelayStore.open(path: path, retention: 90 * 86_400, now: { clock.now })
    try await earlier.register(dataset: "d", device: "old mac", role: .mac, tokenHash: "a")
    _ = try await earlier.db.query("ALTER TABLE devices DROP COLUMN seen_at", [])
    try await earlier.close()

    clock.advance(by: 30 * 86_400)
    let store = try await RelayStore.open(path: path, retention: 90 * 86_400, now: { clock.now })
    try await store.register(dataset: "d", device: "new mac", role: .mac, tokenHash: "b")
    _ = try await store.push(dataset: "d", batch: "one", data: Data("x".utf8))
    guard case .page(let page, let next, _) = try await store.pull(dataset: "d", device: "new mac", after: 0, limit: 10) else {
        Issue.record("expected a page")
        return
    }
    #expect(page.count == 1)
    #expect(try await store.acknowledge(dataset: "d", device: "new mac", position: next))
    #expect(try await store.status(dataset: "d").floor == 0, "still kept for the Mac from before the update")
    try await store.close()
}

@Test func onlyAMacAcknowledges() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        #expect(try await client.ack(f, 1, token: f.phoneToken) == .forbidden)
    }
}

@Test func keepsEnvelopesUntilEveryMacHasAcked() async throws {
    let f = Fixture()
    try await withRelay { client in
        // Only the phone so far: nothing is deleted, so a Mac paired later still gets everything.
        try await client.register(f, device: f.phone.deviceID, role: "phone", tokenHash: RelayToken.hash(f.phoneToken), using: setupToken)
        let envelope = try f.seal("early", sequence: 1)
        _ = try await client.push(f, envelope)
        try await client.register(f, device: f.macID, role: "mac", tokenHash: RelayToken.hash(f.macToken), using: setupToken)
        #expect(try await client.pull(f).data == [envelope])
    }
}

@Test func deletesEnvelopesPastTheRetentionPeriod() async throws {
    let f = Fixture()
    let clock = TestClock()
    try await withRelay(clock: clock, retentionDays: 7) { client in
        try await client.registerPhoneAndMac(f)
        let old = try f.seal("old", sequence: 1)
        _ = try await client.push(f, old)
        clock.advance(by: 6 * 86_400)
        let recent = try f.seal("recent", sequence: 2)
        _ = try await client.push(f, recent)
        #expect(try await client.pull(f).data == [old, recent])

        clock.advance(by: 2 * 86_400)
        _ = try await client.push(f, f.seal("new", sequence: 3))
        // A Mac that hadn't read `old` is told it missed history, and where to carry on from.
        let resumeAfter = try await client.pullExpectingGone(f, after: 0)
        #expect(try await client.pull(f, after: #require(resumeAfter)).data.first == recent)
    }
}

// MARK: Missed history

@Test func aMacAddedAfterPruningIsToldItMissedHistory() async throws {
    let f = Fixture()
    let lateMac = UUID(), lateToken = RelayToken.generate()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.push(f, f.seal("one", sequence: 1))
        let first = try await client.pull(f)
        #expect(try await client.ack(f, first.next) == .noContent)

        try await client.register(f, device: lateMac, role: "mac", tokenHash: RelayToken.hash(lateToken), using: setupToken)
        #expect(try await client.pullExpectingGone(f, after: 0, token: lateToken) == first.next)
        // The first Mac, which did apply it, carries on as normal.
        #expect(try await client.pull(f, after: first.next).positions.isEmpty)
    }
}

@Test func aCursorAheadOfTheRelayIsToldToReset() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.push(f, f.seal("one", sequence: 1))
        // A cursor from another relay, or from before this one was wiped.
        #expect(try await client.pullExpectingGone(f, after: 1_000) == 0)
    }
}

@Test func aMacCanOnlyAcknowledgeWhatItWasSent() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.push(f, f.seal("one", sequence: 1))
        _ = try await client.push(f, f.seal("two", sequence: 2))
        #expect(try await client.ack(f, 1) == .badRequest, "nothing sent yet")

        let first = try await client.pull(f, limit: 1)
        #expect(try await client.ack(f, first.next + 1) == .badRequest)
        #expect(try await client.ack(f, Int64.max) == .badRequest)
        #expect(try await client.ack(f, first.next) == .noContent)
        #expect(try await client.remaining(f).count == 1, "the second envelope is kept")
    }
}

@Test func expiredHistoryReportsAResetInsteadOfASuccessfulCatchUp() async throws {
    let f = Fixture(), clock = TestClock()
    try await withRelay(clock: clock, retentionDays: 7) { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.push(f, f.seal("first", sequence: 1))
        let first = try await client.pull(f)
        _ = try await client.ack(f, first.next)
        _ = try await client.push(f, f.seal("unseen second", sequence: 2))
        clock.advance(by: 8 * 86_400)
        _ = try await client.push(f, f.seal("third", sequence: 3))
        try await client.execute(uri: "\(f.datasetPath)/envelopes?after=\(first.next)", method: .get, headers: bearer(f.macToken)) {
            #expect($0.status == .gone)
        }
    }
}

/// An envelope deleted by the retention period advances `floor`, but must not advance `acknowledged`,
/// or the phone would think its data reached the Mac.
@Test func expiryDoesNotCountAsTheMacAcknowledging() async throws {
    let f = Fixture(), clock = TestClock()
    try await withRelay(clock: clock, retentionDays: 7) { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.push(f, f.seal("unseen", sequence: 1))
        clock.advance(by: 8 * 86_400)
        _ = try await client.push(f, f.seal("pruning trigger", sequence: 2))
        clock.advance(by: 8 * 86_400)
        _ = try await client.push(f, f.seal("pruning trigger", sequence: 3))
        let status = try await client.status(f)
        #expect(status.floor >= 1)
        #expect(status.acknowledged == 0)
    }
}

@Test func acknowledgementCannotAdvancePastTheLatestPosition() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.push(f, f.seal("one", sequence: 1))
        #expect(try await client.ack(f, Int64.max) == .badRequest)
    }
}

@Test func aMacCanAskThePhoneToResync() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        #expect(try await client.status(f).resyncRequested == false)
        try await client.execute(uri: "\(f.datasetPath)/resync", method: .post, headers: bearer(f.macToken)) {
            #expect($0.status == .noContent)
        }
        #expect(try await client.status(f).resyncRequested == true)
        try await client.execute(uri: "\(f.datasetPath)/resync", method: .delete, headers: bearer(f.phoneToken)) {
            #expect($0.status == .noContent)
        }
        #expect(try await client.status(f).resyncRequested == false)
    }
}

// MARK: Store limits

/// One dataset's uploads can't fill the relay's disk. An upload beyond the cap is refused, never dropped: the iPhone
/// keeps it and sends it again once a Mac has collected.
@Test func aDatasetHoldsOnlySoMuch() async throws {
    let f = Fixture()
    let envelopes = try (1...3).map { try f.seal(String(repeating: "x", count: 1_000), sequence: UInt64($0)) }
    let store = try await RelayStore.open(path: nil, retention: 86_400, maxDatasetBytes: envelopes[0].count * 2 + 10)
    let dataset = f.datasetID.uuidString
    #expect(try await store.push(dataset: dataset, batch: UUID().uuidString, data: envelopes[0]) == .stored(position: 1))
    #expect(try await store.push(dataset: dataset, batch: UUID().uuidString, data: envelopes[1]) == .stored(position: 2))
    #expect(try await store.push(dataset: dataset, batch: UUID().uuidString, data: envelopes[2]) == .full)
    // Another dataset has its own room.
    let other = Fixture()
    #expect(try await store.push(dataset: other.datasetID.uuidString, batch: UUID().uuidString, data: try other.seal("x", sequence: 1))
            == .stored(position: 3))
    try await store.close()
}

@Test func pullsStopAtTheByteBudget() async throws {
    let f = Fixture()
    let store = try await RelayStore.open(path: nil, retention: 86_400)
    let dataset = f.datasetID.uuidString
    let envelopes = try (1...4).map { try f.seal(String(repeating: "x", count: 1_000), sequence: UInt64($0)) }
    for (i, envelope) in envelopes.enumerated() {
        _ = try await store.push(dataset: dataset, batch: "batch-\(i)", data: envelope)
    }
    let size = envelopes[0].count

    func pull(after: Int64, byteBudget: Int) async throws -> (data: [Data], next: Int64, hasMore: Bool) {
        guard case .page(let page, let next, let hasMore) = try await store.pull(
            dataset: dataset, device: "mac", after: after, limit: 100, byteBudget: byteBudget
        ) else { throw CancellationError() }
        return (page.map(\.data), next, hasMore)
    }

    let page = try await pull(after: 0, byteBudget: size * 2 + 10)
    #expect(page.data == Array(envelopes[0..<2]))
    #expect(page.hasMore)

    // A single envelope bigger than the budget is still returned, so a pull always makes progress.
    let tiny = try await pull(after: page.next, byteBudget: 1)
    #expect(tiny.data == [envelopes[2]])
    #expect(tiny.hasMore)

    let rest = try await pull(after: tiny.next, byteBudget: 8_000_000)
    #expect(rest.data == [envelopes[3]])
    #expect(!rest.hasMore)
    try await store.close()
}
