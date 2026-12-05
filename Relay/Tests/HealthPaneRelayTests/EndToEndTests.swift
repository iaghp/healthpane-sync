import Foundation
import HealthPaneSecurity
import HealthPaneSync
import Testing

/// The whole route the apps use when the Mac isn't reachable directly: the iPhone's `SyncEngine`
/// sends through `DeviceFanout` to the relay, and each Mac's `RelayInbound` collects into its
/// `EnvelopeFolder`, which its `Inbox` applies.
@Test func healthDataReachesTheMacThroughTheRelay() async throws {
    try await withRelay(.live) { client in
        let url = relayURL(client)
        let datasetID = UUID(), key = DatasetKey.generate(version: 1)
        let phone = SoftwareSigner(deviceID: UUID())
        let keyring = Keyring(datasetID: datasetID, datasetKeys: [key], trustedProducers: [phone.deviceID: phone.publicKey])
        let samples = (0..<5).map { sample(at: Double($0) * 60) }

        // Pairing: the Mac signs up with the setup token, then registers the token the phone made.
        let macAccount = try await RelayAccount.signUp(url: url, setupToken: setupToken, datasetID: datasetID,
                                                       deviceID: UUID(), role: .mac)
        let phoneToken = RelayToken.generate()
        try await macAccount.transport.registerDevice(phone.deviceID, role: .phone, tokenHash: RelayToken.hash(phoneToken))
        let phoneAccount = RelayAccount(url: url, datasetID: datasetID, deviceID: phone.deviceID, token: phoneToken)

        // The phone syncs while the Mac is away, so everything goes to the relay.
        let phoneFolder = try temporaryDirectory()
        let relay = phoneAccount.transport
        func phoneEngine() throws -> SyncEngine {
            try SyncEngine(
                source: AllSamplesSource(samples),
                outbox: Outbox(directory: phoneFolder.appendingPathComponent("outbox")),
                state: SyncState(file: phoneFolder.appendingPathComponent("state.json")),
                transport: DeviceFanout(routes: [.init(deviceID: macAccount.deviceID, direct: UnreachableMac(), usesRelay: true)], relay: relay),
                sealer: EnvelopeSealer(datasetID: datasetID, key: key, signer: phone),
                metrics: [.heartRate]
            )
        }
        let sent = try await phoneEngine().sync()
        #expect(sent.sent == 1 && sent.remaining == 0 && sent.error == nil)

        // The Mac collects, applies, and the relay deletes what it acknowledged.
        let mac = try MacSide(account: macAccount)
        let first = try await mac.inbound.fetch(keyring: keyring)
        #expect(first == RelayInbound.Result(stored: 1, skipped: 0, resyncRequested: false))
        #expect(try await mac.receive(keyring) == Set(samples.map(\.id)))
        let status = try await relay.status()
        #expect(status.floor == status.latest && status.latest > 0)
        // Nothing new: nothing stored, nothing acknowledged twice.
        #expect(try await mac.inbound.fetch(keyring: keyring) == RelayInbound.Result())

        // Something signed by an unpaired device is dropped, not stored.
        let stranger = EnvelopeSealer(datasetID: datasetID, key: key, signer: SoftwareSigner(deviceID: UUID()))
        try await relay.push(try stranger.seal(Data("junk".utf8), streamID: UUID(), sequence: 1, batchID: UUID()))
        #expect(try await mac.inbound.fetch(keyring: keyring).skipped == 1)

        // A Mac added beside the first copies the history from it (docs/devices.md), so it starts collecting at the
        // relay's floor and doesn't ask the phone for what was deleted before it joined.
        let besideAccount = try await RelayAccount.signUp(url: url, setupToken: setupToken, datasetID: datasetID,
                                                          deviceID: UUID(), role: .mac)
        let beside = try MacSide(account: besideAccount)
        try await beside.inbound.startAtFloor()
        #expect(try await !beside.inbound.fetch(keyring: keyring).resyncRequested)
        #expect(try await !relay.status().resyncRequested)
        try await secondMacLeaves(besideAccount, using: macAccount)

        // A second Mac added later missed history the relay already deleted. It asks the phone to
        // send everything again.
        let secondAccount = try await RelayAccount.signUp(url: url, setupToken: setupToken, datasetID: datasetID,
                                                          deviceID: UUID(), role: .mac)
        let second = try MacSide(account: secondAccount)
        #expect(try await second.inbound.fetch(keyring: keyring).resyncRequested)
        #expect(try await second.receive(keyring).isEmpty)

        // The phone sees the request when it next syncs, starts over and sends everything again.
        #expect(try await relay.status().resyncRequested)
        try FileManager.default.removeItem(at: phoneFolder.appendingPathComponent("state.json"))
        try FileManager.default.removeItem(at: phoneFolder.appendingPathComponent("outbox"))
        try await phoneEngine().sync()
        try await relay.clearResync()

        #expect(try await second.inbound.fetch(keyring: keyring) == RelayInbound.Result(stored: 1, skipped: 0, resyncRequested: false))
        #expect(try await second.receive(keyring) == Set(samples.map(\.id)))
        // The first Mac gets the new copy too, which changes nothing it has.
        #expect(try await mac.inbound.fetch(keyring: keyring).stored == 1)
        #expect(try await mac.receive(keyring) == Set(samples.map(\.id)))
    }
}

