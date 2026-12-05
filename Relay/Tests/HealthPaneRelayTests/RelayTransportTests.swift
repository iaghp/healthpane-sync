import Foundation
import HealthPaneRelay
import HealthPaneSecurity
import HealthPaneSync
import Hummingbird
import HummingbirdTesting
import Testing

/// The iPhone and Mac clients against a real running relay, over HTTP.
@Test func phoneToMacThroughTheRelay() async throws {
    let f = Fixture()
    try await withRelay(.live) { client in
        let relay = relayURL(client)

        // The Mac registers itself with the setup token, then registers the phone by its token hash.
        let setup = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: setupToken)
        try await setup.registerDevice(f.macID, role: .mac, tokenHash: RelayToken.hash(f.macToken))
        try await RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.macToken)
            .registerDevice(f.phone.deviceID, role: .phone, tokenHash: RelayToken.hash(f.phoneToken))
        let phone = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.phoneToken)

        // The phone pushes three envelopes, one of them twice.
        let sealer = EnvelopeSealer(datasetID: f.datasetID, key: f.key, signer: f.phone)
        let envelopes = try (1...3).map {
            try sealer.seal(Data("batch \($0)".utf8), streamID: f.streamID, sequence: UInt64($0), batchID: UUID())
        }
        for envelope in envelopes { try await phone.push(envelope) }
        try await phone.push(envelopes[0])

        // Resealing a batch ID with different bytes is refused.
        let resealed = try sealer.seal(Data("changed".utf8), streamID: f.streamID, sequence: 1, batchID: envelopes[0].header.batchID)
        await #expect(throws: RelayTransport.Failure.conflictingEnvelope) { try await phone.push(resealed) }

        // The Mac pulls everything and opens it with its keys. The relay never had them.
        let mac = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.macToken)
        let pulled = try await mac.pull(after: nil)
        #expect(pulled.envelopes == envelopes.map(\.encoded))
        #expect(!pulled.hasMore)
        let opener = EnvelopeOpener(keyring: Keyring(datasetID: f.datasetID, datasetKeys: [f.key], trustedProducers: [f.phone.deviceID: f.phone.publicKey]))
        #expect(try pulled.envelopes.map { String(decoding: try opener.open($0).plaintext, as: UTF8.self) } == ["batch 1", "batch 2", "batch 3"])

        // After the Mac acknowledges, the relay deletes them, and the cursor still continues from there.
        // Only then can the phone tell that the Mac has everything it left.
        #expect(try await !phone.status().everythingCollected)
        try await mac.acknowledge(pulled.cursor!)
        #expect(try await phone.status().everythingCollected)
        try await phone.push(try sealer.seal(Data("batch 4".utf8), streamID: f.streamID, sequence: 4, batchID: UUID()))
        #expect(try await mac.pull(after: pulled.cursor).envelopes.count == 1)

        // Starting again from scratch is refused, because the first three are gone: the Mac is told
        // where to resume, and asks the phone to send everything again.
        await #expect(throws: RelayTransport.Failure.historyUnavailable(resumeAfter: pulled.cursor!)) {
            try await mac.pull(after: nil)
        }
        try await mac.requestResync()
        #expect(try await phone.status().resyncRequested)
        try await phone.clearResync()
        let status = try await phone.status()
        let acked = Int64(String(decoding: pulled.cursor!.token, as: UTF8.self))!
        #expect(status.floor == acked && status.latest > acked && !status.resyncRequested)

        // A lost phone is revoked by the Mac.
        try await mac.removeDevice(f.phone.deviceID)
        await #expect(throws: RelayTransport.Failure.notAllowed) { try await phone.push(envelopes[0]) }
        // Revoking it again also succeeds, so a Mac that retries a revocation the relay already made
        // is told it's done.
        try await mac.removeDevice(f.phone.deviceID)
    }
}

@Test func relayTokens() {
    let token = RelayToken.generate()
    #expect(token.count == 43)
    #expect(token != RelayToken.generate())
    #expect(RelayToken.hash(token).count == 64)
    #expect(RelayToken.hash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
}

