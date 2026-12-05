import Foundation
import HealthPaneSecurity

/// `apply` must follow the receiving rules in `docs/sync-format.md`, so applying a batch
/// twice or out of order is harmless.
public protocol BatchStore: Sendable {
    func apply(_ batch: ChangeBatch) async throws
    /// Makes everything applied so far durable. The inbox calls it before saving its cursor.
    func commit() async throws
}

extension BatchStore {
    public func commit() async throws {}
}

/// The cursor only moves forward after a page is applied and committed, so an interrupted receive just runs
/// again. Then the transport may discard that page (the Mac's `EnvelopeFolder` deletes it).
/// An envelope that can't be applied doesn't block the ones after it:
/// - If it may open later (sent by a newer app, or by a device or key this Mac doesn't know yet),
///   it is **held** on disk and retried on every receive.
/// - If it holds samples of a metric this version doesn't know, the known samples are applied and
///   the envelope is kept as **waiting for an update**. It is applied again on the first receive
///   after each launch, so a newer HealthPane picks up the rest.
/// - Otherwise (tampered, damaged or for another dataset) it is **rejected**: reported, and kept
///   in a quarantine folder so the Mac can show it rather than silently drop it.
public actor Inbox {
    public struct Rejection: Sendable, Equatable {
        /// `nil` when the envelope was too damaged to read its header.
        public var batchID: UUID?
        public var reason: ReceiveError
    }

    public struct ReceiveResult: Sendable, Equatable {
        public var applied = 0
        public var held = 0
        public var rejected: [Rejection] = []
        public var pulled = 0
        public var bytes = 0
        public var upserts = 0
        public var deletions = 0
        public var sequences: [UUID: SequenceRuns] = [:]
        public var checks = 0
        public var manifests = 0
    }

    private let transport: any SyncTransport
    private var opener: EnvelopeOpener
    private let store: any BatchStore
    private let cursorFile: URL
    private let heldDirectory: URL
    private let waitingDirectory: URL
    private let rejectedDirectory: URL
    private var isReceiving = false
    private var pullAgain = false
    private var retriedWaiting = false
    private let onRoster: (@Sendable (Roster) async throws -> Keyring?)?
    /// A roster gave the keyring something new during this receive, so held envelopes may open now.
    private var keyringChanged = false

    /// `onRoster` returns the keyring with any new keys it held, which the rest of this receive opens with, or `nil`
    /// when nothing changed.
    public init(transport: any SyncTransport, keyring: Keyring, store: any BatchStore, directory: URL,
                onRoster: (@Sendable (Roster) async throws -> Keyring?)? = nil) throws {
        self.onRoster = onRoster
        self.transport = transport
        self.opener = EnvelopeOpener(keyring: keyring)
        self.store = store
        self.cursorFile = directory.appendingPathComponent("cursor.json")
        self.heldDirectory = directory.appendingPathComponent("held")
        self.waitingDirectory = directory.appendingPathComponent("waiting-for-update")
        self.rejectedDirectory = directory.appendingPathComponent("rejected")
        for folder in [heldDirectory, waitingDirectory, rejectedDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    public func update(_ keyring: Keyring) {
        opener.keyring = keyring
    }

    /// Throws if the transport or the store fails. Pages applied before the failure stay applied.
    /// Overlapping calls return at once with an empty result, and the running receive pulls once more
    /// before it returns: what they were called for may have arrived after its last pull.
    public func receive() async throws -> ReceiveResult {
        guard !isReceiving else {
            pullAgain = true
            return ReceiveResult()
        }
        isReceiving = true
        defer { isReceiving = false }

        var result = ReceiveResult()
        try await retry(heldDirectory, into: &result)
        if retriedWaiting {
            result.held += try envelopeFiles(in: waitingDirectory).count
        } else {
            try await retry(waitingDirectory, into: &result)
            retriedWaiting = true
        }

        var cursor = try loadCursor()
        while true {
            pullAgain = false
            let page = try await transport.pull(after: cursor)
            result.pulled += page.envelopes.count
            result.bytes += page.envelopes.reduce(0) { $0 + $1.count }
            for envelope in page.envelopes {
                try await handle(envelope, into: &result, keptIn: nil)
            }
            try await store.commit()
            cursor = page.cursor
            try save(cursor)
            if let cursor {
                // Only cleanup: what isn't deleted now is deleted after the next page, since it goes up to the cursor.
                try? await transport.discard(through: cursor)
            }
            if !page.hasMore && !pullAgain { break }
        }
        // A key from a roster opens envelopes held for it now, not only at the next receive.
        if keyringChanged {
            keyringChanged = false
            let heldBefore = try envelopeFiles(in: heldDirectory).count
            var again = ReceiveResult()
            try await retry(heldDirectory, into: &again)
            // Those already counted as held this receive and now opened are no longer held.
            result.held -= heldBefore - (try envelopeFiles(in: heldDirectory).count)
            result.applied += again.applied
            result.upserts += again.upserts
            result.deletions += again.deletions
            result.rejected += again.rejected
            for (stream, runs) in again.sequences {
                for run in runs.runs { for sequence in run { result.sequences[stream, default: SequenceRuns()].insert(sequence) } }
            }
        }
        return result
    }

    /// A receive that isn't left to one already running: waits for that pass to end, then runs its own, so everything
    /// that had arrived by the time this returns is applied, or it throws. `receive()` returns at once, with nothing
    /// applied yet, when a pass is running. A device about to hand its history to another (docs/devices.md, seeding)
    /// needs the first: what is applied after the copy starts can land behind the pages already sent.
    public func receiveWhenFree() async throws -> ReceiveResult {
        while isReceiving { try await Task.sleep(for: .milliseconds(50)) }
        return try await receive()
    }

    private func retry(_ directory: URL, into result: inout ReceiveResult) async throws {
        for file in try envelopeFiles(in: directory) {
            let outcome = try await handle(Data(contentsOf: file), into: &result, keptIn: directory)
            if folder(for: outcome) != directory {
                try await store.commit()
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private enum Outcome {
        case applied, held, waitingForUpdate, rejected
    }

    private func folder(for outcome: Outcome) -> URL? {
        switch outcome {
        case .applied: nil
        case .held: heldDirectory
        case .waitingForUpdate: waitingDirectory
        case .rejected: rejectedDirectory
        }
    }

    @discardableResult
    private func handle(_ bytes: Data, into result: inout ReceiveResult, keptIn: URL?) async throws -> Outcome {
        var batchID: UUID?
        let outcome: Outcome
        do {
            let envelope: SealedEnvelope
            do {
                envelope = try SealedEnvelope(encoded: bytes)
            } catch let error as EnvelopeError {
                throw ReceiveError.envelope(error)
            } catch {
                throw ReceiveError.envelope(.malformed("\(error)"))
            }
            batchID = envelope.header.batchID
            var batch = try opener.openBatch(envelope)
            // Ignore synthetic demo samples in production batches (Mac demo mode writes directly to its database).
            batch.upserts.removeAll { HealthSample.isDemo(source: $0.source) }
            // Verify compares, and repairs, against one iPhone's Health. With two iPhones sharing the dataset, one's
            // summaries would miss the other's samples and its manifest would list them as ones Health doesn't have,
            // so then Verify's parts of a batch are ignored.
            if opener.keyring.trustedProducers.count != 1 {
                batch.summaries = nil
                batch.manifest = nil
            }
            if let roster = batch.roster, let onRoster {
                do {
                    if let keyring = try await onRoster(roster) {
                        opener.keyring = keyring
                        keyringChanged = true
                    }
                } catch {
                    // Saving it failed (the Keychain): hold the batch to try again, rather than apply it and lose the keys.
                    throw ReceiveError.rosterNotSaved
                }
            }
            try await store.apply(batch)
            result.checks += batch.summaries?.count ?? 0
            result.manifests += batch.manifest == nil ? 0 : 1
            result.applied += 1
            result.upserts += batch.upserts.count
            result.deletions += batch.deletions.count
            result.sequences[batch.streamID, default: SequenceRuns()].insert(batch.sequence)
            outcome = batch.unsupportedSampleCount > 0 ? .waitingForUpdate : .applied
        } catch let error as ReceiveError where error.mayResolveLater {
            outcome = .held
        } catch let error as ReceiveError {
            result.rejected.append(Rejection(batchID: batchID, reason: error))
            outcome = .rejected
        }
        if let directory = folder(for: outcome) {
            if outcome != .rejected { result.held += 1 }
            if directory != keptIn {
                try bytes.write(to: file(for: bytes, in: directory), options: .atomic)
            }
        }
        return outcome
    }

    public func quarantined() throws -> [SealedEnvelope] {
        try envelopeFiles(in: rejectedDirectory).compactMap { try? SealedEnvelope(encoded: Data(contentsOf: $0)) }
    }

    private func envelopeFiles(in directory: URL) throws -> [URL] {
        try envelopeNames(in: directory).map(directory.appendingPathComponent)
    }

    /// Kept envelopes are named by their digest, so two different copies of one batch don't overwrite each other.
    private func file(for bytes: Data, in directory: URL) -> URL {
        let name = SealedEnvelope.digest(of: bytes).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(name).hpen")
    }

    /// Tells the transport how far this inbox has read, before anything new arrives: a transport that numbers
    /// what it receives (the Mac's `EnvelopeFolder`) then numbers new arrivals after the saved cursor even if
    /// its own record of that was lost, and drops copies already applied. Without it, a new envelope could take
    /// a number the inbox had passed, and be skipped and deleted unapplied.
    public func alignTransport() async throws {
        guard let cursor = try loadCursor() else { return }
        try await transport.discard(through: cursor)
    }

    private func loadCursor() throws -> SyncCursor? {
        guard FileManager.default.fileExists(atPath: cursorFile.path) else { return nil }
        return try JSONDecoder().decode(SyncCursor?.self, from: Data(contentsOf: cursorFile))
    }

    private func save(_ cursor: SyncCursor?) throws {
        try JSONEncoder().encode(cursor).write(to: cursorFile, options: .atomic)
    }
}

public actor ReplicaStore: BatchStore {
    public private(set) var replica = Replica()

    public init() {}

    public func apply(_ batch: ChangeBatch) {
        replica.apply(batch)
    }
}