/// A Mac that used another relay before still has that relay's position on disk. Here it would be ahead of
/// anything stored, which the relay answers as missed history, and the Mac would ask the iPhone for everything again.
@Test func aPositionFromAnotherRelayIsNotUsedOnThisOne() async throws {
    try await withRelay(.live) { client in
        let url = relayURL(client)
        let datasetID = UUID(), key = DatasetKey.generate(version: 1)
        let phone = SoftwareSigner(deviceID: UUID())
        let keyring = Keyring(datasetID: datasetID, datasetKeys: [key], trustedProducers: [phone.deviceID: phone.publicKey])
        let macAccount = try await RelayAccount.signUp(url: url, setupToken: setupToken, datasetID: datasetID,
                                                       deviceID: UUID(), role: .mac)
        let phoneToken = RelayToken.generate()
        try await macAccount.transport.registerDevice(phone.deviceID, role: .phone, tokenHash: RelayToken.hash(phoneToken))
        let sealer = EnvelopeSealer(datasetID: datasetID, key: key, signer: phone)
        try await RelayTransport(baseURL: url, datasetID: datasetID, token: phoneToken)
            .push(try sealer.seal(Data("batch".utf8), streamID: UUID(), sequence: 1, batchID: UUID()))

        // Position 20 on another relay. This one has stored one envelope, so 20 is ahead of it.
        let mac = try MacSide(account: macAccount)
        let cursorFile = mac.directory.appendingPathComponent("relay-cursor.json")
        try Data(#"{"token":"MjA=","relay":"https://another.example"}"#.utf8).write(to: cursorFile)
        #expect(try await mac.inbound.fetch(keyring: keyring) == RelayInbound.Result(stored: 1, skipped: 0, resyncRequested: false))
        #expect(try await !macAccount.transport.status().resyncRequested)

        // The position saved now says which relay it is on. One saved before that was kept is taken as this
        // relay's, so updating the app doesn't collect from the beginning and find history missing.
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: cursorFile)) as? [String: String])
        #expect(saved["relay"] == url.absoluteString)
        try JSONSerialization.data(withJSONObject: ["token": saved["token"]]).write(to: cursorFile)
        #expect(try await mac.inbound.fetch(keyring: keyring) == RelayInbound.Result())
    }
}

/// A Mac that is done with: revoked, so it holds nothing back on the relay.
private func secondMacLeaves(_ account: RelayAccount, using mac: RelayAccount) async throws {
    try await mac.transport.removeDevice(account.deviceID)
}

/// One Mac's relay collection and inbox, each in its own folder.
private struct MacSide {
    let inbound: RelayInbound
    let folder: EnvelopeFolder
    let store = ReplicaStore()
    let directory: URL

    init(account: RelayAccount) throws {
        directory = try temporaryDirectory()
        folder = try EnvelopeFolder(directory: directory.appendingPathComponent("envelopes"))
        inbound = RelayInbound(relay: account.transport, folder: folder,
                               cursorFile: directory.appendingPathComponent("relay-cursor.json"))
    }

    /// Applies what's in the folder, and returns the IDs of the samples this Mac now has.
    func receive(_ keyring: Keyring) async throws -> Set<UUID> {
        let inbox = try Inbox(transport: folder, keyring: keyring, store: store, directory: directory.appendingPathComponent("inbox"))
        _ = try await inbox.receive()
        return Set(await store.replica.samples.keys)
    }
}

/// Health data that hands out everything on the first read, as a phone starting over would.
private struct AllSamplesSource: ChangeSource {
    let samples: [HealthSample]
    init(_ samples: [HealthSample]) { self.samples = samples }

    func changes(for metric: HealthMetric, after anchor: Data?) -> SourceChanges {
        SourceChanges(upserts: anchor == nil ? samples : [], deletions: [], anchor: Data("read".utf8), hasMore: false)
    }
}

/// The direct link to a Mac that's asleep or on another network.
private struct UnreachableMac: SyncTransport {
    struct Unreachable: Error {}
    func push(_ envelope: SealedEnvelope) async throws { throw Unreachable() }
    func pull(after cursor: SyncCursor?) async throws -> PullResult { PullResult(envelopes: [], cursor: cursor, hasMore: false) }
}

private func sample(at seconds: TimeInterval) -> HealthSample {
    let start = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
    return HealthSample(id: UUID(), metric: .heartRate, start: start, end: start, value: 60, source: "com.apple.health")
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
