#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import SQLiteNIO

/// It stores envelopes as opaque bytes. It has no keys, so it can't read or change what's inside.
public struct RelayStore: Sendable {
    public enum Role: String, Codable, Sendable {
        case phone
        case mac
    }

    public struct Device: Sendable {
        public var id: String
        public var role: Role
    }

    public enum PushOutcome: Equatable, Sendable {
        case stored(position: Int64)
        case alreadyStored(position: Int64)
        case conflict
        /// The dataset already holds all the relay keeps for one. Nothing was dropped: the phone keeps the envelope
        /// and sends it again.
        case full
    }

    public struct PushToken: Equatable, Sendable {
        public var device: String
        public var token: String
        public var environment: PushEnvironment
    }

    public struct StoredEnvelope: Sendable {
        public var position: Int64
        public var data: Data
    }

    public enum PullOutcome: Sendable {
        case page(envelopes: [StoredEnvelope], next: Int64, hasMore: Bool)
        /// Envelopes after the cursor were deleted (expired, or pruned before this Mac was added), or the
        /// cursor is ahead of anything this relay has stored (it came from another relay, or this one was
        /// wiped). The reader can't catch up from here: it resumes after `resumeAfter` and asks the phone
        /// for a full resync to fill the gap.
        case historyUnavailable(resumeAfter: Int64)
    }

    public struct DatasetStatus: Codable, Equatable, Sendable {
        /// The highest position deleted so far. A cursor before this has missed something.
        public var floor: Int64
        public var latest: Int64
        public var resyncRequested: Bool
        /// The position every Mac of the dataset has applied up to: the lowest of their acknowledgments,
        /// 0 with no Mac. Unlike `floor`, it doesn't move when the retention period deletes something
        /// a Mac never collected, so it is what tells the phone its data has reached the Mac.
        public var acknowledged: Int64
    }

    let db: SQLiteConnection
    let retention: TimeInterval
    let absence: TimeInterval
    let maxDatasetBytes: Int
    let now: @Sendable () -> Date

    public static func open(path: String?, retention: TimeInterval, absence: TimeInterval = 14 * 86_400,
                            maxDatasetBytes: Int = RelayConfiguration.defaultMaxDatasetBytes,
                            now: @escaping @Sendable () -> Date = Date.init) async throws -> RelayStore {
        let db = try await SQLiteConnection.open(storage: path.map { .file(path: $0) } ?? .memory)
        let store = RelayStore(db: db, retention: retention, absence: absence, maxDatasetBytes: maxDatasetBytes, now: now)
        try await store.createTables()
        return store
    }

    public func close() async throws {
        try await db.close()
    }

