#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Keys are versioned so they can be rotated (for example after removing a Mac)
/// while older envelopes still open.
public struct DatasetKey: Sendable {
    public let version: UInt32
    let key: SymmetricKey

    public init(version: UInt32, rawRepresentation: Data) throws {
        guard rawRepresentation.count == 32 else { throw EnvelopeError.malformed("dataset key must be 32 bytes") }
        self.version = version
        self.key = SymmetricKey(data: rawRepresentation)
    }

    public static func generate(version: UInt32) -> DatasetKey {
        DatasetKey(version: version, key: SymmetricKey(size: .bits256))
    }

    private init(version: UInt32, key: SymmetricKey) {
        self.version = version
        self.key = key
    }

    /// The raw key bytes, for saving to the Keychain. Never log or send these.
    public var rawRepresentation: Data {
        key.withUnsafeBytes { Data($0) }
    }
}

/// Pre-shared key derived from the one-use secret in a device's pairing code.
/// The agreement key is a P-256 key, which a large enough quantum computer could break from the public key in the code.
/// This secret is 32 random bytes that never travel, so a sealed key recorded on the network or a relay today stays
/// closed then. See docs/security.md.
public struct DeliverySecret: Sendable {
    /// Opaque identifier so a receiver can match incoming grants against its saved pairing codes.
    public let id: Data
    let key: SymmetricKey

    init(codeSecret: Data, deviceID: UUID) {
        var device = Data()
        device.append(uuid: deviceID)
        func derive(_ label: String, bytes: Int) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: codeSecret), info: Data(label.utf8) + device,
                                   outputByteCount: bytes)
        }
        key = derive("HealthPane key delivery v1", bytes: 32)
        id = derive("HealthPane key delivery id v1", bytes: 16).withUnsafeBytes { Data($0) }
    }

    init(id: Data, key: SymmetricKey) {
        self.id = id
        self.key = key
    }

    /// The ID and the key, for saving to the Keychain. Never log or send these.
    public var rawRepresentation: Data {
        id + key.withUnsafeBytes { Data($0) }
    }

    public init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == 48 else { throw EnvelopeError.malformed("delivery secret must be 48 bytes") }
        self.init(id: rawRepresentation.prefix(16), key: SymmetricKey(data: rawRepresentation.suffix(32)))
    }
}

/// A protocol so the apps can use a Secure Enclave key, while tests and the relay use `SoftwareSigner`.
public protocol EnvelopeSigner: Sendable {
    var deviceID: UUID { get }
    var publicKey: P256.Signing.PublicKey { get }
    /// A 64-byte raw P-256 ECDSA signature over `data`.
    func signature(for data: Data) throws -> Data
}

public struct SoftwareSigner: EnvelopeSigner {
    public let deviceID: UUID
    private let privateKey: P256.Signing.PrivateKey

    public init(deviceID: UUID, privateKey: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) {
        self.deviceID = deviceID
        self.privateKey = privateKey
    }

    public init(deviceID: UUID, rawRepresentation: Data) throws {
        self.init(deviceID: deviceID, privateKey: try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation))
    }

    public var publicKey: P256.Signing.PublicKey { privateKey.publicKey }

    /// The private key's bytes, for saving to the Keychain. Never log or send these.
    public var rawRepresentation: Data { privateKey.rawRepresentation }

    public func signature(for data: Data) throws -> Data {
        try privateKey.signature(for: data).rawRepresentation
    }
}

public struct Keyring: Sendable {
    public var datasetID: UUID
    public var datasetKeys: [UInt32: DatasetKey]
    public var trustedProducers: [UUID: P256.Signing.PublicKey]
    /// From accepted pairing codes, to open later key grants. Empty for a device paired before these existed.
    public internal(set) var deliverySecrets: [DeliverySecret] = []

    public init(datasetID: UUID, datasetKeys: [DatasetKey], trustedProducers: [UUID: P256.Signing.PublicKey]) {
        self.datasetID = datasetID
        self.datasetKeys = Dictionary(uniqueKeysWithValues: datasetKeys.map { ($0.version, $0) })
        self.trustedProducers = trustedProducers
    }
}

extension Keyring {
    private struct Stored: Codable {
        var datasetID: UUID
        var datasetKeys: [UInt32: Data]
        var trustedProducers: [UUID: Data]
        /// Keyed by the secret ID in Base64. Absent in keyrings saved before these existed.
        var deliverySecrets: [String: Data]?
    }

    /// The keyring as bytes, for saving to the Keychain. Contains secret keys: never log or send it.
    public var encoded: Data {
        let stored = Stored(
            datasetID: datasetID,
            datasetKeys: datasetKeys.mapValues(\.rawRepresentation),
            trustedProducers: trustedProducers.mapValues(\.x963Representation),
            deliverySecrets: Dictionary(deliverySecrets.map { ($0.id.base64EncodedString(), $0.key.withUnsafeBytes { Data($0) }) }) { $1 }
        )
        // Encoding plain dictionaries of fixed-size values can't fail.
        return try! JSONEncoder().encode(stored)
    }

    public init(encoded data: Data) throws {
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        self.init(
            datasetID: stored.datasetID,
            datasetKeys: try stored.datasetKeys.map { try DatasetKey(version: $0.key, rawRepresentation: $0.value) },
            trustedProducers: try stored.trustedProducers.mapValues { try P256.Signing.PublicKey(x963Representation: $0) }
        )
        deliverySecrets = try (stored.deliverySecrets ?? [:]).map { id, key in
            guard let id = Data(base64Encoded: id), id.count == 16, key.count == 32 else {
                throw EnvelopeError.malformed("delivery secret")
            }
            return DeliverySecret(id: id, key: SymmetricKey(data: key))
        }
    }
}
