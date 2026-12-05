#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import HealthPaneSecurity
@testable import HealthPaneSync

// An iPhone sending to several devices (docs/devices.md): its list of devices, the roster batch, and a key rotation
// reaching the devices that remain and not the one removed.

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private struct Receiver {
    let signer = SoftwareSigner(deviceID: UUID())
    let agreementKey = P256.KeyAgreement.PrivateKey()
    func invitation(relay: String? = nil, name: String = "Mac") -> PairingInvitation {
        try! PairingSession(signer: signer, agreementKey: agreementKey, endpoints: [signer.deviceID.uuidString] + (relay.map { [$0] } ?? []),
                       name: name).invitation
    }
}

@Suite struct RosterBatchTests {
    let phone = SoftwareSigner(deviceID: UUID()), datasetID = UUID(), stream = UUID()

    private func batch(_ sequence: UInt64, roster: Roster? = nil) -> ChangeBatch {
        var batch = ChangeBatch(streamID: stream, sequence: sequence, deviceID: phone.deviceID.uuidString,
                                createdAt: Date(timeIntervalSince1970: Double(sequence)), upserts: [], deletions: [UUID()])
        batch.roster = roster
        return batch
    }

    @Test func onlyABatchWithARosterIsVersion4() throws {
        let roster = try Roster(revision: 1, datasetID: datasetID, keys: [.generate(version: 1)], devices: [Receiver().invitation()], removed: [])
        struct VersionOnly: Decodable { var version: Int }
        let withRoster = try BatchCodec.encode(batch(1, roster: roster))
        #expect(try JSONDecoder().decode(VersionOnly.self, from: withRoster).version == 4)
        #expect(try JSONDecoder().decode(VersionOnly.self, from: BatchCodec.encode(batch(2))).version == 3,
                "a Mac that reads only version 3 keeps applying ordinary batches")
        let decoded = try BatchCodec.decode(withRoster)
        #expect(decoded.roster == roster)
        #expect(decoded.version == 4)
    }

    /// The removal scenario: the iPhone rotates to key 2 and tells the Mac in a roster sealed with key 1. The batch sealed
    /// with key 2 arrives first (the relay and the direct link don't keep order), and opens in the same receive once the
    /// roster gives the key. A device the roster dropped never gets key 2, so it never opens what was sent after.
    @Test func aRotatedKeyReachesTheRemainingDeviceAndNotTheRemovedOne() async throws {
        let mac = Receiver(), removed = Receiver()
        let old = DatasetKey.generate(version: 1), new = DatasetKey.generate(version: 2)
        // The Mac pairs for real: the new key is sealed with its code's secret too, which pairing leaves in its keyring.
        var session = try PairingSession(signer: mac.signer, agreementKey: mac.agreementKey, endpoints: [])
        var paired: Keyring?
        _ = try session.accept(session.invitation.makeRequest(datasetID: datasetID, key: old, signer: phone), into: &paired)
        let roster = try Roster(revision: 2, datasetID: datasetID, keys: [old, new], devices: [session.invitation],
                                removed: [removed.signer.deviceID])
        let rosterEnvelope = try EnvelopeSealer(datasetID: datasetID, key: old, signer: phone).seal(batch(1, roster: roster))
        let afterEnvelope = try EnvelopeSealer(datasetID: datasetID, key: new, signer: phone).seal(batch(2))

        func receiver(_ device: Receiver, _ start: Keyring) throws -> (Inbox, ReplicaStore) {
            let transport = InMemoryTransport(), store = ReplicaStore()
            let keyring = Locked(start)
            let inbox = try Inbox(transport: transport, keyring: start, store: store, directory: folder()) { roster in
                var updated = keyring.value
                guard try updated.add(keysFrom: roster, for: device.signer.deviceID, agreementKey: device.agreementKey) else { return nil }
                keyring.value = updated
                return updated
            }
            Task { await transport.push(afterEnvelope); await transport.push(rosterEnvelope) }
            return (inbox, store)
        }

        let (macInbox, _) = try receiver(mac, #require(paired))
        try await Task.sleep(for: .milliseconds(50))
        let received = try await macInbox.receive()
        #expect(received.applied == 2)
        #expect(received.held == 0)

        let (removedInbox, _) = try receiver(removed, Keyring(datasetID: datasetID, datasetKeys: [old],
                                                              trustedProducers: [phone.deviceID: phone.publicKey]))
        try await Task.sleep(for: .milliseconds(50))
        let gone = try await removedInbox.receive()
        #expect(gone.applied == 1, "it can read the roster that removes it")
        #expect(gone.held == 1, "but not what was sealed after it")
    }
}

