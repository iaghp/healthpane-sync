#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Signed request from a newly paired receiver asking a peer for a page of sealed history
/// (docs/devices.md, docs/direct-link.md).
/// Authenticated against the requester's signing key in the roster so unauthenticated peers
/// cannot dump history.
public struct SeedRequest: Sendable, Equatable {
    static let magic = Data("HPSQ".utf8)
    static let version: UInt8 = 1
    /// Validity window for replay protection.
    public static let lifetime: TimeInterval = 5 * 60

    public let requesterID: UUID
    public let peerID: UUID
    public let datasetID: UUID
    /// Where the page starts: the `next` of the page before, or `nil` for the first.
    public let after: UUID?
    public let issuedAt: Date
    private(set) var signature: Data

    fileprivate var signedBytes: Data {
        var bytes = Self.magic
        bytes.append(Self.version)
        bytes.append(uuid: requesterID)
        bytes.append(uuid: peerID)
        bytes.append(uuid: datasetID)
        // All zero bytes for the first page.
        bytes.append(uuid: after ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
        bytes.append(bigEndian: UInt64(max(0, issuedAt.timeIntervalSince1970)))
        return bytes
    }

    public var encoded: Data { signedBytes + signature }

    /// SHA-256 digest echoed in `SeedPage.answers` to bind responses to this request.
    public var digest: Data { Data(SHA256.hash(data: encoded)) }

    public init(asking peerID: UUID, datasetID: UUID, after: UUID?, signer: any EnvelopeSigner, now: Date = Date()) throws {
        requesterID = signer.deviceID
        self.peerID = peerID
        self.datasetID = datasetID
        self.after = after
        // Whole seconds, as encoded, so what is signed is what is sent.
        issuedAt = Date(timeIntervalSince1970: TimeInterval(UInt64(max(0, now.timeIntervalSince1970))))
        signature = Data()
        signature = try signer.signature(for: signedBytes)
    }

    public init(encoded data: Data) throws {
        var reader = ByteReader(data)
        try reader.expect(Self.magic, version: Self.version)
        requesterID = try reader.readUUID()
        peerID = try reader.readUUID()
        datasetID = try reader.readUUID()
        let start = try reader.readUUID()
        after = start == UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) ? nil : start
        issuedAt = Date(timeIntervalSince1970: TimeInterval(try reader.readUInt64()))
        signature = try reader.read(count: 64)
        guard reader.isAtEnd else { throw EnvelopeError.malformed("extra bytes") }
    }

    public func isValid(for peerID: UUID, datasetID: UUID, requesterKey: P256.Signing.PublicKey, now: Date = Date()) -> Bool {
        guard self.peerID == peerID, self.datasetID == datasetID, abs(now.timeIntervalSince(issuedAt)) < Self.lifetime,
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature)
        else { return false }
        return requesterKey.isValidSignature(signature, for: signedBytes)
    }

    /// Checked again before sealing, in case the roster changed.
    public func isAllowed(by roster: Roster, askedOf peerID: UUID, datasetID: UUID, now: Date = Date()) -> Bool {
        guard requesterID != peerID, !roster.removed.contains(requesterID),
              let device = roster.devices.first(where: { $0.id == requesterID }),
              let key = try? P256.Signing.PublicKey(compressedRepresentation: device.signingKey)
        else { return false }
        return isValid(for: peerID, datasetID: datasetID, requesterKey: key, now: now)
    }
}

/// The seed requests answered while they were still good, so one recorded and sent again is answered once.
public struct SeedRequestLog: Sendable {
    private var answered: [Data: Date] = [:]

    public init() {}

    public mutating func isFirst(_ request: SeedRequest, now: Date = Date()) -> Bool {
        answered = answered.filter { abs(now.timeIntervalSince($0.value)) < SeedRequest.lifetime }
        // By what was signed, not the signature: an ECDSA signature has a second form that is as valid, and a
        // recorded request sent again in that form would otherwise count as new.
        return answered.updateValue(request.issuedAt, forKey: Data(SHA256.hash(data: request.signedBytes))) == nil
    }
}
