import Foundation
import HealthPaneSecurity

/// The direct link writes into it, and the `Inbox` reads from it like any other transport,
/// so the Mac opens envelopes the same way whichever route they took. Once the inbox has applied
/// and committed envelopes, it discards them here: the database has their data, and keeping every
/// envelope took as much disk again as the database.
public actor EnvelopeFolder: SyncTransport {
    private let directory: URL
    /// Stored files by batch ID, so an exact resend is ignored while the first copy is still here.
    private var stored: [UUID: [URL]] = [:]
    private var lastNumber: UInt64
    private let pageSize: Int
    /// Holds the last arrival number discarded, so numbering carries on after the folder empties.
    private let discardedFile: URL

    /// The inbox holds one page in memory (up to 1 MB per envelope) and commits once per page, so the page size bounds peak memory.
    public init(directory: URL, pageSize: Int = 25) throws {
        self.directory = directory
        self.pageSize = pageSize
        discardedFile = directory.appendingPathComponent("discarded-through")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let names = try envelopeNames(in: directory)
        for name in names {
            if let id = Self.batchID(name) {
                stored[id, default: []].append(directory.appendingPathComponent(name))
            }
        }
        let discarded = (try? Data(contentsOf: discardedFile)).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
        lastNumber = max(names.last.flatMap(Self.number) ?? 0, discarded)
    }

    /// A different envelope under a batch ID already seen is stored too, as a new arrival:
    /// the inbox checks each copy, so a bad copy that arrived first can't block a good one.
    public func push(_ envelope: SealedEnvelope) throws {
        let bytes = envelope.encoded
        let id = envelope.header.batchID
        for file in stored[id] ?? [] where try Data(contentsOf: file) == bytes { return }
        let number = lastNumber + 1
        let padded = String(repeating: "0", count: 20 - String(number).count) + String(number)
        let file = directory.appendingPathComponent("\(padded)-\(id.uuidString).hpen")
        try bytes.write(to: file, options: .atomic)
        lastNumber = number
        stored[id, default: []].append(file)
    }

    /// The cursor is the arrival number of the last envelope returned.
    public func pull(after cursor: SyncCursor?) throws -> PullResult {
        let after = cursor.flatMap { UInt64(String(decoding: $0.token, as: UTF8.self)) } ?? 0
        let newer = try envelopeNames(in: directory).filter { (Self.number($0) ?? 0) > after }
        let page = newer.prefix(pageSize)
        let envelopes = try page.map { try Data(contentsOf: directory.appendingPathComponent($0)) }
        let last = page.last.flatMap(Self.number) ?? after
        return PullResult(envelopes: envelopes, cursor: SyncCursor(token: Data(String(last).utf8)), hasMore: newer.count > page.count)
    }

    /// The number is saved first: new arrivals must be numbered after the inbox's cursor even when the
    /// folder is empty and the app restarts. An exact resend of a discarded envelope is stored again
    /// and applied again, which the receiving rules make harmless.
    public func discard(through cursor: SyncCursor) async throws {
        guard let through = Self.number(String(decoding: cursor.token, as: UTF8.self)) else { return }
        try Data(String(through).utf8).write(to: discardedFile, options: .atomic)
        // New arrivals are numbered after what the inbox has read, even if the saved number was lost.
        lastNumber = max(lastNumber, through)
        for name in try envelopeNames(in: directory) {
            guard let number = Self.number(name), number <= through else { break }
            let file = directory.appendingPathComponent(name)
            try FileManager.default.removeItem(at: file)
            if let id = Self.batchID(name) {
                stored[id]?.removeAll { $0 == file }
                if stored[id]?.isEmpty == true { stored[id] = nil }
            }
        }
    }

    private static func number(_ name: String) -> UInt64? {
        UInt64(name.prefix(20))
    }

    private static func batchID(_ name: String) -> UUID? {
        UUID(uuidString: String(name.dropFirst(21).prefix(36)))
    }
}

/// Lists paths rather than URLs inside an explicit autorelease pool so bridged objects do not
/// accumulate across long async loops on Apple platforms.
func envelopeNames(in directory: URL) throws -> [String] {
    try emptyingAutoreleasePool {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".hpen") }.sorted()
    }
}

func emptyingAutoreleasePool<Result>(_ body: () throws -> Result) rethrows -> Result {
    #if canImport(ObjectiveC)
    try autoreleasepool(invoking: body)
    #else
    try body()
    #endif
}
