#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import HealthPaneSecurity

private let datasetID = UUID()
private let streamID = UUID()

/// One iPhone (the sealer) and one Mac that trusts it (the opener).
private struct Pair {
    let signer = SoftwareSigner(deviceID: UUID())
    let key = DatasetKey.generate(version: 1)

    var sealer: EnvelopeSealer { EnvelopeSealer(datasetID: datasetID, key: key, signer: signer) }

    var opener: EnvelopeOpener {
        EnvelopeOpener(keyring: Keyring(
            datasetID: datasetID,
            datasetKeys: [key],
            trustedProducers: [signer.deviceID: signer.publicKey]
        ))
    }

    func seal(_ text: String = "hello", sequence: UInt64 = 1) throws -> SealedEnvelope {
        try sealer.seal(Data(text.utf8), streamID: streamID, sequence: sequence, batchID: UUID())
    }
}

/// Flips one bit of the encoded envelope at `offset`.
private func flippingBit(at offset: Int, in envelope: SealedEnvelope) -> Data {
    var bytes = envelope.encoded
    bytes[offset] ^= 0x01
    return bytes
}

@Test func roundTrip() throws {
    let pair = Pair()
    let envelope = try pair.seal("steps: 42", sequence: 7)

    let (header, plaintext) = try pair.opener.open(envelope.encoded)

    #expect(String(decoding: plaintext, as: UTF8.self) == "steps: 42")
    #expect(header == envelope.header)
    #expect(header.sequence == 7)
    #expect(header.streamID == streamID)
    #expect(header.producerID == pair.signer.deviceID)
}

@Test func headerIsReadableWithoutKeys() throws {
    let envelope = try Pair().seal(sequence: 3)
    let parsed = try SealedEnvelope(encoded: envelope.encoded)
    #expect(parsed == envelope)
    #expect(parsed.header.encoded().count == EnvelopeHeader.byteCount)
}

@Test func contentsAreEncrypted() throws {
    let secret = "resting heart rate 51"
    let envelope = try Pair().seal(secret)
    #expect(envelope.encoded.range(of: Data(secret.utf8)) == nil)
}

@Test func everySealUsesAFreshNonce() throws {
    let pair = Pair()
    #expect(try pair.seal().header.nonce != pair.seal().header.nonce)
}

@Test(arguments: [
    10,                                  // dataset ID
    40,                                  // sequence
    EnvelopeHeader.byteCount - 1,        // nonce
    EnvelopeHeader.byteCount + 4,        // ciphertext
])
func rejectsAnyChangedByte(offset: Int) throws {
    let pair = Pair()
    let tampered = flippingBit(at: offset, in: try pair.seal())
    #expect(throws: (any Error).self) { try pair.opener.open(tampered) }
}

@Test func rejectsAChangedSignature() throws {
    let pair = Pair()
    let envelope = try pair.seal()
    let tampered = flippingBit(at: envelope.encoded.count - 1, in: envelope)
    #expect(throws: EnvelopeError.badSignature) { try pair.opener.open(tampered) }
}

@Test func rejectsAChangedHeaderEvenWhenReSigned() throws {
    // A trusted device can't move an envelope to another stream or sequence after sealing,
    // because the header is also bound into the encryption.
    let pair = Pair()
    let envelope = try pair.seal(sequence: 1)
    var header = envelope.header
    header.sequence = 99
    let resigned = SealedEnvelope(
        header: header,
        ciphertext: envelope.ciphertext,
        signature: try pair.signer.signature(for: SealedEnvelope.signedBytes(header: header, ciphertext: envelope.ciphertext))
    )
    #expect(throws: EnvelopeError.decryptionFailed) { try pair.opener.open(resigned) }
}

@Test func rejectsAnUntrustedDevice() throws {
    let pair = Pair()
    let stranger = SoftwareSigner(deviceID: UUID())
    let envelope = try EnvelopeSealer(datasetID: datasetID, key: pair.key, signer: stranger)
        .seal(Data("hi".utf8), streamID: streamID, sequence: 1, batchID: UUID())
    #expect(throws: EnvelopeError.unknownProducer(stranger.deviceID)) { try pair.opener.open(envelope.encoded) }
}

@Test func rejectsAnImpostorUsingATrustedDeviceID() throws {
    let pair = Pair()
    let impostor = SoftwareSigner(deviceID: pair.signer.deviceID)
    let envelope = try EnvelopeSealer(datasetID: datasetID, key: pair.key, signer: impostor)
        .seal(Data("hi".utf8), streamID: streamID, sequence: 1, batchID: UUID())
    #expect(throws: EnvelopeError.badSignature) { try pair.opener.open(envelope.encoded) }
}

