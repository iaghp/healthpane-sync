import Foundation
@testable import HealthPaneSecurity

/// `code` as a device from before version 4 would have shown it: without the ML-KEM key's hash and the signature at
/// the end, and for version 1 without the name and kind either.
func olderCode(_ code: PairingInvitation, version: UInt8) throws -> PairingInvitation {
    var encoded = code.encoded
    encoded[4] = version
    encoded.removeLast(2 + (code.kemKeyHash?.count ?? 0) + 64)
    if version == 1 { encoded.removeLast(2 + code.name.utf8.count + 1) }
    return try PairingInvitation(encoded: encoded)
}