    private func createTables() async throws {
        for statement in [
            "PRAGMA journal_mode = WAL",
            """
            CREATE TABLE IF NOT EXISTS devices (
                dataset TEXT NOT NULL,
                device TEXT NOT NULL,
                role TEXT NOT NULL,
                token_hash TEXT NOT NULL,
                served INTEGER NOT NULL DEFAULT 0, -- highest position the relay has sent this device
                acked INTEGER NOT NULL DEFAULT 0,  -- last position this Mac has applied; never above served
                PRIMARY KEY (dataset, device)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS envelopes (
                position INTEGER PRIMARY KEY AUTOINCREMENT,  -- arrival order; never reused
                dataset TEXT NOT NULL,
                batch TEXT NOT NULL,
                data BLOB NOT NULL,
                received_at INTEGER NOT NULL,
                UNIQUE (dataset, batch)
            )
            """,
            "CREATE INDEX IF NOT EXISTS envelopes_by_dataset ON envelopes (dataset, position)",
            "CREATE INDEX IF NOT EXISTS envelopes_by_age ON envelopes (received_at)",
            """
            CREATE TABLE IF NOT EXISTS datasets (
                dataset TEXT PRIMARY KEY,
                latest INTEGER NOT NULL DEFAULT 0,  -- highest position ever stored
                floor INTEGER NOT NULL DEFAULT 0,   -- highest position ever deleted: history before it is gone
                resync_requested INTEGER NOT NULL DEFAULT 0
            )
            """,
            // Triggers keep `latest` and `floor` in step with every insert and delete, whatever causes it.
            """
            CREATE TRIGGER IF NOT EXISTS envelope_stored AFTER INSERT ON envelopes BEGIN
                INSERT INTO datasets (dataset, latest) VALUES (new.dataset, new.position)
                ON CONFLICT (dataset) DO UPDATE SET latest = MAX(latest, excluded.latest);
            END
            """,
            """
            CREATE TRIGGER IF NOT EXISTS envelope_deleted AFTER DELETE ON envelopes BEGIN
                INSERT INTO datasets (dataset, floor) VALUES (old.dataset, old.position)
                ON CONFLICT (dataset) DO UPDATE SET floor = MAX(floor, excluded.floor);
            END
            """,
            // Tables added later get their own CREATE TABLE IF NOT EXISTS, so existing databases gain them.
            """
            CREATE TABLE IF NOT EXISTS push_tokens (
                dataset TEXT NOT NULL,
                device TEXT NOT NULL,
                token TEXT NOT NULL,        -- the phone's Apple push token, lowercase hex
                environment TEXT NOT NULL,  -- 'development' or 'production'
                PRIMARY KEY (dataset, device)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS wakes (
                dataset TEXT PRIMARY KEY,
                sent_at INTEGER NOT NULL  -- when a Mac last woke this dataset's phones
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS reports (
                dataset TEXT NOT NULL,
                device TEXT NOT NULL,   -- the Mac that left it
                data BLOB NOT NULL,     -- a sealed envelope the relay can't open
                PRIMARY KEY (dataset, device)
            )
            """,
        ] {
            _ = try await db.query(statement, [])
        }
        // When each device last made a request, for `pruneAcknowledged`. Added to a database from before it was kept,
        // where every device counts as seen now: none is taken for absent because of the update.
        if try await db.query("SELECT 1 FROM pragma_table_info('devices') WHERE name = 'seen_at'", []).isEmpty {
            _ = try await db.query("ALTER TABLE devices ADD COLUMN seen_at INTEGER NOT NULL DEFAULT 0", [])
            _ = try await db.query("UPDATE devices SET seen_at = ?", [.integer(.init(now().timeIntervalSince1970))])
        }
    }

    // MARK: Devices

    /// The device in `dataset` whose token has this hash, if any. Notes that it was seen, at most once a day.
    public func device(dataset: String, tokenHash: String) async throws -> Device? {
        let rows = try await db.query(
            "SELECT device, role FROM devices WHERE dataset = ? AND token_hash = ?",
            [.text(dataset), .text(tokenHash)]
        )
        guard let row = rows.first,
              let id = row.column("device")?.string,
              let role = row.column("role")?.string.flatMap(Role.init(rawValue:))
        else { return nil }
        let now = Int(now().timeIntervalSince1970)
        _ = try await db.query(
            "UPDATE devices SET seen_at = ? WHERE dataset = ? AND device = ? AND seen_at < ?",
            [.integer(now), .text(dataset), .text(id), .integer(now - 86_400)]
        )
        return Device(id: id, role: role)
    }

    /// Returns `false` if `sender` is no longer a registered Mac, checked inside the write statement itself.
    @discardableResult
    public func register(dataset: String, device: String, role: Role, tokenHash: String, by sender: String? = nil) async throws -> Bool {
        let added = try await db.query(
            """
            INSERT INTO devices (dataset, device, role, token_hash, seen_at)
            SELECT ?, ?, ?, ?, ?
            WHERE ? IS NULL OR EXISTS (SELECT 1 FROM devices WHERE dataset = ? AND token_hash = ? AND role = 'mac')
            ON CONFLICT (dataset, device) DO UPDATE SET role = excluded.role, token_hash = excluded.token_hash, seen_at = excluded.seen_at
            RETURNING device
            """,
            [.text(dataset), .text(device), .text(role.rawValue), .text(tokenHash), .integer(.init(now().timeIntervalSince1970)),
             sender.map { .text($0) } ?? .null, .text(dataset), sender.map { .text($0) } ?? .null]
        )
        return !added.isEmpty
    }

