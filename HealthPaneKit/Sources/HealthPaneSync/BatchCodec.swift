import Foundation

/// Turns a `ChangeBatch` into bytes and back. The format is JSON, described in `docs/sync-format.md`.
public enum BatchCodec {
    public enum DecodingError: Error, Equatable {
        case unsupportedVersion(Int)
    }

    public static func encode(_ batch: ChangeBatch) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        // Leave keys unsorted: retries resend the stored sealed envelope, so deterministic key ordering is unnecessary.
        return try encoder.encode(batch)
    }

    public static func decode(_ data: Data) throws -> ChangeBatch {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        // Check the version first: a newer format may change the rest of the layout.
        let version = try decoder.decode(VersionOnly.self, from: data).version
        guard version <= ChangeBatch.currentVersion else {
            throw DecodingError.unsupportedVersion(version)
        }
        return try decoder.decode(ChangeBatch.self, from: data)
    }

    private struct VersionOnly: Decodable {
        var version: Int
    }
}
