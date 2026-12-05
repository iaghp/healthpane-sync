import Foundation
import HealthPaneSecurity

public enum RelayPolling {
    /// Exponential backoff from 1 minute up to 15 minutes across consecutive empty or failed checks.
    /// Launch, foreground activation, and wake events bypass this backoff and poll immediately.
    public static func wait(afterEmptyChecks empty: Int) -> Duration {
        .seconds(min(60 << min(max(empty, 0), 4), 900))
    }
}

/// Like `EnvelopeIngress`, it stores only envelopes signed by a device in the keyring. Once a page
/// is stored and its cursor saved, it acknowledges the page, so the relay can delete it.
public actor RelayInbound {
    public struct Result: Sendable, Equatable {
        public var stored = 0
        /// Envelopes that weren't signed by a device in the keyring, or didn't parse. They're dropped.
        /// (The relay checks each upload parses with its own version first, so a newer format only
        /// gets here once the relay is updated, and should only be used once the Macs are too.)
        public var skipped = 0
        /// The relay had deleted part of the history this Mac hadn't collected, so this Mac asked
        /// the phone to send everything again. The new copy arrives over the next syncs.
        public var resyncRequested = false

        public init(stored: Int = 0, skipped: Int = 0, resyncRequested: Bool = false) {
            self.stored = stored
            self.skipped = skipped
            self.resyncRequested = resyncRequested
        }
    }

    private let relay: RelayTransport
    private let folder: EnvelopeFolder
    private let cursorFile: URL
    private var isFetching = false

    public init(relay: RelayTransport, folder: EnvelopeFolder, cursorFile: URL) {
        self.relay = relay
        self.folder = folder
        self.cursorFile = cursorFile
    }

    /// Deletes `cursorFile` when the configured relay URL changes or is removed so a cursor from one
    /// relay (including legacy cursor files without a saved URL) is never sent to another relay.
    public static func relayChanged(from earlier: URL?, to relay: URL?, cursorFile: URL) throws {
        guard earlier != relay, FileManager.default.fileExists(atPath: cursorFile.path) else { return }
        try FileManager.default.removeItem(at: cursorFile)
    }

    /// Collects everything waiting on the relay. Overlapping calls return at once with an empty
    /// result, since the running one covers them.
    public func fetch(keyring: Keyring) async throws -> Result {
        guard !isFetching else { return Result() }
        isFetching = true
        defer { isFetching = false }

        let opener = EnvelopeOpener(keyring: keyring)
        var result = Result()
        var cursor = try loadCursor()
        while true {
            let page: PullResult
            do {
                page = try await relay.pull(after: cursor)
            } catch RelayTransport.Failure.historyUnavailable(let resumeAfter) where !result.resyncRequested {
                // Take what the relay still has, and ask the phone for the rest. See docs/relay.md.
                // A second 410 in one fetch would mean the relay is misbehaving, so that one is thrown.
                try await relay.requestResync()
                result.resyncRequested = true
                cursor = resumeAfter
                try save(cursor)
                continue
            }
            for bytes in page.envelopes {
                do {
                    let envelope = try SealedEnvelope(encoded: bytes)
                    try opener.verify(envelope)
                    try await folder.push(envelope)
                    result.stored += 1
                } catch is EnvelopeError {
                    result.skipped += 1
                }
            }
            cursor = page.cursor
            try save(cursor)
            if let cursor, !page.envelopes.isEmpty {
                try await relay.acknowledge(cursor)
            }
            if !page.hasMore { return result }
        }
    }

    /// For a device added beside others, which copies the history before it from one of them (docs/devices.md): starts
    /// collecting at the relay's `floor`, not the beginning, when nothing was collected yet. What is below `floor` every
    /// earlier device had acknowledged, so the seed has it, and asking the iPhone for it would only send it all again.
    public func startAtFloor() async throws {
        guard try loadCursor() == nil else { return }
        try save(RelayTransport.cursor(try await relay.status().floor))
    }

    private struct SavedCursor: Codable {
        var token: Data
        /// Absent in a file saved before this was kept: read as the current relay, so nothing is collected again from the start.
        var relay: String?
    }

    /// Reusing a cursor from a different relay can point ahead of the new relay's history and trigger
    /// a spurious full-history resync.
    private func loadCursor() throws -> SyncCursor? {
        guard FileManager.default.fileExists(atPath: cursorFile.path) else { return nil }
        let saved = try JSONDecoder().decode(SavedCursor.self, from: Data(contentsOf: cursorFile))
        guard saved.relay == nil || saved.relay == relay.baseURL.absoluteString else { return nil }
        return SyncCursor(token: saved.token)
    }

    private func save(_ cursor: SyncCursor?) throws {
        guard let cursor else { return }
        try JSONEncoder().encode(SavedCursor(token: cursor.token, relay: relay.baseURL.absoluteString))
            .write(to: cursorFile, options: .atomic)
    }
}
