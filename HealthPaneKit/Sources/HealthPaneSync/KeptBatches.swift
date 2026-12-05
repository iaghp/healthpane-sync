import Foundation
import HealthPaneSecurity

/// A relay taking a batch isn't the device having it. The relay can lose it before the device collects: its retention
/// period runs out, it stops holding for a device that stayed away, it is wiped, or the device is pointed at another
/// relay. Without a copy, the iPhone could only send its whole history again, to
/// every device. With the copy kept, it sends the same sealed bytes again to the one device that lacks them
/// (`DeviceFanout.sendAgain`), and the others ignore a batch they already have.
/// One file per envelope, named like the outbox's so sorting by name is sequence order. Used from one sync at a time.
public struct KeptBatches: Sendable {
    /// About three months of ordinary days. Past it the oldest go, and a device that still lacks one of those is sent
    /// everything again, as before any were kept.
    public static let defaultByteLimit = 100_000_000

    private let directory: URL
    private let byteLimit: Int

    public init(directory: URL, byteLimit: Int = KeptBatches.defaultByteLimit) throws {
        self.directory = directory
        self.byteLimit = byteLimit
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func keep(_ envelope: SealedEnvelope) throws {
        let number = String(envelope.header.sequence)
        let name = String(repeating: "0", count: 20 - number.count) + number + "-" + envelope.header.streamID.uuidString + ".hpen"
        try envelope.encoded.write(to: directory.appendingPathComponent(name), options: .atomic)
        var files = try self.files()
        var total = files.reduce(0) { $0 + $1.bytes }
        while total > byteLimit, files.count > 1 {
            let oldest = files.removeFirst()
            try FileManager.default.removeItem(at: oldest.url)
            total -= oldest.bytes
        }
    }

    /// Drops every batch no device is still waiting for: each has said, in its signed report, that it has it.
    /// A batch of a stream other than the one `waiting` is about goes too: the iPhone started over since.
    public func release(keeping waiting: [LeftOnRelay]) throws {
        for file in try files() where !waiting.contains(where: { $0.stream == file.stream && $0.contains(file.sequence) }) {
            try FileManager.default.removeItem(at: file.url)
        }
    }

    /// The envelopes `left` names, in sequence order, to send to its device again. `nil` when any of them is no longer
    /// kept: sending the rest would leave a gap nobody knows about, so the caller falls back to sending everything.
    public func envelopes(for left: LeftOnRelay) throws -> [SealedEnvelope]? {
        let kept = try files().filter { $0.stream == left.stream }
        var envelopes: [SealedEnvelope] = []
        for run in left.runs {
            for sequence in run {
                guard let file = kept.first(where: { $0.sequence == sequence }) else { return nil }
                envelopes.append(try SealedEnvelope(encoded: Data(contentsOf: file.url)))
            }
        }
        return envelopes
    }

    public func byteCount() throws -> Int {
        try files().reduce(0) { $0 + $1.bytes }
    }

    private func files() throws -> [(url: URL, sequence: UInt64, stream: UUID, bytes: Int)] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "hpen" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                let name = url.deletingPathExtension().lastPathComponent
                guard let sequence = UInt64(name.prefix(20)), let stream = UUID(uuidString: String(name.dropFirst(21))) else { return nil }
                return (url, sequence, stream, try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
    }
}

extension LeftOnRelay {
    public func contains(_ sequence: UInt64) -> Bool {
        runs.contains { $0.contains(sequence) }
    }
}
