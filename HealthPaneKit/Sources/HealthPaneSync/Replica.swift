import Foundation

/// Batches can arrive in any order and any number of times; the result is the same.
/// For each sample it remembers which batch last touched it (deletions included), and
/// ignores anything older. The Mac's database follows the same rules.
public struct Replica: Sendable, Equatable, Codable {
    /// Where a batch sits in the overall history, as one total order every receiver agrees on:
    /// creation time first, then stream ID, then sequence. See "Version order" in `docs/sync-format.md`.
    /// The order only uses the batch itself, so any delivery order ends in the same state.
    /// The iPhone never lets creation time go backwards within a stream, so inside one stream
    /// this is the same as sequence order.
    struct Version: Sendable, Hashable, Codable, Comparable {
        /// `createdAt` in whole milliseconds, the precision it travels in.
        var createdAtMilliseconds: Int64
        var streamID: UUID
        var sequence: UInt64

        init(_ batch: ChangeBatch) {
            createdAtMilliseconds = Int64((batch.createdAt.timeIntervalSince1970 * 1000).rounded())
            streamID = batch.streamID
            sequence = batch.sequence
        }

        static func < (a: Version, b: Version) -> Bool {
            (a.createdAtMilliseconds, a.streamID.uuidString, a.sequence)
                < (b.createdAtMilliseconds, b.streamID.uuidString, b.sequence)
        }
    }

    public private(set) var samples: [UUID: HealthSample] = [:]
    private var lastTouched: [UUID: Version] = [:]

    public init() {}

    /// Applies a batch's upserts and deletions. A repair's manifest changes nothing: it only tells the Mac what Health
    /// holds, and never removes a sample (docs/verify.md).
    public mutating func apply(_ batch: ChangeBatch) {
        let version = Version(batch)
        for sample in batch.upserts where touch(sample.id, at: version) {
            samples[sample.id] = sample
        }
        for id in batch.deletions where touch(id, at: version) {
            samples[id] = nil
        }
    }

    private mutating func touch(_ id: UUID, at version: Version) -> Bool {
        if let current = lastTouched[id], version <= current { return false }
        lastTouched[id] = version
        return true
    }
}

public actor ReplicaFile: BatchStore {
    private let file: URL
    public private(set) var replica: Replica
    private var unsaved = false

    public init(file: URL) throws {
        self.file = file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: file.path) {
            replica = try JSONDecoder().decode(Replica.self, from: Data(contentsOf: file))
        } else {
            replica = Replica()
        }
    }

    public func apply(_ batch: ChangeBatch) {
        replica.apply(batch)
        unsaved = true
    }

    // `async` on purpose: a synchronous `commit()` would let a direct call pick
    // BatchStore's no-op default instead of this one.
    public func commit() async throws {
        guard unsaved else { return }
        try JSONEncoder().encode(replica).write(to: file, options: .atomic)
        unsaved = false
    }
}
