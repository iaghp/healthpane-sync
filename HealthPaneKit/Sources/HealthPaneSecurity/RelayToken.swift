#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Secrets and names used with a self-hosted relay. See docs/relay.md.
/// A relay token only lets a device use the relay. It can't open envelopes: that takes the dataset key,
/// which the relay never sees.
public enum RelayToken {
    public static func generate() -> String {
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        return bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Where an iPhone keeps its token for `relay` in the Keychain: one entry per relay. A relay sees the token on
    /// every request, so it must never be handed one that works on another relay; and saving a new relay's token
    /// leaves the current pairing's alone, whatever happens before the new pairing is saved.
    public static func keychainAccount(for relay: URL) -> String {
        "relay.token." + relay.absoluteString
    }

    /// SHA-256 of the token, as 64 lowercase hex characters. The relay stores and compares only this,
    /// and a device registering another one sends only this, so a token never leaves its own device
    /// except to authenticate.
    public static func hash(_ token: String) -> String {
        hex(SHA256.hash(data: Data(token.utf8)))
    }

    /// Whether a relay may be used at `url`: over `https`, or over `http` only on this device or the local network
    /// (`localhost`, a `.local` name, or a loopback, private or link-local IPv4 address), which is for trying a
    /// relay out. Anywhere else the setup token and the devices' tokens would cross the network unprotected.
    public static func allows(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if url.scheme == "https" { return true }
        guard url.scheme == "http" else { return false }
        if host == "localhost" || host == "::1" || host == "[::1]" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, let a = parts[0], let b = parts[1], parts[2] != nil, parts[3] != nil else { return false }
        return a == 127 || a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