/// A value shared with a `@Sendable` closure in a test.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Suite struct PairedDevicesTests {
    @Test func movesInTheMacAnEarlierBuildKept() throws {
        let file = try folder().appendingPathComponent("devices.json"), mac = Receiver().invitation(name: "Mac mini")
        let moved = try PairedDevices.load(from: file, legacyPairedMac: mac.encoded)
        #expect(moved.devices.map(\.invitation) == [mac])
        try moved.write(to: file)
        // Once saved, the file is what counts; the old setting is no longer read. It holds the code without its secret,
        // which goes on sealing keys to the device and so is kept in the Keychain alone.
        let saved = try PairedDevices.load(from: file, legacyPairedMac: Receiver().invitation().encoded)
        #expect(saved.devices.map(\.invitation) == [mac.withoutSecret])
        #expect(saved.devices[0].invitation.secret == Data(count: 32))
        #expect(saved.devices[0].invitation.deliverySecret == nil)
        #expect(try PairedDevices.load(from: folder().appendingPathComponent("devices.json"), legacyPairedMac: nil).devices.isEmpty)
    }

    @Test func refusesAFileFromANewerVersion() throws {
        let file = try folder().appendingPathComponent("devices.json")
        try Data(#"{"version": 2, "devices": []}"#.utf8).write(to: file)
        #expect(throws: PairedDevices.Problem.newerVersion(2)) { try PairedDevices.load(from: file, legacyPairedMac: nil) }
    }

    @Test func addingAddsAndPairingAgainReplacesInPlace() throws {
        let mini = Receiver(), air = Receiver()
        var devices = PairedDevices()
        #expect(try devices.add(mini.invitation(name: "Mac mini")))
        #expect(try devices.add(air.invitation(name: "MacBook Air")))
        #expect(try !devices.add(mini.invitation(name: "Mac mini (new name)")), "the same device paired again isn't new")
        #expect(devices.devices.map(\.invitation.name) == ["Mac mini (new name)", "MacBook Air"])
    }

    /// The list of devices is sealed once per key so a device that missed a key change can open it. A copy sealed
    /// with a key every remaining device has moved on from could only be read by a device that was forgotten.
    @Test func theListOfDevicesIsSealedOnlyWithKeysADeviceMayStillBeOn() throws {
        let mini = Receiver(), air = Receiver(), paired = Date(timeIntervalSince1970: 1_700_000_000)
        let keys = (1...3).map { DatasetKey.generate(version: UInt32($0)) }
        func versions(_ devices: PairedDevices) -> [UInt32] { devices.rosterKeys(of: keys).map(\.version) }
        var devices = PairedDevices()
        try devices.add(mini.invitation(), at: paired)
        #expect(versions(devices) == [1, 2, 3], "paired before the key it holds was noted: any key may be its newest")
        try devices.add(mini.invitation(), keyVersion: 2, at: paired)
        try devices.add(air.invitation(), keyVersion: 2, at: paired)
        #expect(versions(devices) == [2, 3])

        // Each device's report is sealed with the newest key it holds.
        #expect(devices.noteKey(3, heldBy: mini.signer.deviceID, at: paired.addingTimeInterval(10)) == true)
        #expect(versions(devices) == [2, 3], "the other is still on the earlier key")
        #expect(devices.noteKey(3, heldBy: air.signer.deviceID, at: paired.addingTimeInterval(10)) == true)
        #expect(versions(devices) == [3])
        #expect(devices.noteKey(3, heldBy: air.signer.deviceID, at: paired.addingTimeInterval(11)) == false, "nothing new to save")
        #expect(devices.noteKey(2, heldBy: air.signer.deviceID, at: paired.addingTimeInterval(5)) == false, "an old report sent again")
        #expect(versions(devices) == [3])
        // A device restored to an earlier state says so in a newer report, and is sealed for again.
        #expect(devices.noteKey(2, heldBy: air.signer.deviceID, at: paired.addingTimeInterval(20)) == true)
        #expect(versions(devices) == [2, 3])

        let saved = try JSONDecoder().decode(PairedDevices.self, from: JSONEncoder().encode(devices))
        #expect(versions(saved) == [2, 3])
        devices.remove(air.signer.deviceID)
        #expect(versions(devices) == [3], "a forgotten device no longer counts")
    }

    /// A device paired again with another relay, or none, may never have collected what the earlier one took for it.
    /// That is noted with the pairing, on disk, so it is dealt with at a later sync even if the app stops right after.
    @Test func pairingAgainWithAnotherRelayIsNotedUntilItIsDealtWith() throws {
        let relay = "https://relay.example.com", other = "https://other.example.com"
        let mac = Receiver(), id = mac.signer.deviceID
        func changed(_ devices: PairedDevices) -> Bool { devices.devices.first { $0.id == id }?.relayChanged ?? false }
        var devices = PairedDevices()
        try devices.add(mac.invitation())
        #expect(!changed(devices), "a new device has nothing on any relay")
        try devices.add(mac.invitation(relay: relay))
        #expect(!changed(devices), "it had no relay before, so nothing can be stranded on one")
        try devices.add(mac.invitation(relay: relay))
        #expect(!changed(devices), "the same relay")

        try devices.add(mac.invitation(relay: other))
        #expect(changed(devices))
        let saved = try JSONDecoder().decode(PairedDevices.self, from: JSONEncoder().encode(devices))
        #expect(changed(saved), "kept across a launch")
        devices.settledRelayChange(id)
        #expect(!changed(devices))

        try devices.add(mac.invitation())
        #expect(changed(devices), "no relay any more: what the last one held is as stranded")
        devices.startedOver()
        #expect(!changed(devices), "everything goes again, which covers it")
    }

    @Test func everyDeviceUsesTheSameRelayOrNone() throws {
        let relay = "https://relay.example.com", other = "https://other.example.com"
        let mini = Receiver()
        var devices = PairedDevices()
        try devices.add(mini.invitation(relay: relay))
        try devices.add(Receiver().invitation())
        #expect(throws: PairedDevices.Problem.differentRelay(URL(string: relay)!)) { try devices.add(Receiver().invitation(relay: other)) }
        try devices.add(Receiver().invitation(relay: relay))
        #expect(devices.devices.count == 3)
        // The only device on the relay, paired again with a new one, moves the dataset to it.
        var alone = PairedDevices()
        try alone.add(mini.invitation(relay: relay))
        try alone.add(mini.invitation(relay: other))
        #expect(alone.relayURL == URL(string: other))
    }

    /// The first device gets the history from the iPhone; one paired beside it copies it from the others. One paired again
    /// keeps what it was: pairing again to give the iPhone a new address mustn't copy everything again. The roster tells each.
    /// A Mac forgotten and paired again may still hand out the report of its earlier pairing, which says that copy of
    /// the history finished. Only a report made since this pairing says how this one's copy stands.
    @Test func onlyAReportMadeSinceThePairingSaysTheCopyFinished() throws {
        let mini = Receiver(), air = Receiver()
        let paired = Date(timeIntervalSince1970: 1_800_000_000)
        var devices = PairedDevices()
        try devices.add(mini.invitation(), at: paired.addingTimeInterval(-1_000))
        try devices.add(air.invitation(), at: paired)
        var report = VerifyReport(macID: air.signer.deviceID, createdAt: paired.addingTimeInterval(-60), checked: [:], differences: [])
        report.seeding = VerifyReport.Seeding(from: mini.signer.deviceID, done: 9, total: 9, finished: true)
        #expect(devices.noteCopying(report) == nil, "made before it was paired again")
        #expect(!devices.devices[1].copiedHistory)
        report.createdAt = paired.addingTimeInterval(60)
        report.seeding?.finished = false
        #expect(devices.noteCopying(report)?.done == 9)
        #expect(!devices.devices[1].copiedHistory, "still copying")
        report.seeding?.finished = true
        #expect(devices.noteCopying(report)?.finished == true)
        #expect(devices.devices[1].copiedHistory)
        // The first device doesn't copy, whatever a report says.
        report.macID = mini.signer.deviceID
        #expect(devices.noteCopying(report) == nil)
    }

    /// The iPhone keeps a device's ML-KEM public key with the device, replaces it when the device is paired again, and
    /// says of each device how its keys are protected.
    @Test(.enabled(if: KEMKey.isAvailable)) func aDevicesMLKEMKeyIsKeptWithIt() throws {
        let mini = Receiver(), key = try KEMKey.generate(), kemKey = key.publicKey
        // The device's code names its ML-KEM key. Without that the kept key counts for nothing: the list of devices
        // wouldn't be sealed with it either.
        func code() throws -> PairingInvitation {
            try PairingSession(signer: mini.signer, agreementKey: mini.agreementKey, kemKey: key, endpoints: []).invitation.withoutSecret
        }
        var devices = PairedDevices()
        try devices.add(code(), kemKey: kemKey)
        #expect(devices.devices[0].keyProtection == .pairingSecretAndKEM)
        let decoded = try JSONDecoder().decode(PairedDevices.self, from: JSONEncoder().encode(devices))
        #expect(decoded.devices[0].kemKey == kemKey)

        #expect(devices.owesNewKey == nil, "a new device gets the key the strongest way it can from the start")

        // Paired again by an iPhone that couldn't use ML-KEM: the earlier key isn't the one this pairing was made with.
        try devices.add(mini.invitation().withoutSecret)
        #expect(devices.devices[0].kemKey == nil)
        #expect(devices.devices[0].keyProtection == .pairingSecret)
        #expect(devices.owesNewKey == nil)
        #expect(!String(decoding: try JSONEncoder().encode(devices), as: UTF8.self).contains("kemKey"))

        // Paired again with ML-KEM: the key in use reached it the weaker way, so a new one is owed before anything
        // more is sealed. That is what makes pairing again worth it.
        try devices.add(code(), kemKey: kemKey)
        #expect(devices.owesNewKey == true && devices.owesRoster == true)
        devices.changedKey()
        try devices.add(code(), kemKey: kemKey)
        #expect(devices.owesNewKey == nil, "paired again the same way, as to give a new address")

        // A device paired before codes kept their secret.
        var encoded = mini.invitation().encoded
        encoded[4] = 2
        encoded.removeLast(2 + 64) // what version 4 added at the end
        var older = PairedDevices()
        try older.add(PairingInvitation(encoded: encoded))
        #expect(older.devices[0].keyProtection == .agreementKey)
        try older.add(mini.invitation().withoutSecret)
        #expect(older.owesNewKey == true, "paired again with a code that keeps its secret")

        // A kept key the device's code doesn't name isn't counted as protection.
        var unnamed = PairedDevices()
        try unnamed.add(mini.invitation().withoutSecret, kemKey: kemKey)
        #expect(unnamed.devices[0].keyProtection == .pairingSecret)
    }

    /// A device keeps its ID and its keys together, so a code with a listed device's ID and another signing key isn't
    /// that device's, and the iPhone answers it with nothing.
    @Test func aCodeWithAListedDevicesIDAndAnotherKeyIsNotThatDevice() throws {
        let mini = Receiver()
        var devices = PairedDevices()
        try devices.add(mini.invitation().withoutSecret)
        #expect(!devices.holdsAnotherKey(for: mini.invitation()), "the same device, paired again")
        #expect(!devices.holdsAnotherKey(for: Receiver().invitation()), "a device not listed yet")
        let impostor = try PairingSession(signer: SoftwareSigner(deviceID: mini.signer.deviceID), agreementKey: mini.agreementKey,
                                          endpoints: []).invitation
        #expect(devices.holdsAnotherKey(for: impostor))
    }

    @Test func aDevicePairedBesideOthersCopiesTheHistory() throws {
        let mini = Receiver(), air = Receiver()
        var devices = PairedDevices()
        try devices.add(mini.invitation())
        try devices.add(air.invitation())
        #expect(devices.devices.map(\.copiesHistory) == [false, true])
        devices.copiedHistory(air.signer.deviceID)
        #expect(devices.devices[1].copiedHistory)
        try devices.add(mini.invitation())
        #expect(!devices.devices[0].copiesHistory, "paired again, it keeps its history")
        let decoded = try JSONDecoder().decode(PairedDevices.self, from: JSONEncoder().encode(devices))
        #expect(decoded.devices.map(\.invitation) == devices.devices.map(\.invitation.withoutSecret))
        #expect(decoded.devices.map(\.copiesHistory) == [false, true])
        #expect(decoded.devices.map(\.copiedHistory) == [false, true])

        let roster = try Roster(revision: 1, datasetID: UUID(), keys: [.generate(version: 1)],
                                devices: devices.devices.map(\.invitation), removed: [],
                                copying: Set(devices.devices.filter(\.copiesHistory).map(\.id)))
        #expect(roster.devices.map(\.copiesHistory) == [nil, true])
        #expect(try Roster(revision: 1, datasetID: UUID(), keys: [.generate(version: 1)], devices: [mini.invitation()], removed: [])
            .devices.map(\.copiesHistory) == [nil])
    }

    @Test func forgettingRemembersTheDeviceForTheRoster() throws {
        let mini = Receiver()
        var devices = PairedDevices()
        try devices.add(mini.invitation())
        devices.remove(mini.signer.deviceID)
        #expect(devices.devices.isEmpty)
        #expect(devices.removed == [mini.signer.deviceID])
        // Paired again, it is a device again.
        try devices.add(mini.invitation())
        #expect(devices.removed.isEmpty)
    }

    /// What a change leaves owed is kept with the list, on disk, so a new key or a roster that failed, or that the app
    /// was stopped before, is made at the next sync. Without it a forgotten device kept reading with the old key.
    @Test func aChangeLeavesANewKeyAndARosterOwedUntilTheyAreMade() throws {
        let mini = Receiver(), air = Receiver()
        var devices = PairedDevices()
        #expect(devices.owesNewKey == nil && devices.owesRoster == nil)
        try devices.add(mini.invitation())
        #expect(devices.owesRoster == true)
        devices.queuedRoster()
        try devices.add(air.invitation())
        devices.queuedRoster()

        devices.remove(air.signer.deviceID)
        #expect(devices.owesNewKey == true)
        let saved = try JSONDecoder().decode(PairedDevices.self, from: JSONEncoder().encode(devices))
        #expect(saved.owesNewKey == true && saved.owesRoster == true, "survives the app stopping")
        devices.changedKey()
        #expect(devices.owesNewKey == nil && devices.owesRoster == true, "the roster carries the new key")
        devices.queuedRoster()
        #expect(devices.owesRoster == nil)

        // Starting over empties the outbox, and with it a roster a device was still waiting for.
        devices.startedOver()
        #expect(devices.owesRoster == true)
    }
}

