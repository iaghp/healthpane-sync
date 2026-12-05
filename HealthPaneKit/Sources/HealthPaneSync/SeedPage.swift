#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import HealthPaneSecurity

/// Samples and tombstones are grouped by their last-writing batch version (`createdAt`, stream,
/// sequence) so the receiver applies them with the same conflict-resolution rules as live batches.
public struct SeedPage: Codable, Sendable, Equatable {
    public var seed = 1
    public var after: UUID?
    public var next: UUID?
    /// How many samples and tombstones the sending device held, on the first page only (0 after it), for progress.
    public var total: Int
    /// Digest of the `SeedRequest` this page answers (`SeedRequest.digest`), preventing replay of
    /// stale or mismatched pages (such as a terminal page from an earlier transfer).
    public var answers = Data()
    public var batches: [ChangeBatch]

    public init(after: UUID?, next: UUID?, total: Int, batches: [ChangeBatch]) {
        self.after = after
        self.next = next
        self.total = total
        self.batches = batches
    }

    public var count: Int { batches.reduce(0) { $0 + $1.upserts.count + $1.deletions.count } }

    public var encoded: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            return try encoder.encode(self)
        }
    }

    /// Seals this page in response to `request`, using the sender's device ID as the stream ID.
    public func sealed(with sealer: EnvelopeSealer, answering request: SeedRequest, at now: Date = Date()) throws -> SealedEnvelope {
        var page = self
        page.answers = request.digest
        return try sealer.seal(page.encoded, streamID: sealer.signer.deviceID,
                               sequence: UInt64(max(0, now.timeIntervalSince1970 * 1_000)), batchID: UUID())
    }

    /// Opens a page, only if it is sealed with one of `keyring`'s keys and signed by `peerID` with `peerKey`, the key the
    /// iPhone's roster gives for it: a keyring that trusts only that device, so no batch from the iPhone reads as a seed.
    /// And only if it answers `request`, the one just sent.
    public init(opening bytes: Data, from peerID: UUID, peerKey: P256.Signing.PublicKey, keyring: Keyring,
                answering request: SeedRequest) throws {
        let only = Keyring(datasetID: keyring.datasetID, datasetKeys: Array(keyring.datasetKeys.values), trustedProducers: [peerID: peerKey])
        let plaintext = try EnvelopeOpener(keyring: only).open(SealedEnvelope(encoded: bytes))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        struct Format: Decodable { var seed: Int }
        let format = try decoder.decode(Format.self, from: plaintext).seed
        guard format == 1 else { throw ReceiveError.unsupportedBatchVersion(format) }
        self = try decoder.decode(SeedPage.self, from: plaintext)
        guard answers == request.digest else { throw ReceiveError.envelope(.malformed("not the page that was asked for")) }
    }
}
