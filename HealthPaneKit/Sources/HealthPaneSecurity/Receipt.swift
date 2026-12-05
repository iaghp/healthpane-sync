#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// The Mac's signed proof that it stored one exact envelope. See docs/direct-link.md.
/// The iPhone only deletes its queued copy once a receipt checks out against the Mac signing key
/// it scanned when pairing. Anything else on the network that answers can't make one, so it can't
/// trick the iPhone into dropping data the Mac never got.
public enum DeliveryReceipt {
    static let context = Data("HealthPane receipt v1".utf8)

    /// What the Mac signs: a fixed label, the Mac's ID, and the digest of the envelope's bytes.
    static func signedBytes(macID: UUID, envelope: Data) -> Data {
        var bytes = context
        bytes.append(uuid: macID)
        bytes.append(SealedEnvelope.digest(of: envelope))
        return bytes
    }

    public static func sign(_ envelope: Data, as mac: any EnvelopeSigner) throws -> Data {
        try mac.signature(for: signedBytes(macID: mac.deviceID, envelope: envelope))
    }

    public static func isValid(_ receipt: Data, for envelope: Data, macID: UUID, macKey: P256.Signing.PublicKey) -> Bool {
        guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: receipt) else { return false }
        return macKey.isValidSignature(signature, for: signedBytes(macID: macID, envelope: envelope))
    }
}