    /// Revokes a device, and forgets its push token. A removed Mac no longer holds back deleting envelopes.
    public func remove(dataset: String, device: String) async throws {
        _ = try await db.query("DELETE FROM devices WHERE dataset = ? AND device = ?", [.text(dataset), .text(device)])
        _ = try await db.query("DELETE FROM push_tokens WHERE dataset = ? AND device = ?", [.text(dataset), .text(device)])
        _ = try await db.query("DELETE FROM reports WHERE dataset = ? AND device = ?", [.text(dataset), .text(device)])
        try await pruneAcknowledged(dataset: dataset)
    }

    // MARK: Waking the phone

    /// Returns `false` if the phone is no longer registered, checked inside the write statement itself.
    public func setPushToken(dataset: String, device: String, token: String, environment: PushEnvironment) async throws -> Bool {
        let saved = try await db.query(
            """
            INSERT INTO push_tokens (dataset, device, token, environment)
            SELECT ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM devices WHERE dataset = ? AND device = ? AND role = 'phone')
            ON CONFLICT (dataset, device) DO UPDATE SET token = excluded.token, environment = excluded.environment
            RETURNING device
            """,
            [.text(dataset), .text(device), .text(token), .text(environment.rawValue), .text(dataset), .text(device)]
        )
        return !saved.isEmpty
    }

    public func pushTokens(dataset: String) async throws -> [PushToken] {
        let rows = try await db.query(
            """
            SELECT p.device, p.token, p.environment FROM push_tokens p
            JOIN devices d ON d.dataset = p.dataset AND d.device = p.device AND d.role = 'phone'
            WHERE p.dataset = ?
            """,
            [.text(dataset)]
        )
        return rows.compactMap { row in
            guard let device = row.column("device")?.string,
                  let token = row.column("token")?.string,
                  let environment = row.column("environment")?.string.flatMap(PushEnvironment.init(rawValue:))
            else { return nil }
            return PushToken(device: device, token: token, environment: environment)
        }
    }

    /// Forgets a push token Apple says is dead. Only that token: the phone may have sent a new one meanwhile.
    public func removePushToken(_ pushToken: PushToken, dataset: String) async throws {
        _ = try await db.query(
            "DELETE FROM push_tokens WHERE dataset = ? AND device = ? AND token = ?",
            [.text(dataset), .text(pushToken.device), .text(pushToken.token)]
        )
    }

    public func claimWake(dataset: String, interval: TimeInterval) async throws -> Int? {
        let now = Int(now().timeIntervalSince1970)
        let claimed = try await db.query(
            """
            INSERT INTO wakes (dataset, sent_at) VALUES (?, ?)
            ON CONFLICT (dataset) DO UPDATE SET sent_at = excluded.sent_at WHERE sent_at <= ?
            RETURNING sent_at
            """,
            [.text(dataset), .integer(now), .integer(now - Int(interval))]
        )
        return claimed.isEmpty ? nil : now
    }

    /// So a wake Apple refused doesn't start the cooldown. Matches `claimedAt`, so a newer claim is left alone.
    public func releaseWake(dataset: String, claimedAt: Int) async throws {
        _ = try await db.query("DELETE FROM wakes WHERE dataset = ? AND sent_at = ?", [.text(dataset), .integer(claimedAt)])
    }

    // MARK: Envelopes

    /// How many bytes at the end of an envelope are its signature: the rest is what the signature covers.
    static let signatureBytes = 64

    public func push(dataset: String, batch: String, data: Data) async throws -> PushOutcome {
        try await deleteExpired()
        // Prune envelopes held only by Macs past the absence threshold, since active Macs may not send new acks.
        try await pruneAcknowledged(dataset: dataset)
        return try await store(dataset: dataset, key: batch, data: data)
    }