@Test func theEngineQueuesARosterInTurn() async throws {
    let directory = try folder(), phone = SoftwareSigner(deviceID: UUID()), key = DatasetKey.generate(version: 1)
    let state = try SyncState(file: directory.appendingPathComponent("state.json"))
    let outbox = try Outbox(directory: directory.appendingPathComponent("outbox"))
    let sealer = EnvelopeSealer(datasetID: UUID(), key: key, signer: phone)
    let engine = SyncEngine(source: NothingNew(), outbox: outbox, state: state, transport: InMemoryTransport(), sealer: sealer)
    let roster = try Roster(revision: 1, datasetID: sealer.datasetID, keys: [key], devices: [Receiver().invitation()], removed: [])
    try await engine.queue(roster)
    try await engine.queue(roster)
    #expect(try await outbox.sequences() == [1, 2])
    let opener = EnvelopeOpener(keyring: Keyring(datasetID: sealer.datasetID, datasetKeys: [key], trustedProducers: [phone.deviceID: phone.publicKey]))
    let first = try #require(await outbox.oldest())
    #expect(try opener.openBatch(first).roster == roster)
}

/// A Mac about to hand its history to another applies everything it has first. A plain receive returns at once when a
/// pass is already running, with that pass's batches not applied yet: they would land behind the pages already sent.
@Test func aReceiveBeforeASeedWaitsForTheOneRunning() async throws {
    let phone = SoftwareSigner(deviceID: UUID()), key = DatasetKey.generate(version: 1), datasetID = UUID()
    let batch = ChangeBatch(streamID: UUID(), sequence: 1, deviceID: "iphone", createdAt: Date(), upserts: [], deletions: [UUID()])
    let transport = InMemoryTransport(), store = SlowStore()
    await transport.push(try EnvelopeSealer(datasetID: datasetID, key: key, signer: phone).seal(batch))
    let inbox = try Inbox(transport: transport,
                          keyring: Keyring(datasetID: datasetID, datasetKeys: [key], trustedProducers: [phone.deviceID: phone.publicKey]),
                          store: store, directory: folder())

    let running = Task { try await inbox.receive() }
    try await Task.sleep(for: .milliseconds(50))
    #expect(try await inbox.receive().applied == 0, "left to the pass that is running")
    #expect(await store.applied == 0, "which hasn't applied it yet")
    _ = try await inbox.receiveWhenFree()
    #expect(await store.applied == 1)
    _ = try await running.value
}

