#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import HealthPaneSecurity

/// A fixed envelope in `Fixtures/envelope-v1.json` at the repo root, so other implementations
/// (a relay in another language, say) can check they read and write the same bytes.
///
/// To regenerate it after a deliberate format change: `HP_WRITE_FIXTURES=1 swift test`.
private struct TestVector: Codable {
    var datasetID: UUID
    var streamID: UUID
    var sequence: UInt64
    var batchID: UUID
    var producerID: UUID
    var keyVersion: UInt32
    var datasetKey: String
    var producerPrivateKey: String
    var producerPublicKey: String
    var nonce: String
    var plaintext: String
    var envelope: String
}

private let fixtureURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // HealthPaneSecurityTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // HealthPaneKit
    .deletingLastPathComponent()  // repo root
    .appendingPathComponent("Fixtures/envelope-v1.json")

private func makeVector() throws -> TestVector {
    let privateKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
    let signer = SoftwareSigner(deviceID: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!, privateKey: privateKey)
    let key = try DatasetKey(version: 1, rawRepresentation: Data(repeating: 0x22, count: 32))
    let datasetID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let streamID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    let batchID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    let nonce = try ChaChaPoly.Nonce(data: Data(repeating: 0x33, count: 12))
    let plaintext = #"{"version":1,"upserts":[],"deletions":[]}"#

    let envelope = try EnvelopeSealer(datasetID: datasetID, key: key, signer: signer)
        .seal(Data(plaintext.utf8), streamID: streamID, sequence: 42, batchID: batchID, nonce: nonce)

    return TestVector(
        datasetID: datasetID,
        streamID: streamID,
        sequence: 42,
        batchID: batchID,
        producerID: signer.deviceID,
        keyVersion: 1,
        datasetKey: key.rawRepresentation.hex,
        producerPrivateKey: privateKey.rawRepresentation.hex,
        producerPublicKey: privateKey.publicKey.x963Representation.hex,
        nonce: Data(nonce).hex,
        plaintext: plaintext,
        envelope: envelope.encoded.hex
    )
}

@Test func matchesTheStoredTestVector() throws {
    if ProcessInfo.processInfo.environment["HP_WRITE_FIXTURES"] != nil {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: fixtureURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(try makeVector()).write(to: fixtureURL)
    }
    let stored = try JSONDecoder().decode(TestVector.self, from: Data(contentsOf: fixtureURL))
    let envelope = try SealedEnvelope(encoded: Data(hex: stored.envelope))

    // The stored envelope opens with the stored keys.
    let opener = EnvelopeOpener(keyring: Keyring(
        datasetID: stored.datasetID,
        datasetKeys: [try DatasetKey(version: stored.keyVersion, rawRepresentation: Data(hex: stored.datasetKey))],
        trustedProducers: [stored.producerID: try P256.Signing.PublicKey(x963Representation: Data(hex: stored.producerPublicKey))]
    ))
    #expect(try opener.open(envelope) == Data(stored.plaintext.utf8))
    #expect(envelope.header.sequence == stored.sequence)
    #expect(envelope.header.batchID == stored.batchID)

    // Sealing the same input again gives the same bytes up to the signature
    // (ECDSA signatures are randomised, so only their validity can be compared).
    let fresh = try SealedEnvelope(encoded: Data(hex: makeVector().envelope))
    #expect(fresh.signedBytes == envelope.signedBytes)
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
