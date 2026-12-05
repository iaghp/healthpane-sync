import Foundation
import HealthPaneSecurity

extension EnvelopeSealer {
    /// Encodes and seals a batch. The header repeats the batch's stream, sequence and ID,
    /// so a relay can order envelopes without opening them.
    public func seal(_ batch: ChangeBatch) throws -> SealedEnvelope {
        try seal(BatchCodec.encode(batch), streamID: batch.streamID, sequence: batch.sequence, batchID: batch.id)
    }
}

public enum ReceiveError: Error, Equatable {
    case envelope(EnvelopeError)
    case unsupportedBatchVersion(Int)
    case unreadableBatch
    /// The batch's stream, sequence or ID differ from the header it was sealed under.
    case headerMismatch
    case rosterNotSaved

    /// `true` when the envelope may open later without changing it: after an app update,
    /// or once this Mac learns about a new device or key. Those envelopes are kept and retried.
    var mayResolveLater: Bool {
        switch self {
        case .envelope(.unsupportedVersion), .envelope(.unknownProducer), .envelope(.unknownKeyVersion),
             .unsupportedBatchVersion, .rosterNotSaved:
            true
        default:
            false
        }
    }
}

extension EnvelopeOpener {
    func openBatch(_ envelope: SealedEnvelope) throws(ReceiveError) -> ChangeBatch {
        let plaintext: Data
        do {
            plaintext = try open(envelope)
        } catch let error as EnvelopeError {
            throw .envelope(error)
        } catch {
            throw .unreadableBatch
        }

        let batch: ChangeBatch
        do {
            batch = try BatchCodec.decode(plaintext)
        } catch BatchCodec.DecodingError.unsupportedVersion(let version) {
            throw .unsupportedBatchVersion(version)
        } catch {
            throw .unreadableBatch
        }

        let header = envelope.header
        guard batch.id == header.batchID, batch.streamID == header.streamID, batch.sequence == header.sequence else {
            throw .headerMismatch
        }
        return batch
    }
}