private actor SlowStore: BatchStore {
    var applied = 0
    func apply(_ batch: ChangeBatch) async throws {
        try await Task.sleep(for: .milliseconds(300))
        applied += 1
    }
}

/// The roster is what hands a device the newer keys. After the iPhone starts over, the earlier rosters are gone from the
/// outbox, so the one queued then must open with whichever key a device still holds.
@Test func aRosterIsSealedOnceWithEveryKeySoADeviceBehindOpensOne() async throws {
    let directory = try folder(), phone = SoftwareSigner(deviceID: UUID())
    let keys = (1...3).map { DatasetKey.generate(version: UInt32($0)) }
    let sealer = EnvelopeSealer(datasetID: UUID(), key: keys[2], signer: phone)
    let outbox = try Outbox(directory: directory.appendingPathComponent("outbox"))
    let engine = SyncEngine(source: NothingNew(), outbox: outbox, state: try SyncState(file: directory.appendingPathComponent("state.json")),
                            transport: InMemoryTransport(), sealer: sealer)
    let roster = try Roster(revision: 5, datasetID: sealer.datasetID, keys: keys, devices: [Receiver().invitation()], removed: [])
    try await engine.queue(roster, sealedWith: keys)

    let pending = try await outbox.pending()
    #expect(pending.count == 3)
    for key in keys {
        let opener = EnvelopeOpener(keyring: Keyring(datasetID: sealer.datasetID, datasetKeys: [key],
                                                     trustedProducers: [phone.deviceID: phone.publicKey]))
        #expect(pending.filter { (try? opener.openBatch($0))?.roster == roster }.count == 1, "one copy for key \(key.version)")
    }
}

private struct NothingNew: ChangeSource {
    func changes(for metric: HealthMetric, after anchor: Data?) -> SourceChanges {
        SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false)
    }
}
