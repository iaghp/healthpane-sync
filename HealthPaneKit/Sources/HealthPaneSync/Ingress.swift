import Foundation
import HealthPaneSecurity

/// It checks who sent an envelope before storing it, so nothing unauthenticated is stored
/// or acknowledged. Then it answers with a signed `DeliveryReceipt` for those exact bytes.
/// Decrypting and applying happen later, in the `Inbox`.
public struct EnvelopeIngress: Sendable {
    let folder: EnvelopeFolder
    let mac: any EnvelopeSigner

    public init(folder: EnvelopeFolder, mac: any EnvelopeSigner) {
        self.folder = folder
        self.mac = mac
    }

    /// What anything that isn't a paired iPhone is told, whatever was wrong with what it sent.
    public static let refusal = "This Mac didn't accept that"

    /// Until an envelope checks out as a paired iPhone's, the sender could be anything that can reach this Mac, so
    /// it is told only that the envelope was refused, never which check failed. Once it does, a failure to store it
    /// is the iPhone's to know.
    public func accept(_ bytes: Data, keyring: Keyring) async -> WireMessage {
        let envelope: SealedEnvelope
        do {
            envelope = try SealedEnvelope(encoded: bytes)
            try EnvelopeOpener(keyring: keyring).verify(envelope)
        } catch {
            return .failed(Self.refusal)
        }
        do {
            try await folder.push(envelope)
            return .accepted(receipt: try DeliveryReceipt.sign(envelope.encoded, as: mac))
        } catch {
            return .failed("\(error)")
        }
    }
}
