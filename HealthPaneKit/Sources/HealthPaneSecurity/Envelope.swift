#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public enum EnvelopeError: Error, Equatable {
    case malformed(String)
    case unsupportedVersion(UInt8)
    case tooLarge(bytes: Int)
    case wrongDataset
    case unknownProducer(UUID)
    case badSignature
    case unknownKeyVersion(UInt32)
    case decryptionFailed
}

/// The readable, tamper-proof front of an envelope. The relay uses it to route and order
/// envelopes without being able to read what's inside.
public struct EnvelopeHeader: Sendable, Equatable {
    public enum Compression: UInt8, Sendable {
        case none = 0
    }

    static let magic = Data("HPEN".utf8)
    public static let currentVersion: UInt8 = 1
    public static let byteCount = 94

    public var version: UInt8
    public var compression: Compression
    public var datasetID: UUID
    public var streamID: UUID
    public var sequence: UInt64
    public var batchID: UUID
    public var producerID: UUID
    public var keyVersion: UInt32
    public var nonce: Data

    public init(
        datasetID: UUID,
        streamID: UUID,
        sequence: UInt64,
        batchID: UUID,
        producerID: UUID,
        keyVersion: UInt32,
        nonce: Data,
        compression: Compression = .none
    ) {
        self.version = Self.currentVersion
        self.compression = compression
        self.datasetID = datasetID
        self.streamID = streamID
        self.sequence = sequence
        self.batchID = batchID
        self.producerID = producerID
        self.keyVersion = keyVersion
        self.nonce = nonce
    }

    func encoded() -> Data {
        var bytes = Self.magic
        bytes.append(version)
        bytes.append(compression.rawValue)
        bytes.append(uuid: datasetID)
        bytes.append(uuid: streamID)
        bytes.append(bigEndian: sequence)
        bytes.append(uuid: batchID)
        bytes.append(uuid: producerID)
        bytes.append(bigEndian: keyVersion)
        bytes.append(nonce)
        return bytes
    }

    init(reading reader: inout ByteReader) throws {
        guard try reader.read(count: 4) == Self.magic else { throw EnvelopeError.malformed("not a HealthPane envelope") }
        version = try reader.readByte()
        // Check the version before reading the rest: a newer version may lay it out differently.
        guard version == Self.currentVersion else { throw EnvelopeError.unsupportedVersion(version) }
        guard let compression = Compression(rawValue: try reader.readByte()) else {
            throw EnvelopeError.malformed("unknown compression")
        }
        self.compression = compression
        datasetID = try reader.readUUID()
        streamID = try reader.readUUID()
        sequence = try reader.readUInt64()
        batchID = try reader.readUUID()
        producerID = try reader.readUUID()
        keyVersion = try reader.readUInt32()
        nonce = try reader.read(count: 12)
    }
}

public struct SealedEnvelope: Sendable, Equatable {
    public static let maxByteCount = 1_000_000

    public let header: EnvelopeHeader
    /// The encrypted contents followed by the 16-byte authentication tag.
    public let ciphertext: Data
    /// Raw 64-byte P-256 signature over everything before it.
    public let signature: Data

    init(header: EnvelopeHeader, ciphertext: Data, signature: Data) {
        self.header = header
        self.ciphertext = ciphertext
        self.signature = signature
    }

    /// Parses an envelope without any keys. This only checks the layout, not the signature.
    public init(encoded data: Data) throws {
        guard data.count <= Self.maxByteCount else { throw EnvelopeError.tooLarge(bytes: data.count) }
        var reader = ByteReader(data)
        header = try EnvelopeHeader(reading: &reader)
        let length = Int(try reader.readUInt32())
        ciphertext = try reader.read(count: length)
        signature = try reader.read(count: 64)
        guard reader.isAtEnd else { throw EnvelopeError.malformed("extra bytes after signature") }
    }

    public var encoded: Data {
        signedBytes + signature
    }

    public var byteCount: Int {
        EnvelopeHeader.byteCount + 4 + ciphertext.count + signature.count
    }

    /// Header, ciphertext length and ciphertext: the part the signature covers.
    var signedBytes: Data {
        Self.signedBytes(header: header, ciphertext: ciphertext)
    }

