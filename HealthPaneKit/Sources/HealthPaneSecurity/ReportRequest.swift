#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// The iPhone's signed request for a device's Verify report (docs/direct-link.md). The report's header names the
/// dataset, so a device hands it only to an iPhone it is paired with.
public struct ReportRequest: Sendable, Equatable {
    static let magic = Data("HPRR".utf8)
    static let version: UInt8 = 1
    /// How long a request is good for. One recorded and sent again within it gets the same sealed report.
    public static let lifetime: TimeInterval = 5 * 60

    public let requesterID: UUID
    public let deviceID: UUID
    public let issuedAt: Date
    private(set) var signature: Data

    private var signedBytes: Data {
        var bytes = Self.magic
        bytes.append(Self.version)
        bytes.append(uuid: requesterID)
        bytes.append(uuid: deviceID)
        bytes.append(bigEndian: UInt64(max(0, issuedAt.timeIntervalSince1970)))
        return bytes
    }

    public var encoded: Data { signedBytes + signature }

    public init(asking deviceID: UUID, signer: any EnvelopeSigner, now: Date = Date()) throws {
        requesterID = signer.deviceID
        self.deviceID = deviceID
        // Whole seconds, as encoded, so what is signed is what is sent.
        issuedAt = Date(timeIntervalSince1970: TimeInterval(UInt64(max(0, now.timeIntervalSince1970))))
        signature = Data()
        signature = try signer.signature(for: signedBytes)
    }

    public init(encoded data: Data) throws {
        var reader = ByteReader(data)
        try reader.expect(Self.magic, version: Self.version)
        requesterID = try reader.readUUID()
        deviceID = try reader.readUUID()
        issuedAt = Date(timeIntervalSince1970: TimeInterval(try reader.readUInt64()))
        signature = try reader.read(count: 64)
        guard reader.isAtEnd else { throw EnvelopeError.malformed("extra bytes") }
    }

    public func isValid(askedOf deviceID: UUID, trusted: [UUID: P256.Signing.PublicKey], now: Date = Date()) -> Bool {
        guard self.deviceID == deviceID, abs(now.timeIntervalSince(issuedAt)) < Self.lifetime, let key = trusted[requesterID],
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature)
        else { return false }
        return key.isValidSignature(signature, for: signedBytes)
    }
}
