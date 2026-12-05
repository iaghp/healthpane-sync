import Foundation

/// Forces a one-time full re-read of a metric when an update begins syncing additional fields for it.
/// Prefixes stored HealthKit anchors with a revision tag so anchors from older revisions decode as
/// `nil`, triggering a full pass whose samples overwrite existing rows by UUID.
public enum AnchorRevision {
    /// Current revision per metric that requires re-reading. Unlisted metrics stay at revision 1 and store raw anchors.
    public static let current: [HealthMetric: UInt8] = [.workout: 2]

    /// Prefix marking a revision-tagged anchor (HealthKit anchors are keyed archives starting with "bplist").
    private static let prefix = Data("HPRev".utf8)

    public static func changes(for metric: HealthMetric, after anchor: Data?,
                               isolation: isolated (any Actor)? = #isolation,
                               read: (Data?) async throws -> SourceChanges) async throws -> SourceChanges {
        guard let revision = current[metric] else { return try await read(anchor) }
        var changes = try await read(unwrap(anchor, revision: revision))
        changes.anchor = changes.anchor.map { prefix + [revision] + $0 }
        return changes
    }

    private static func unwrap(_ anchor: Data?, revision: UInt8) -> Data? {
        guard let anchor, anchor.starts(with: prefix), anchor.count > prefix.count,
              anchor[anchor.startIndex + prefix.count] == revision else { return nil }
        return Data(anchor.dropFirst(prefix.count + 1))
    }
}