/// Waking the phone through a real running relay, with the client calls the apps use.
@Test func wakingThePhoneThroughTheRelay() async throws {
    let f = Fixture(), apns = FakeAPNs()
    try await withRelay(.live, sendPush: apns.send) { client in
        let relay = relayURL(client)
        let setup = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: setupToken)
        try await setup.registerDevice(f.macID, role: .mac, tokenHash: RelayToken.hash(f.macToken))
        let mac = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.macToken)
        try await mac.registerDevice(f.phone.deviceID, role: .phone, tokenHash: RelayToken.hash(f.phoneToken))
        let phone = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.phoneToken)

        // The phone sends its token as lowercase hex, leading zeros included.
        let pushToken = Data(Array(repeating: [0x00, 0x0f, 0xab, 0xff] as [UInt8], count: 8).joined())
        try await phone.registerPushToken(pushToken, environment: .development)
        await #expect(throws: RelayTransport.Failure.notAllowed) { try await mac.registerPushToken(pushToken, environment: .production) }
        await #expect(throws: RelayTransport.Failure.notAllowed) { try await phone.wakePhones() }

        try await mac.wakePhones()
        #expect(apns.pushes == [.init(token: String(repeating: "000fabff", count: 8), environment: .development)])

        // A second wake moments later is refused, and nothing is sent.
        let error = await #expect(throws: RelayTransport.Failure.self) { try await mac.wakePhones() }
        #expect({ if case .refused(status: 429, _) = error { true } else { false } }())
        #expect(apns.pushes.count == 1)
    }

    // A relay without an Apple push key says so.
    try await withRelay(.live) { client in
        let relay = relayURL(client)
        let setup = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: setupToken)
        try await setup.registerDevice(f.macID, role: .mac, tokenHash: RelayToken.hash(f.macToken))
        let mac = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.macToken)
        await #expect(throws: RelayTransport.Failure.pushNotConfigured) { try await mac.wakePhones() }
    }
}

/// The Mac leaves a sealed Verify report on the relay; the phone collects it and opens it with the Mac's key.
@Test func verifyReportsThroughTheRelay() async throws {
    let f = Fixture()
    let macSigner = SoftwareSigner(deviceID: f.macID)
    try await withRelay(.live) { client in
        let relay = relayURL(client)
        let setup = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: setupToken)
        try await setup.registerDevice(f.phone.deviceID, role: .phone, tokenHash: RelayToken.hash(f.phoneToken))
        try await setup.registerDevice(f.macID, role: .mac, tokenHash: RelayToken.hash(f.macToken))
        let phone = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.phoneToken)
        let mac = RelayTransport(baseURL: relay, datasetID: f.datasetID, token: f.macToken)

        #expect(try await phone.fetchReport(from: f.macID) == nil)
        let report = VerifyReport(macID: f.macID, createdAt: Date(timeIntervalSince1970: 1_800_000_000), checked: [:], differences: [])
        let sealed = try report.sealed(by: EnvelopeSealer(datasetID: f.datasetID, key: f.key, signer: macSigner))
        try await mac.leaveReport(sealed)
        let fetched = try #require(try await phone.fetchReport(from: f.macID))
        let keyring = Keyring(datasetID: f.datasetID, datasetKeys: [f.key], trustedProducers: [f.macID: macSigner.publicKey])
        #expect(try VerifyReport(opening: fetched, keyring: keyring, macID: f.macID) == report)

        // A newer report replaces it.
        var newer = report
        newer.createdAt = report.createdAt.addingTimeInterval(60)
        try await mac.leaveReport(try newer.sealed(by: EnvelopeSealer(datasetID: f.datasetID, key: f.key, signer: macSigner)))
        #expect(try VerifyReport(opening: try #require(try await phone.fetchReport(from: f.macID)), keyring: keyring, macID: f.macID) == newer)

        // Only a Mac leaves one, only its own, only for its dataset, and only an envelope.
        await #expect(throws: RelayTransport.Failure.notAllowed) { try await phone.leaveReport(sealed) }
        let asPhone = try report.sealed(by: EnvelopeSealer(datasetID: f.datasetID, key: f.key, signer: f.phone))
        let otherDataset = try report.sealed(by: EnvelopeSealer(datasetID: UUID(), key: f.key, signer: macSigner))
        for refused in [asPhone, otherDataset, Data("not an envelope".utf8)] {
            let error = await #expect(throws: RelayTransport.Failure.self) { try await mac.leaveReport(refused) }
            #expect({ if case .refused(status: 400, _) = error { true } else { false } }())
        }

        // A removed Mac's report goes with it. A Mac removes a Mac: here, itself.
        try await mac.removeDevice(f.macID)
        #expect(try await phone.fetchReport(from: f.macID) == nil)
    }
}