    /// Whether `key` signed this envelope. Nothing else about it is checked.
    public func isSigned(by key: P256.Signing.PublicKey) -> Bool {
        guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
        return key.isValidSignature(signature, for: signedBytes)
    }

    /// SHA-256 of an encoded envelope. Names stored copies, and is what a delivery receipt signs.
    public static func digest(of encoded: Data) -> Data {
        Data(SHA256.hash(data: encoded))
    }

    static func signedBytes(header: EnvelopeHeader, ciphertext: Data) -> Data {
        var bytes = header.encoded()
        bytes.append(bigEndian: UInt32(ciphertext.count))
        bytes.append(ciphertext)
        return bytes
    }
}

public struct EnvelopeSealer: Sendable {
    public let datasetID: UUID
    public let key: DatasetKey
    public let signer: any EnvelopeSigner

    public init(datasetID: UUID, key: DatasetKey, signer: any EnvelopeSigner) {
        self.datasetID = datasetID
        self.key = key
        self.signer = signer
    }

    /// Encrypts and signs `plaintext` (an encoded `ChangeBatch`). Seal once and keep the result:
    /// a retry must resend the same bytes.
    public func seal(_ plaintext: Data, streamID: UUID, sequence: UInt64, batchID: UUID) throws -> SealedEnvelope {
        try seal(plaintext, streamID: streamID, sequence: sequence, batchID: batchID, nonce: ChaChaPoly.Nonce())
    }

    /// Same as `seal`, with a chosen nonce. Only for test vectors: reusing a nonce with the same key breaks encryption.
    func seal(_ plaintext: Data, streamID: UUID, sequence: UInt64, batchID: UUID, nonce: ChaChaPoly.Nonce) throws -> SealedEnvelope {
        let header = EnvelopeHeader(
            datasetID: datasetID,
            streamID: streamID,
            sequence: sequence,
            batchID: batchID,
            producerID: signer.deviceID,
            keyVersion: key.version,
            nonce: Data(nonce)
        )
        let box = try ChaChaPoly.seal(plaintext, using: key.key, nonce: nonce, authenticating: header.encoded())
        let ciphertext = box.ciphertext + box.tag
        let signature = try signer.signature(for: SealedEnvelope.signedBytes(header: header, ciphertext: ciphertext))
        let envelope = SealedEnvelope(header: header, ciphertext: ciphertext, signature: signature)
        let size = envelope.encoded.count
        guard size <= SealedEnvelope.maxByteCount else { throw EnvelopeError.tooLarge(bytes: size) }
        return envelope
    }
}

public struct EnvelopeOpener: Sendable {
    public var keyring: Keyring

    public init(keyring: Keyring) {
        self.keyring = keyring
    }

    public func open(_ data: Data) throws -> (header: EnvelopeHeader, plaintext: Data) {
        let envelope = try SealedEnvelope(encoded: data)
        return (envelope.header, try open(envelope))
    }

    /// Checks who sent the envelope without decrypting it: right dataset, a trusted producer, a valid signature.
    /// The Mac runs this before storing an envelope it receives directly.
    public func verify(_ envelope: SealedEnvelope) throws {
        let header = envelope.header
        guard header.datasetID == keyring.datasetID else { throw EnvelopeError.wrongDataset }

        guard let producerKey = keyring.trustedProducers[header.producerID] else {
            throw EnvelopeError.unknownProducer(header.producerID)
        }
        guard envelope.isSigned(by: producerKey) else { throw EnvelopeError.badSignature }
    }

    public func open(_ envelope: SealedEnvelope) throws -> Data {
        try verify(envelope)
        let header = envelope.header
        guard let key = keyring.datasetKeys[header.keyVersion] else {
            throw EnvelopeError.unknownKeyVersion(header.keyVersion)
        }
        guard envelope.ciphertext.count >= 16 else { throw EnvelopeError.malformed("ciphertext shorter than its tag") }
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: ChaChaPoly.Nonce(data: header.nonce),
                ciphertext: envelope.ciphertext.dropLast(16),
                tag: envelope.ciphertext.suffix(16)
            )
            return try ChaChaPoly.open(box, using: key.key, authenticating: header.encoded())
        } catch {
            throw EnvelopeError.decryptionFailed
        }
    }
}
