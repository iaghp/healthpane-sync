import Foundation
import HealthPaneSecurity

/// Each envelope is one file holding exactly the bytes that will be sent, so a retry resends the
/// same envelope. File names start with the batch's sequence number, so sorting by name gives
/// the order they must be sent in.
public actor Outbox {
    private let directory: URL

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func enqueue(_ envelope: SealedEnvelope) throws {
        try envelope.encoded.write(to: fileURL(for: envelope), options: .atomic)
    }

    /// The next envelope to send, without reading the rest of the queue. With `envelope`, the next one after it, for a
    /// flush that leaves an envelope queued for a device that didn't get it and carries on to the others.
    public func oldest(after envelope: SealedEnvelope? = nil) throws -> SealedEnvelope? {
        let names = try envelopeNames(in: directory)
        guard let envelope else { return try names.first.map(read) }
        let last = fileURL(for: envelope).lastPathComponent
        return try names.first { $0 > last }.map(read)
    }

    public func pending() throws -> [SealedEnvelope] {
        try envelopeNames(in: directory).map(read)
    }

    /// The sequence numbers waiting, in sending order, from the file names alone.
    public func sequences() throws -> [UInt64] {
        try envelopeNames(in: directory).compactMap { UInt64($0.prefix(20)) }
    }

    public func count() throws -> Int {
        try envelopeNames(in: directory).count
    }

    public func remove(_ envelope: SealedEnvelope) throws {
        let file = fileURL(for: envelope)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    private func read(_ name: String) throws -> SealedEnvelope {
        try SealedEnvelope(encoded: Data(contentsOf: directory.appendingPathComponent(name)))
    }

    private func fileURL(for envelope: SealedEnvelope) -> URL {
        let number = String(envelope.header.sequence)
        let padded = String(repeating: "0", count: 20 - number.count) + number
        return directory.appendingPathComponent("\(padded)-\(envelope.header.batchID.uuidString).hpen")
    }
}
