import Foundation

/// The stream, number and time are in a small file (`state.json`); each metric's anchor is a file of its own
/// in `anchors/<stream>/`, next to it. Every batch reserves a number and then saves one anchor, so each
/// writes only what changed: a few hundred bytes, where one file holding every anchor (version 1) was
/// rewritten whole, about 110 KB with all of them, twice per batch.
/// Anchors are kept by stream, so a new stream (a fresh install, a new Mac) can never pick up anchors
/// an earlier one left behind and skip data. Every change is written to disk before it shows up in memory,
/// so a failed write never leaves the running app ahead of what a restart would see.
public actor SyncState {
    public enum LoadError: Error {
        /// The state file exists but can't be read. Starting over would resend all history
        /// under a new stream, so this is reported instead of silently reset.
        case unreadable(URL, underlying: any Error)
    }

    struct Header: Codable, Equatable {
        /// 2 since anchors moved to files of their own. `nil` in version 1 files.
        var version: Int?
        var streamID: UUID
        var lastSequence: UInt64
        /// The newest `createdAt` handed out. `nil` in files written before it was kept.
        var lastCreatedAt: Date?
        /// Every anchor, in version 1 files only. Converted to files on opening.
        var anchors: [String: Data]?
    }

    private let file: URL
    private let anchorFolder: URL
    private var header: Header
    /// Whether `state.json` holds `header`'s stream. A fresh state keeps its new stream only in memory
    /// until the first write, so the first anchor saved writes the header too.
    private var headerSaved: Bool
    private var anchors: [String: Data] = [:]

    public init(file: URL) throws {
        self.file = file
        headerSaved = FileManager.default.fileExists(atPath: file.path)
        if headerSaved {
            do {
                header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: file))
            } catch {
                throw LoadError.unreadable(file, underlying: error)
            }
        } else {
            header = Header(version: 2, streamID: UUID(), lastSequence: 0)
        }
        anchorFolder = Self.anchorFolder(next: file, stream: header.streamID)
        // Not with intermediate folders: when `file`'s own folder is missing, saving should fail, not create it.
        try? FileManager.default.createDirectory(at: anchorFolder.deletingLastPathComponent(), withIntermediateDirectories: false)
        try? FileManager.default.createDirectory(at: anchorFolder, withIntermediateDirectories: false)

        if let old = header.anchors {
            // Version 1: every anchor to a file of its own, then the state file without them. That last write
            // is the conversion's commit: a crash before it converts again from the same file, to the same result.
            for (name, anchor) in old {
                try anchor.write(to: anchorFolder.appendingPathComponent(name), options: .atomic)
            }
            header.version = 2
            header.anchors = nil
            try JSONEncoder().encode(header).write(to: file, options: .atomic)
            anchors = old
        } else {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: anchorFolder.path)) ?? [] {
                anchors[name] = try Data(contentsOf: anchorFolder.appendingPathComponent(name))
            }
        }
    }

    static func anchorFolder(next file: URL, stream: UUID) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("anchors").appendingPathComponent(stream.uuidString)
    }

    public var streamID: UUID { header.streamID }

    public var lastSequence: UInt64 { header.lastSequence }

    public func anchor(for metric: HealthMetric) -> Data? {
        anchors[metric.rawValue]
    }

    /// Saves a metric's anchor. Saving the one already there writes nothing, so a sweep of
    /// metrics that didn't change writes nothing either.
    public func save(_ anchor: Data, for metric: HealthMetric) throws {
        guard anchors[metric.rawValue] != anchor else { return }
        // A page with no changes saves its anchor without reserving a batch. Without the header on disk,
        // reopening would start a different stream and lose this anchor in the old stream's folder.
        if !headerSaved { try commit(header) }
        try anchor.write(to: anchorFolder.appendingPathComponent(metric.rawValue), options: .atomic)
        anchors[metric.rawValue] = anchor
    }

    /// Reserves the next batch number. It is saved before it is handed out, so a number
    /// is never reused, even across restarts. A crash can leave a gap; receivers allow gaps.
    public func nextSequence() throws -> UInt64 {
        try reserveBatch(at: Date()).sequence
    }

    /// The time is `now`, unless the clock has gone back since the last batch: then it repeats
    /// the last batch's time. Receivers order batches by creation time first, so this keeps
    /// a stream's batches in sequence order even when the clock moves backwards.
    public func reserveBatch(at now: Date) throws -> (sequence: UInt64, createdAt: Date) {
        var next = header
        next.lastSequence += 1
        let createdAt = max(now, header.lastCreatedAt ?? now)
        next.lastCreatedAt = createdAt
        try commit(next)
        return (next.lastSequence, createdAt)
    }

    private func commit(_ next: Header) throws {
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        header = next
        headerSaved = true
    }
}
