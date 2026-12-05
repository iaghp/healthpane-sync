import Foundation

/// This address only specifies where to connect; peer identity is verified by the Mac's signing
/// key from the pairing code.
public struct DirectAddress: Equatable, Sendable {
    /// Default listening port so saved addresses remain valid across restarts.
    public static let defaultPort: UInt16 = 47474

    public let host: String
    public let port: UInt16

    public init?(host: String, port: UInt16 = DirectAddress.defaultPort) {
        let allowed = host.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                || byte == 0x2E || byte == 0x2D || byte == 0x3A
        }
        guard !host.isEmpty, host.utf8.count <= 253, allowed, port != 0 else { return nil }
        if host.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        }
        self.host = host
        self.port = port
    }

    public var endpoint: String {
        host.contains(":") ? "tcp://[\(host)]:\(port)" : "tcp://\(host):\(port)"
    }

    public init?(endpoint: String) {
        guard endpoint.hasPrefix("tcp://") else { return nil }
        let rest = endpoint.dropFirst("tcp://".count)
        let host: Substring, port: Substring
        if rest.hasPrefix("[") {
            guard let close = rest.range(of: "]:") else { return nil }
            host = rest[rest.index(after: rest.startIndex)..<close.lowerBound]
            port = rest[close.upperBound...]
        } else {
            guard let colon = rest.lastIndex(of: ":") else { return nil }
            host = rest[..<colon]
            port = rest[rest.index(after: colon)...]
            // Unbracketed IPv6 addresses are ambiguous with the trailing port.
            guard !host.contains(":") else { return nil }
        }
        guard port.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let number = UInt16(port) else { return nil }
        self.init(host: String(host), port: number)
    }
}

extension PairingInvitation {
    public var directAddress: DirectAddress? {
        endpoints.lazy.compactMap(DirectAddress.init(endpoint:)).first
    }
}