    private func store(dataset: String, key: String, data: Data) async throws -> PushOutcome {
        let existing = try await db.query(
            "SELECT position, data FROM envelopes WHERE dataset = ? AND batch = ?",
            [.text(dataset), .text(key)]
        )
        if let row = existing.first, let position = row.column("position")?.integer, let stored = row.column("data")?.blob {
            let stored = Data(stored.readableBytesView)
            if stored == data { return .alreadyStored(position: Int64(position)) }
            // The same batch under another signature. The relay has no key to tell which copy the iPhone signed, and
            // whoever uploads first would otherwise keep the iPhone's own copy out. So both are kept: a Mac skips the
            // one that doesn't verify, and applying a batch twice changes nothing.
            guard key.count == 36, stored.dropLast(Self.signatureBytes) == data.dropLast(Self.signatureBytes) else { return .conflict }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return try await store(dataset: dataset, key: "\(key):\(digest)", data: data)
        }
        // Refused, not dropped: the phone keeps a refused envelope and sends it again, so a full relay loses nothing.
        // Summed on every upload, from the rows' lengths alone. A running total is the next step if a dataset holds very many.
        let held = try await db.query(
            "SELECT COALESCE(SUM(length(data)), 0) AS held FROM envelopes WHERE dataset = ?", [.text(dataset)]
        ).first?.column("held")?.integer ?? 0
        guard held + data.count <= maxDatasetBytes else { return .full }
        let inserted = try await db.query(
            """
            INSERT INTO envelopes (dataset, batch, data, received_at) VALUES (?, ?, ?, ?)
            ON CONFLICT (dataset, batch) DO NOTHING
            RETURNING position
            """,
            [.text(dataset), .text(key), .blob(ByteBuffer(bytes: data)), .integer(.init(now().timeIntervalSince1970))]
        )
        if let position = inserted.first?.column("position")?.integer {
            return .stored(position: Int64(position))
        }
        // Stored by another request between the two queries: answer for what is there now.
        return try await store(dataset: dataset, key: key, data: data)
    }

    /// Stops at `limit` envelopes or about `byteBudget` bytes, but always returns at least one if there is one.
    public func pull(dataset: String, device: String, after position: Int64, limit: Int, byteBudget: Int = 8_000_000) async throws
        -> PullOutcome
    {
        let (page, hasMore) = try await envelopes(dataset: dataset, after: position, limit: limit, byteBudget: byteBudget)
        // Checked after reading the page: if nothing after `position` had been deleted by now,
        // the page read before it is complete.
        let status = try await status(dataset: dataset)
        guard position >= status.floor, position <= status.latest else {
            return .historyUnavailable(resumeAfter: status.floor)
        }
        let next = page.last?.position ?? position
        // Only up to what was sent: asking from a later position sends nothing, and must not let this Mac
        // acknowledge, and so delete, what it was never given.
        if let last = page.last?.position {
            _ = try await db.query(
                "UPDATE devices SET served = MAX(served, ?) WHERE dataset = ? AND device = ?",
                [.integer(.init(last)), .text(dataset), .text(device)]
            )
        }
        return .page(envelopes: page, next: next, hasMore: hasMore)
    }

    func envelopes(dataset: String, after position: Int64, limit: Int, byteBudget: Int) async throws
        -> (envelopes: [StoredEnvelope], hasMore: Bool)
    {
        // First pick the page from sizes alone (SQLite reads a blob's length without loading it),
        // so a backlog of large envelopes never loads more than one page into memory.
        let sizes = try await db.query(
            "SELECT position, length(data) AS size FROM envelopes WHERE dataset = ? AND position > ? ORDER BY position LIMIT ?",
            [.text(dataset), .integer(.init(position)), .integer(.init(limit + 1))]
        )
        var last: Int64?
        var count = 0
        var bytes = 0
        var hasMore = false
        for row in sizes {
            guard let rowPosition = row.column("position")?.integer, let size = row.column("size")?.integer else { continue }
            guard count < limit, count == 0 || bytes + Int(size) <= byteBudget else {
                hasMore = true
                break
            }
            last = Int64(rowPosition)
            count += 1
            bytes += Int(size)
        }
        guard let last else { return ([], false) }

        let rows = try await db.query(
            "SELECT position, data FROM envelopes WHERE dataset = ? AND position > ? AND position <= ? ORDER BY position",
            [.text(dataset), .integer(.init(position)), .integer(.init(last))]
        )
        let page = rows.compactMap { row -> StoredEnvelope? in
            guard let position = row.column("position")?.integer, let buffer = row.column("data")?.blob else { return nil }
            return StoredEnvelope(position: Int64(position), data: Data(buffer.readableBytesView))
        }
        return (page, hasMore)
    }

