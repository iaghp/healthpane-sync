#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A receiving device's hybrid post-quantum key (X-Wing: ML-KEM-768 + X25519). See docs/security.md.
/// Kept as raw bytes: CryptoKit has X-Wing only from iOS 26 and macOS 26, swift-crypto on Linux always.
public struct KEMKey: Sendable {
    public enum Failure: Error, Equatable {
        case unavailable
        case malformed
    }

    static let publicKeyBytes = 1216
    static let ciphertextBytes = 1120

    public static var isAvailable: Bool {
        if #available(iOS 26, macOS 26, *) { true } else { false }
    }

    /// Private key seed for Keychain storage. Never log or transmit.
    public let rawRepresentation: Data
    /// 1,216-byte public key. Pairing codes carry its SHA-256 hash instead.
    public let publicKey: Data

    public static func generate() throws -> KEMKey {
        guard #available(iOS 26, macOS 26, *) else { throw Failure.unavailable }
        return try KEMKey(rawRepresentation: XWingMLKEM768X25519.PrivateKey.generate().seedRepresentation)
    }

    public init(rawRepresentation: Data) throws {
        guard #available(iOS 26, macOS 26, *) else { throw Failure.unavailable }
        publicKey = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: rawRepresentation, publicKey: nil).publicKey.rawRepresentation
        self.rawRepresentation = rawRepresentation
    }

    public static func hash(of publicKey: Data) -> Data {
        Data(SHA256.hash(data: publicKey))
    }

    static func encapsulate(to publicKey: Data) throws -> (secret: SymmetricKey, ciphertext: Data) {
        guard #available(iOS 26, macOS 26, *) else { throw Failure.unavailable }
        guard publicKey.count == publicKeyBytes else { throw Failure.malformed }
        let result = try XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey).encapsulate()
        return (result.sharedSecret, result.encapsulated)
    }

    func decapsulate(_ ciphertext: Data) throws -> SymmetricKey {
        guard #available(iOS 26, macOS 26, *) else { throw Failure.unavailable }
        // Checked here, not left to the library: a ciphertext of another length must never reach the decapsulation.
        guard ciphertext.count == Self.ciphertextBytes else { throw Failure.malformed }
        return try XWingMLKEM768X25519.PrivateKey(seedRepresentation: rawRepresentation, publicKey: nil).decapsulate(ciphertext)
    }
}

extension DeliverySecret {
    /// This secret mixed with the one a device's ML-KEM key agreed on, under the same ID. Someone would need both to
    /// make it: the pairing code's secret, and a break of ML-KEM and X25519 together.
    func mixed(with kemSecret: SymmetricKey, ciphertext: Data) -> DeliverySecret {
        let both = kemSecret.withUnsafeBytes { Data($0) } + key.withUnsafeBytes { Data($0) }
        let info = Data("HealthPane key delivery with ML-KEM v1".utf8) + id + ciphertext
        let mixed = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: both), info: info, outputByteCount: 32)
        return DeliverySecret(id: id, key: mixed)
    }
}