@Test func rejectsAnotherDataset() throws {
    let pair = Pair()
    var opener = pair.opener
    opener.keyring.datasetID = UUID()
    #expect(throws: EnvelopeError.wrongDataset) { try opener.open(pair.seal().encoded) }
}

@Test func rejectsAMissingKeyVersion() throws {
    let pair = Pair()
    var opener = pair.opener
    opener.keyring.datasetKeys = [:]
    #expect(throws: EnvelopeError.unknownKeyVersion(1)) { try opener.open(pair.seal().encoded) }
}

@Test func rejectsTheWrongKey() throws {
    let pair = Pair()
    var opener = pair.opener
    opener.keyring.datasetKeys = [1: DatasetKey.generate(version: 1)]
    #expect(throws: EnvelopeError.decryptionFailed) { try opener.open(pair.seal().encoded) }
}

@Test func opensOlderKeyVersionsAfterRotation() throws {
    let pair = Pair()
    let old = try pair.seal("before rotation")
    let newKey = DatasetKey.generate(version: 2)
    var opener = pair.opener
    opener.keyring.datasetKeys[2] = newKey
    let new = try EnvelopeSealer(datasetID: datasetID, key: newKey, signer: pair.signer)
        .seal(Data("after".utf8), streamID: streamID, sequence: 2, batchID: UUID())

    #expect(try opener.open(old) == Data("before rotation".utf8))
    #expect(try opener.open(new) == Data("after".utf8))
}

@Test func rejectsTruncatedAndPaddedInput() throws {
    let encoded = try Pair().seal().encoded
    for count in [0, 3, EnvelopeHeader.byteCount, encoded.count - 1] {
        #expect(throws: EnvelopeError.malformed("truncated")) { try SealedEnvelope(encoded: encoded.prefix(count)) }
    }
    #expect(throws: EnvelopeError.malformed("extra bytes after signature")) {
        try SealedEnvelope(encoded: encoded + Data([0]))
    }
}

@Test func rejectsOtherFilesAndNewerVersions() throws {
    let encoded = try Pair().seal().encoded
    #expect(throws: EnvelopeError.malformed("not a HealthPane envelope")) {
        try SealedEnvelope(encoded: Data("{\"version\":1}".utf8) + encoded)
    }
    var newer = encoded
    newer[4] = 2
    #expect(throws: EnvelopeError.unsupportedVersion(2)) { try SealedEnvelope(encoded: newer) }
}

@Test func refusesToSealOversizedBatches() throws {
    let big = Data(count: SealedEnvelope.maxByteCount)
    #expect(throws: EnvelopeError.tooLarge(bytes: big.count + 178)) {
        try Pair().sealer.seal(big, streamID: streamID, sequence: 1, batchID: UUID())
    }
}

@Test func datasetKeysMustBe32Bytes() {
    #expect(throws: EnvelopeError.self) { try DatasetKey(version: 1, rawRepresentation: Data(count: 16)) }
    let key = DatasetKey.generate(version: 4)
    #expect(key.rawRepresentation.count == 32)
}

@Suite struct DeliveryReceiptTests {
    let mac = SoftwareSigner(deviceID: UUID())

    @Test func acceptsOnlyTheMacsSignatureForTheseExactBytes() throws {
        let envelope = try Pair().seal().encoded
        let receipt = try DeliveryReceipt.sign(envelope, as: mac)

        #expect(DeliveryReceipt.isValid(receipt, for: envelope, macID: mac.deviceID, macKey: mac.publicKey))

        var other = envelope
        other[other.count - 1] ^= 1
        #expect(!DeliveryReceipt.isValid(receipt, for: other, macID: mac.deviceID, macKey: mac.publicKey), "a receipt covers one envelope")

        let impostor = SoftwareSigner(deviceID: mac.deviceID)
        let forged = try DeliveryReceipt.sign(envelope, as: impostor)
        #expect(!DeliveryReceipt.isValid(forged, for: envelope, macID: mac.deviceID, macKey: mac.publicKey), "the Mac's ID alone proves nothing")
        #expect(!DeliveryReceipt.isValid(Data(), for: envelope, macID: mac.deviceID, macKey: mac.publicKey))
    }
}