    /// Returns `false`, changing nothing, if `position` is beyond what the relay has sent this Mac.
    public func acknowledge(dataset: String, device: String, position: Int64) async throws -> Bool {
        let updated = try await db.query(
            "UPDATE devices SET acked = MAX(acked, ?) WHERE dataset = ? AND device = ? AND served >= ? RETURNING acked",
            [.integer(.init(position)), .text(dataset), .text(device), .integer(.init(position))]
        )
        guard !updated.isEmpty else { return false }
        try await pruneAcknowledged(dataset: dataset)
        return true
    }

    // MARK: Dataset history

    public func status(dataset: String) async throws -> DatasetStatus {
        let acknowledged = try await db.query(
            "SELECT COALESCE(MIN(acked), 0) AS acknowledged FROM devices WHERE dataset = ? AND role = 'mac'",
            [.text(dataset)]
        ).first.flatMap { $0.column("acknowledged")?.integer }.map(Int64.init) ?? 0
        let rows = try await db.query(
            "SELECT latest, floor, resync_requested FROM datasets WHERE dataset = ?",
            [.text(dataset)]
        )
        guard let row = rows.first else {
            return DatasetStatus(floor: 0, latest: 0, resyncRequested: false, acknowledged: acknowledged)
        }
        return DatasetStatus(
            floor: Int64(row.column("floor")?.integer ?? 0),
            latest: Int64(row.column("latest")?.integer ?? 0),
            resyncRequested: row.column("resync_requested")?.integer == 1,
            acknowledged: acknowledged
        )
    }

    public func setResyncRequested(dataset: String, _ requested: Bool) async throws {
        _ = try await db.query(
            """
            INSERT INTO datasets (dataset, resync_requested) VALUES (?, ?)
            ON CONFLICT (dataset) DO UPDATE SET resync_requested = excluded.resync_requested
            """,
            [.text(dataset), .integer(requested ? 1 : 0)]
        )
    }

    // MARK: Verify reports

    public func setReport(dataset: String, device: String, data: Data) async throws {
        _ = try await db.query(
            """
            INSERT INTO reports (dataset, device, data) VALUES (?, ?, ?)
            ON CONFLICT (dataset, device) DO UPDATE SET data = excluded.data
            """,
            [.text(dataset), .text(device), .blob(ByteBuffer(bytes: data))]
        )
    }

    public func report(dataset: String, device: String) async throws -> Data? {
        let rows = try await db.query("SELECT data FROM reports WHERE dataset = ? AND device = ?", [.text(dataset), .text(device)])
        return rows.first?.column("data")?.blob.map { Data($0.readableBytesView) }
    }

    /// Deletes envelopes acknowledged by every recently active Mac. Macs unseen for longer than `absence` stop
    /// holding back pruning so abandoned devices cannot pin envelopes until retention expires; if an absent Mac
    /// returns, it receives 410 Gone and recovers via resync (docs/relay.md). When no Mac has been seen within
    /// `absence`, `MIN(acked)` is NULL and nothing is pruned, so a single offline Mac keeps its backlog.
    private func pruneAcknowledged(dataset: String) async throws {
        _ = try await db.query(
            """
            DELETE FROM envelopes WHERE dataset = ?
            AND position <= (SELECT MIN(acked) FROM devices WHERE dataset = ? AND role = 'mac' AND seen_at >= ?)
            """,
            [.text(dataset), .text(dataset), .integer(.init(now().timeIntervalSince1970 - absence))]
        )
    }

    // MARK: Clean-up

    /// Runs whenever something new is stored, so the relay needs no background job.
    public func deleteExpired() async throws {
        let now = now().timeIntervalSince1970
        _ = try await db.query("DELETE FROM envelopes WHERE received_at < ?", [.integer(.init(now - retention))])
    }
}
