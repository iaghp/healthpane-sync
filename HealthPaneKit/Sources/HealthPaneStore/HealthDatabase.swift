import Foundation
import HealthPaneSync

/// It is the `BatchStore` the `Inbox` applies batches to, and follows the receiving rules in
/// `docs/sync-format.md` (see `Replica` for the reference version): for each sample it keeps the
/// version of the batch that last touched it, deletions included, and ignores anything older.
/// Changes from `apply` become durable on `commit`. The inbox commits after every page,
/// before it saves its cursor, so a crash can only lose batches the inbox will pull again.
/// Queries always see everything applied, committed or not.
public actor HealthDatabase: BatchStore {
    public enum OpenError: Error, Equatable {
        /// The file was written by a newer version of HealthPane. Opening it here could damage it.
        case newerSchema(Int)
    }

    /// Bumped whenever tables or stored value semantics change:
    /// - v2: adds `samples.workout`
    /// - v3: renames to `details` and stores category values as raw HealthKit enum values
    /// - v4: interns metric/source names and batch versions into `names` and `batches`
    /// - v5: adds `verifications` (docs/verify.md)
    /// - v6: adds `manifests`, `manifest_ids`, and `checks`
    /// - v7: removes demo-source samples
    /// - v8: stores phone hashes and `extras` on `verifications`, plus `removed_samples`
    static let schemaVersion = 8

    public static let removalKept: TimeInterval = 30 * 86_400

    let connection: SQLiteConnection
    /// The schema the file had before opening it upgraded it. `nil` for a new file or one already current.
    public nonisolated let upgradedFrom: Int?
    /// The `names` table, both ways. It holds a few hundred metric and source names, so it is kept in memory.
    private var nameIDs: [String: Int64] = [:]
    private var namesByID: [Int64: String] = [:]

    public init(file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try self.init(path: file.path)
    }

    public static func inMemory() throws -> HealthDatabase {
        try HealthDatabase(path: ":memory:")
    }

    private init(path: String) throws {
        connection = try SQLiteConnection(path: path)
        // The inbox deletes envelopes immediately after commit, so force full durability
        // (including fullfsync on Apple platforms) to survive power loss. Commits are batched per page.
        try connection.execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = FULL;
            PRAGMA fullfsync = ON;
            PRAGMA cache_size = -32000;
            """)
        var version = 0
        try connection.statement("PRAGMA user_version").forEachRow { version = $0.int(0) }
        if version > Self.schemaVersion { throw OpenError.newerSchema(version) }
        upgradedFrom = version == 0 || version == Self.schemaVersion ? nil : version
        if version == 0 {
            try connection.execute("""
                BEGIN; \(Self.tables) \(Self.verificationsTable) \(Self.repairTables) \(Self.removalTables)
                PRAGMA user_version = \(Self.schemaVersion); COMMIT;
                """)
        } else {
            if version < 2 { try Self.addWorkouts(in: connection) }
            if version < 3 { try Self.useCatalogueValues(in: connection) }
            if version < 4 { try Self.storeNamesOnce(in: connection) }
            if version < 5 { try Self.addVerifications(in: connection) }
            if version < 6 { try Self.addRepairTables(in: connection) }
            if version < 7 { try Self.removeDemoSamples(in: connection) }
            if version < 8 { try Self.addRemovals(in: connection) }
        }
        (nameIDs, namesByID) = try Self.names(in: connection)
        try Self.purgeRemoved(in: connection, at: Date())
    }

    /// Core schema tables (v4+): samples are clustered by `(metric, start, id)` for fast range queries.
    /// `versions` tracks the latest batch version per sample ID (null `metric`/`start` marks a tombstone).
    /// Repeated metric/source strings and batch versions are interned in `names` and `batches`.
    private static let tables = """
        CREATE TABLE names (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
        CREATE TABLE batches (
            id INTEGER PRIMARY KEY,
            created INTEGER NOT NULL,
            stream BLOB NOT NULL,
            sequence INTEGER NOT NULL,
            UNIQUE (created, stream, sequence)
        );
        CREATE TABLE samples (
            metric INTEGER NOT NULL,
            start REAL NOT NULL,
            id BLOB NOT NULL,
            end REAL NOT NULL,
            value REAL NOT NULL,
            source INTEGER,
            details TEXT,
            PRIMARY KEY (metric, start, id)
        ) WITHOUT ROWID;
        CREATE TABLE versions (
            id BLOB PRIMARY KEY,
            batch INTEGER NOT NULL,
            metric INTEGER,
            start REAL
        ) WITHOUT ROWID;
        """

    private static let verificationsTable = """
        CREATE TABLE verifications (
            metric TEXT NOT NULL,
            start INTEGER NOT NULL,
            end INTEGER NOT NULL,
            batch INTEGER NOT NULL,
            checked REAL NOT NULL,
            phone_count INTEGER NOT NULL,
            mac_count INTEGER NOT NULL,
            matched INTEGER NOT NULL,
            misses INTEGER NOT NULL,
            PRIMARY KEY (metric, start, end)
        ) WITHOUT ROWID;
        """

    /// `manifests` and `manifest_ids` keep every repair manifest applied: its metric (as a stored number), its range in
    /// whole milliseconds, its batch and the IDs it listed. A manifest stays the authority on its range, so an older
    /// upsert of a sample it left out, arriving after it (from the relay, say, when the manifest came straight over
    /// Wi-Fi), is still not shown. `checks` holds the batches whose summaries were compared, which the report lists
    /// so the iPhone knows exactly which of its checks are answered.
    private static let repairTables = """
        CREATE TABLE manifests (
            batch INTEGER PRIMARY KEY,
            metric INTEGER NOT NULL,
            start INTEGER NOT NULL,
            end INTEGER NOT NULL
        );
        CREATE INDEX manifests_by_range ON manifests (metric, start);
        CREATE TABLE manifest_ids (
            batch INTEGER NOT NULL,
            id BLOB NOT NULL,
            PRIMARY KEY (batch, id)
        ) WITHOUT ROWID;
        CREATE TABLE checks (batch INTEGER PRIMARY KEY);
        """

    /// Schema v8 additions: stores the iPhone's checksum/fingerprint per verification row so results can
    /// be recomputed locally after manifests, removals, or restores; `extras` counts Mac-only samples when
    /// they are the sole difference.
    /// `removed_samples` archives user-removed samples (docs/verify.md) along with their original batch
    /// version and removal period until `removalKept` elapses.
    private static let removalTables = """
        ALTER TABLE verifications ADD COLUMN phone_checksum INTEGER;
        ALTER TABLE verifications ADD COLUMN phone_fingerprint INTEGER;
        ALTER TABLE verifications ADD COLUMN extras INTEGER NOT NULL DEFAULT 0;
        CREATE TABLE removed_samples (
            id BLOB PRIMARY KEY,
            metric INTEGER NOT NULL,
            start REAL NOT NULL,
            end REAL NOT NULL,
            value REAL NOT NULL,
            source INTEGER,
            details TEXT,
            batch INTEGER NOT NULL,
            period_start INTEGER NOT NULL,
            period_end INTEGER NOT NULL,
            removed REAL NOT NULL,
            reason TEXT NOT NULL
        ) WITHOUT ROWID;
        """

    /// Version 1 → 2: workouts keep their details as JSON (`Workout`) in a new column.
    private static func addWorkouts(in connection: SQLiteConnection) throws {
        try connection.execute("""
            BEGIN;
            ALTER TABLE samples ADD COLUMN workout TEXT;
            PRAGMA user_version = 2;
            COMMIT;
            """)
    }

    /// Version 2 -> 3: renames `workout` to `details` and converts legacy `appleStandHour` and
    /// `mindfulSession` values to raw HealthKit category values.
    private static func useCatalogueValues(in connection: SQLiteConnection) throws {
        try connection.execute("""
            BEGIN;
            ALTER TABLE samples RENAME COLUMN workout TO details;
            UPDATE samples SET value = 1 - value WHERE metric = 'appleStandHour';
            UPDATE samples SET value = 0 WHERE metric = 'mindfulSession';
            PRAGMA user_version = 3;
            COMMIT;
            """)
    }

    /// Version 3 -> 4: interns repeated metric/source names (such as `com.apple.health.11111111-…`) into
    /// `names`, moves batch versions (millisecond precision) into `batches`, and stores `(metric, start)`
    /// in `versions` to replace the secondary ID index. Copies tables in key order, drops the old ones,
    /// and compacts the file.
    private static func storeNamesOnce(in connection: SQLiteConnection) throws {
        try connection.execute("""
            BEGIN;
            ALTER TABLE samples RENAME TO old_samples;
            ALTER TABLE versions RENAME TO old_versions;
            \(tables)
            INSERT INTO names (name) SELECT DISTINCT metric FROM old_samples;
            INSERT OR IGNORE INTO names (name) SELECT DISTINCT source FROM old_samples WHERE source IS NOT NULL;
            INSERT INTO batches (created, stream, sequence)
                SELECT DISTINCT CAST(round(created * 1000) AS INTEGER), stream, sequence FROM old_versions;
            INSERT INTO samples
                SELECT metric.id, old.start, old.id, old.end, old.value, source.id, old.details
                FROM old_samples AS old
                JOIN names AS metric ON metric.name = old.metric
                LEFT JOIN names AS source ON source.name = old.source
                ORDER BY metric.id, old.start, old.id;
            INSERT INTO versions
                SELECT old.id, batches.id, metric.id, sample.start
                FROM old_versions AS old
                JOIN batches ON batches.created = CAST(round(old.created * 1000) AS INTEGER)
                    AND batches.stream = old.stream AND batches.sequence = old.sequence
                LEFT JOIN old_samples AS sample ON sample.id = old.id
                LEFT JOIN names AS metric ON metric.name = sample.metric
                ORDER BY old.id;
            DROP TABLE old_samples;
            DROP TABLE old_versions;
            PRAGMA user_version = 4;
            COMMIT;
            """)
        // Compacting needs as much free disk again as the new tables. If it can't, the file is upgraded and
        // correct, only bigger, so the database still opens.
        try? connection.execute("VACUUM; PRAGMA wal_checkpoint(TRUNCATE);")
    }

    /// Version 4 → 5: Verify's results get a table of their own. Nothing stored before changes.
    private static func addVerifications(in connection: SQLiteConnection) throws {
        try connection.execute("BEGIN; \(verificationsTable) PRAGMA user_version = 5; COMMIT;")
    }

    /// Version 5 -> 6: adds repair manifest and check tracking tables.
    private static func addRepairTables(in connection: SQLiteConnection) throws {
        try connection.execute("BEGIN; \(repairTables) PRAGMA user_version = 6; COMMIT;")
    }

    /// Version 6 -> 7: removes any samples a demo made (`HealthSample.isDemo(source:)`), leaving
    /// tombstones in `versions` so older batches cannot re-insert them.
    private static func removeDemoSamples(in connection: SQLiteConnection) throws {
        // By its ending, as `HealthSample.isDemo(source:)` tells one: the prefix differs between builds. Not LIKE,
        // which ignores case and would take a real source that only differs in it.
        let demo = "(SELECT id FROM names WHERE substr(name, -16) = '.HealthPane.demo')"
        try connection.execute("""
            BEGIN;
            UPDATE versions SET metric = NULL, start = NULL WHERE id IN (SELECT id FROM samples WHERE source IN \(demo));
            DELETE FROM samples WHERE source IN \(demo);
            PRAGMA user_version = 7;
            COMMIT;
            """)
    }

    /// Version 7 -> 8: adds `removed_samples` and verification hash/extras columns.
    private static func addRemovals(in connection: SQLiteConnection) throws {
        try connection.execute("BEGIN; \(removalTables) PRAGMA user_version = 8; COMMIT;")
    }

    private static func names(in connection: SQLiteConnection) throws -> (ids: [String: Int64], names: [Int64: String]) {
        var names: (ids: [String: Int64], names: [Int64: String]) = ([:], [:])
        try connection.statement("SELECT id, name FROM names").forEachRow { row in
            if let name = row.text(1) {
                names.ids[name] = Int64(row.int(0))
                names.names[Int64(row.int(0))] = name
            }
        }
        return names
    }

    private func id(of name: String) throws -> Int64 {
        if let id = nameIDs[name] { return id }
        try connection.statement("INSERT INTO names (name) VALUES (?)").run(.text(name))
        let id = connection.lastInsertedRowID
        nameIDs[name] = id
        namesByID[id] = name
        return id
    }

    /// What to compare a `metric` column with. A metric that was never stored has no number and matches no row.
    func key(_ metric: HealthMetric) -> SQLValue {
        nameIDs[metric.rawValue].map(SQLValue.int) ?? .null
    }

    /// What to compare a `source` column with: nothing (`NULL`) for every source, or the one source's number.
    /// A source that never stored anything gets a number no row has, so it matches nothing rather than everything.
    func key(_ source: SourceChoice) -> SQLValue {
        switch source {
        case .combined: .null
        case .only(let id): .int(nameIDs[id] ?? -1)
        }
    }

    func name(in row: Statement, at column: Int32) -> String? {
        row.isNull(column) ? nil : namesByID[Int64(row.int(column))]
    }

    // MARK: - Receiving

    /// Applies one batch. The whole batch applies or, if it throws, none of it does.
    public func apply(_ batch: ChangeBatch) throws {
        try apply(batch, seeded: false, receivedAt: Date())
    }

    func apply(_ batch: ChangeBatch, receivedAt: Date) throws {
        try apply(batch, seeded: false, receivedAt: receivedAt)
    }

    /// How far ahead of this device's clock a batch's version may be. A batch dated later than that is applied as if
    /// made that far ahead: otherwise one dated years ahead, from a paired device gone wrong, would beat every later
    /// batch and every repair for good. Clocks set by the network differ by seconds, so a real batch is never moved.
    static let versionLead: TimeInterval = 86_400

    /// With `seeded` (a page from another device), a deletion wins a version tie: a sample the user removed keeps its
    /// original batch version as a tombstone, and must still beat the copy the iPhone sent.
    private func apply(_ batch: ChangeBatch, seeded: Bool, receivedAt: Date) throws {
        let lookUp = try connection.statement(Self.lookUp)
        let remove = try connection.statement("DELETE FROM samples WHERE metric = ? AND start = ? AND id = ?")
        let insert = try connection.statement("""
            INSERT OR REPLACE INTO samples (metric, start, id, end, value, source, details) VALUES (?, ?, ?, ?, ?, ?, ?)
            """)
        let record = try connection.statement("INSERT OR REPLACE INTO versions (id, batch, metric, start) VALUES (?, ?, ?, ?)")
        // The version as the receiving rules compare it: `createdAt` in whole milliseconds, as `Replica.Version` does.
        let latest = receivedAt.addingTimeInterval(Self.versionLead)
        let created = SQLValue.int(Int64((min(batch.createdAt, latest).timeIntervalSince1970 * 1_000).rounded()))
        let stream = SQLValue.uuid(batch.streamID)
        let sequence = SQLValue.int(Int64(clamping: batch.sequence))

        /// Removes what is stored for `id` and returns `true`, unless a batch as new or newer already touched it.
        /// With `winsTies`, unless a newer one did.
        func takeOver(_ id: UUID, winsTies: Bool = false) throws -> Bool {
            var isNewer = true
            var stored: (metric: Int, start: Double)?
            try lookUp.forEachRow(created, stream, sequence, .uuid(id)) { row in
                isNewer = row.int(0) == 1 || (winsTies && row.int(3) == 1)
                if !row.isNull(1) { stored = (row.int(1), row.double(2)) }
            }
            if isNewer, let stored { try remove.run(.int(Int64(stored.metric)), .double(stored.start), .uuid(id)) }
            return isNewer
        }

        if !connection.isInTransaction { try connection.execute("BEGIN IMMEDIATE") }
        try connection.execute("SAVEPOINT batch")
        do {
            try connection.statement("INSERT OR IGNORE INTO batches (created, stream, sequence) VALUES (?, ?, ?)")
                .run(created, stream, sequence)
            var version = SQLValue.null
            try connection.statement("SELECT id FROM batches WHERE created = ? AND stream = ? AND sequence = ?")
                .forEachRow(created, stream, sequence) { version = .int(Int64($0.int(0))) }

            for sample in batch.upserts where try takeOver(sample.id) {
                let metric = try id(of: sample.metric.rawValue)
                try insert.run(.int(metric), .date(sample.start), .uuid(sample.id), .date(sample.end), .double(sample.value),
                               sample.source.map { .int(try id(of: $0)) } ?? .null, .text(try Self.details(of: sample)))
                try record.run(.uuid(sample.id), version, .int(metric), .date(sample.start))
            }
            for id in batch.deletions where try takeOver(id, winsTies: seeded) {
                try record.run(.uuid(id), version, .null, .null)
            }
            // A repair's manifest is what Health holds of a range, kept so the Mac can tell which of its samples Health
            // doesn't have (`extras`). It removes nothing: Health's word that it lacks a sample may only mean the iPhone
            // hasn't restored it from iCloud yet, and the Mac's copy may be the only one left. Only the user removes
            // those, on the Mac (`removeExtras`). A summary compared before its manifest arrived is worked out again.
            if let manifest = batch.manifest, manifest.metric.isKnown {
                let metric = try id(of: manifest.metric.rawValue)
                try connection.statement("INSERT OR IGNORE INTO manifests (batch, metric, start, end) VALUES (?, ?, ?, ?)")
                    .run(version, .int(metric), .int(milliseconds(manifest.start)), .int(milliseconds(manifest.end)))
                let list = try connection.statement("INSERT OR IGNORE INTO manifest_ids (batch, id) VALUES (?, ?)")
                for id in manifest.ids { try list.run(version, .uuid(id)) }
                try reevaluate(manifest.metric, from: milliseconds(manifest.start), to: milliseconds(manifest.end))
            }
            var compared = false
            for summary in batch.summaries ?? [] where summary.metric.isKnown {
                try compare(summary, version: version, created, stream, sequence)
                compared = true
            }
            if compared { try connection.statement("INSERT OR IGNORE INTO checks (batch) VALUES (?)").run(version) }
            try connection.execute("RELEASE batch")
        } catch {
            try? connection.execute("ROLLBACK TO batch; RELEASE batch")
            // Names this batch added are gone from the table, and their numbers may be given to others.
            if let names = try? Self.names(in: connection) { (nameIDs, namesByID) = names }
            throw error
        }
    }

    // MARK: - Seeding a device added beside this one (docs/devices.md)

    /// `limit` is halved until the encoded page is under `maxBytes`, so it fits one envelope.
    public func seedPage(after: UUID?, limit: Int = 2_000, maxBytes: Int = 900_000) throws -> SeedPage {
        var limit = limit
        while true {
            let page = try seedPage(after: after, limit: limit)
            let size = try page.encoded.count
            if limit == 1 || size <= maxBytes { return page }
            limit /= 2
        }
    }

    private func seedPage(after: UUID?, limit: Int) throws -> SeedPage {
        // Count total rows only on the first page to avoid repeating a full count on every page.
        var total = 0
        if after == nil { try connection.statement("SELECT COUNT(*) FROM versions").forEachRow { total = $0.int(0) } }
        // In ID order, which `versions` is kept in, so each page carries on from the last ID of the one before.
        let query = """
            SELECT versions.id, samples.start, samples.end, samples.value, samples.source, samples.details, versions.metric,
                   batches.created, batches.stream, batches.sequence, samples.id IS NULL
            FROM versions JOIN batches ON batches.id = versions.batch
            LEFT JOIN samples ON samples.metric = versions.metric AND samples.start = versions.start AND samples.id = versions.id
            \(after == nil ? "" : "WHERE versions.id > ?") ORDER BY versions.id LIMIT ?
            """
        struct Version: Hashable { var created: Int64, stream: UUID, sequence: Int64 }
        var batches: [Version: ChangeBatch] = [:]
        var order: [Version] = []
        var last: UUID?
        var rows = 0
        let values: [SQLValue] = (after.map { [.uuid($0)] } ?? []) + [.int(Int64(limit))]
        try connection.statement(query).forEachRow(values) { row in
            rows += 1
            last = row.uuid(0)
            let version = Version(created: Int64(row.int(7)), stream: row.uuid(8), sequence: Int64(row.int(9)))
            if batches[version] == nil {
                order.append(version)
                batches[version] = ChangeBatch(id: UUID(), streamID: version.stream, sequence: UInt64(max(0, version.sequence)),
                                               deviceID: "seed", createdAt: Date(timeIntervalSince1970: Double(version.created) / 1_000),
                                               upserts: [], deletions: [])
            }
            if row.int(10) == 1 {
                batches[version]!.deletions.append(row.uuid(0))
            } else if let metric = name(in: row, at: 6) {
                batches[version]!.upserts.append(sample(HealthMetric(rawValue: metric), from: row))
            }
        }
        return SeedPage(after: after, next: rows == limit ? last : nil, total: total, batches: order.compactMap { batches[$0] })
    }

    /// Only its samples and deletions: Verify's parts come from the iPhone alone, and a page that carried them could
    /// change what Verify reports.
    public func apply(_ page: SeedPage, receivedAt: Date = Date()) throws {
        for var batch in page.batches {
            batch.summaries = nil
            batch.manifest = nil
            try apply(batch, seeded: true, receivedAt: receivedAt)
        }
    }

    /// Declared `async` so that calling it on a `HealthDatabase` picks this method rather than
    /// the protocol's do-nothing default.
    public func commit() async throws {
        if connection.isInTransaction { try connection.execute("COMMIT") }
    }

    /// Whether the batch version given (`createdAt` in milliseconds, stream, sequence) is newer than the one
    /// stored for a sample ID, and where that sample is stored. No row when the ID was never seen.
    /// Versions compare by `createdAt`, then stream ID, then sequence, as `Replica.Version` does: a total order
    /// computed from the batch alone, so any delivery order converges. (A stream ID is compared as its 16 bytes,
    /// which sort like its canonical string.)
    private static let lookUp = """
        SELECT (batches.created, batches.stream, batches.sequence) < (?1, ?2, ?3), versions.metric, versions.start,
            (batches.created, batches.stream, batches.sequence) = (?1, ?2, ?3)
        FROM versions JOIN batches ON batches.id = versions.batch
        WHERE versions.id = ?4
        """

    private static func details(of sample: HealthSample) throws -> String? {
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        return try sample.workout.map(json) ?? sample.route.map(json) ?? sample.medicationDose.map(json)
            ?? sample.medication.map(json)
    }

    // MARK: - Verify

    /// Maximum consecutive repair requests per period before the Mac stops retrying until a later check matches.
    public static let repairAttempts = 2

    /// A batch's version as the receiving rules order it: `createdAt` in milliseconds, stream ID (its canonical string,
    /// which sorts like its 16 bytes), sequence.
    private typealias Version = (Int, String, Int)

    private func batchVersion(in row: Statement, at column: Int32) -> Version {
        (row.int(column), row.uuid(column + 1).uuidString, row.int(column + 2))
    }

    private static func instant(_ milliseconds: Int) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    /// Queries a 1 ms margin on each side to account for floating-point rounding before filtering exactly.
    /// When `versions` is `true`, columns 5-7 contain the sample's batch version.
    private func forEachSample(of metric: HealthMetric, from start: Int64, to end: Int64, versions: Bool = false,
                               _ body: (UUID, Int64, Statement) throws -> Void) throws {
        try connection.statement(versions ? """
            SELECT samples.id, samples.start, samples.end, samples.value, samples.source,
                batches.created, batches.stream, batches.sequence
            FROM samples JOIN versions ON versions.id = samples.id JOIN batches ON batches.id = versions.batch
            WHERE samples.metric = ? AND samples.start >= ? AND samples.start < ?
            """ : "SELECT id, start, end, value, source FROM samples WHERE metric = ? AND start >= ? AND start < ?")
            .forEachRow(key(metric), .double(Double(start - 1) / 1000), .double(Double(end + 1) / 1000)) { row in
            let ms = milliseconds(row.date(1))
            if ms >= start, ms < end { try body(row.uuid(0), ms, row) }
        }
    }

    public func summary(of metric: HealthMetric, in period: DateInterval) throws -> PeriodSummary {
        PeriodSummary(metric: metric, period: period,
                      tally: try holdings(of: metric, from: milliseconds(period.start), to: milliseconds(period.end)).all)
    }

    /// A sample is an extra only if the newest covering manifest omits it and has a newer batch version
    /// than the sample's last upsert.
    private func holdings(of metric: HealthMetric, from start: Int64, to end: Int64)
        throws -> (all: PeriodSummary.Tally, health: PeriodSummary.Tally, extras: [(id: UUID, start: Double)]) {
        var manifests: [(batch: Int, range: Range<Int64>, version: Version, listed: Set<UUID>)] = []
        try connection.statement("""
            SELECT manifests.batch, manifests.start, manifests.end, batches.created, batches.stream, batches.sequence
            FROM manifests JOIN batches ON batches.id = manifests.batch
            WHERE manifests.metric = ? AND manifests.start < ? AND manifests.end > ?
            ORDER BY batches.created DESC, batches.stream DESC, batches.sequence DESC
            """).forEachRow(key(metric), .int(end), .int(start)) { row in
            let lower = Int64(row.int(1))
            manifests.append((row.int(0), lower..<max(lower, Int64(row.int(2))), batchVersion(in: row, at: 3), []))
        }
        let listed = try connection.statement("SELECT id FROM manifest_ids WHERE batch = ?")
        for index in manifests.indices {
            try listed.forEachRow(.int(Int64(manifests[index].batch))) { manifests[index].listed.insert($0.uuid(0)) }
        }
        // Each sample is hashed once, into one tally or the other, since hashing is most of a comparison's time.
        var health = PeriodSummary.Tally(), onlyMac = PeriodSummary.Tally()
        var extras: [(id: UUID, start: Double)] = []
        try forEachSample(of: metric, from: start, to: end, versions: !manifests.isEmpty) { id, ms, row in
            // `row` is read outside any closure, the right side of `&&` included: Swift 6.1, which the Linux build
            // uses, rejects a closure over it as a possible data race.
            var isExtra = false
            if let manifest = manifests.first(where: { $0.range.contains(ms) }), !manifest.listed.contains(id) {
                isExtra = manifest.version > batchVersion(in: row, at: 5)
            }
            let end = milliseconds(row.date(2)), value = row.double(3), source = name(in: row, at: 4)
            if isExtra {
                extras.append((id, row.double(1)))
                onlyMac.add(id: id, start: ms, end: end, value: value, source: source)
            } else {
                health.add(id: id, start: ms, end: end, value: value, source: source)
            }
        }
        var all = health
        all.add(onlyMac)
        return (all, health, extras)
    }

    private func compare(_ summary: PeriodSummary, version: SQLValue, _ created: SQLValue, _ stream: SQLValue,
                         _ sequence: SQLValue) throws {
        var stored: (isNewer: Bool, misses: Int)?
        try connection.statement("""
            SELECT (batches.created, batches.stream, batches.sequence) < (?1, ?2, ?3), verifications.misses
            FROM verifications JOIN batches ON batches.id = verifications.batch
            WHERE verifications.metric = ?4 AND verifications.start = ?5 AND verifications.end = ?6
            """).forEachRow(created, stream, sequence, .text(summary.metric.rawValue), .int(milliseconds(summary.start)),
                            .int(milliseconds(summary.end))) { stored = ($0.int(0) == 1, $0.int(1)) }
        if let stored, !stored.isNewer { return }
        try record(summary, batch: version, checked: Date(), misses: (stored?.misses ?? 0) + 1)
    }

    /// A period that differs only by `extras` isn't counted as a miss, so it asks for no repair.
    private func record(_ summary: PeriodSummary, batch: SQLValue, checked: Date, misses: Int) throws {
        let start = milliseconds(summary.start), end = milliseconds(summary.end)
        let mac = try holdings(of: summary.metric, from: start, to: end)
        let matched = PeriodSummary(metric: summary.metric, period: summary.period, tally: mac.all).matches(summary)
        let onlyExtras = !matched && !mac.extras.isEmpty
            && PeriodSummary(metric: summary.metric, period: summary.period, tally: mac.health).matches(summary)
        try connection.statement("""
            INSERT OR REPLACE INTO verifications (metric, start, end, batch, checked, phone_count, mac_count, matched, misses,
                phone_checksum, phone_fingerprint, extras)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).run(.text(summary.metric.rawValue), .int(start), .int(end), batch, .date(checked), .int(Int64(summary.count)),
                     .int(Int64(mac.all.count)), .int(matched ? 1 : 0), .int(matched || onlyExtras ? 0 : Int64(misses)),
                     .int(Int64(bitPattern: summary.checksum)), .int(Int64(bitPattern: summary.fingerprint)),
                     .int(onlyExtras ? Int64(mac.extras.count) : 0))
    }

    /// Recomputes stored verification results overlapping `[start, end)` using their persisted phone hashes
    /// after local state changes (manifests, removals, or restores), without incrementing `misses`.
    private func reevaluate(_ metric: HealthMetric, from start: Int64, to end: Int64) throws {
        var stored: [(summary: PeriodSummary, batch: Int, checked: Date, misses: Int)] = []
        try connection.statement("""
            SELECT start, end, batch, checked, misses, phone_count, phone_checksum, phone_fingerprint FROM verifications
            WHERE metric = ? AND start < ? AND end > ? AND phone_checksum IS NOT NULL
            """).forEachRow(.text(metric.rawValue), .int(end), .int(start)) { row in
            let from = Self.instant(row.int(0))
            var summary = PeriodSummary(metric: metric, period: DateInterval(start: from, end: max(from, Self.instant(row.int(1)))),
                                        tally: PeriodSummary.Tally())
            summary.count = row.int(5)
            summary.checksum = UInt64(bitPattern: Int64(row.int(6)))
            summary.fingerprint = UInt64(bitPattern: Int64(row.int(7)))
            stored.append((summary, row.int(2), row.date(3), row.int(4)))
        }
        for result in stored {
            try record(result.summary, batch: .int(Int64(result.batch)), checked: result.checked, misses: result.misses)
        }
    }

    public struct Verification: Sendable, Equatable {
        public struct Difference: Sendable, Equatable {
            public var metric: HealthMetric
            public var period: DateInterval
            public var phoneCount: Int
            public var macCount: Int
            public var summarised: Date
            /// Repaired `repairAttempts` times and still different: the Mac no longer asks.
            public var givenUp: Bool
            /// Count of Mac-only samples when they are the sole difference ("Mac has more"); 0 otherwise.
            /// Not auto-repaired; removed only via explicit user confirmation (`removeExtras`).
            public var extras = 0
        }

        public var checkedKinds = 0
        public var verifiedKinds = 0
        /// From the first checked period with data on either side to the end of the last checked period.
        public var span: DateInterval?
        public var lastChecked: Date?
        /// Periods whose latest check differs, at most 200: those where the Mac has more first, then newest first.
        public var differences: [Difference] = []
        public var removed: [Removal] = []
    }

    public func verification() throws -> Verification {
        var result = Verification()
        try connection.statement("""
            SELECT COUNT(*), COUNT(*) FILTER (WHERE bad = 0) FROM
                (SELECT metric, SUM(matched = 0) AS bad FROM verifications GROUP BY metric)
            """).forEachRow { row in
            result.checkedKinds = row.int(0)
            result.verifiedKinds = row.int(1)
        }
        try connection.statement("""
            SELECT (SELECT MIN(start) FROM verifications WHERE phone_count > 0 OR mac_count > 0), MAX(end), MAX(checked)
            FROM verifications
            """).forEachRow { row in
            if !row.isNull(0) {
                let start = Self.instant(row.int(0))
                result.span = DateInterval(start: start, end: max(start, Self.instant(row.int(1))))
            }
            if !row.isNull(2) { result.lastChecked = row.date(2) }
        }
        result.differences = try differences(where: "matched = 0")
        result.removed = try removals()
        return result
    }

    private func differences(where condition: String) throws -> [Verification.Difference] {
        var differences: [Verification.Difference] = []
        try connection.statement("""
            SELECT verifications.metric, verifications.start, verifications.end, phone_count, mac_count, batches.created, misses,
                extras
            FROM verifications JOIN batches ON batches.id = verifications.batch
            WHERE \(condition) ORDER BY extras > 0 DESC, verifications.start DESC, verifications.metric LIMIT 200
            """).forEachRow { row in
            let start = Self.instant(row.int(1))
            differences.append(Verification.Difference(
                metric: HealthMetric(rawValue: row.text(0) ?? ""), period: DateInterval(start: start, end: max(start, Self.instant(row.int(2)))),
                phoneCount: row.int(3), macCount: row.int(4), summarised: Self.instant(row.int(5)),
                givenUp: row.int(6) > Self.repairAttempts, extras: row.int(7)))
        }
        return differences
    }

    public func verifyReport(macID: UUID, at date: Date = Date()) throws -> VerifyReport {
        var checked: [String: [UInt64]] = [:]
        try connection.statement("""
            SELECT batches.stream, batches.sequence FROM checks JOIN batches ON batches.id = checks.batch
            ORDER BY batches.created DESC, batches.sequence DESC LIMIT ?
            """).forEachRow(.int(Int64(VerifyReport.checksListed))) { row in
            checked[row.uuid(0).uuidString, default: []].append(UInt64(row.int(1)))
        }
        var notRepaired = 0
        try connection.statement("SELECT COUNT(*) FROM verifications WHERE matched = 0 AND (extras > 0 OR misses > ?)")
            .forEachRow(.int(Int64(Self.repairAttempts))) { notRepaired = $0.int(0) }
        let wanted = try differences(where: "matched = 0 AND extras = 0 AND misses <= \(Self.repairAttempts)")
        // Every batch applied in the newest streams, as runs. One iPhone writes one stream at a time, so the newest
        // few cover it, a second iPhone and a stream just replaced; older streams' batches no longer matter to it.
        var received: [String: [ClosedRange<UInt64>]] = [:]
        try connection.statement("""
            SELECT DISTINCT stream, sequence FROM batches
            WHERE stream IN (SELECT stream FROM batches GROUP BY stream ORDER BY MAX(created) DESC LIMIT 4)
            ORDER BY stream, sequence
            """).forEachRow { row in
            let stream = row.uuid(0).uuidString, sequence = UInt64(row.int(1))
            var runs = received[stream] ?? []
            if let last = runs.last, last.upperBound + 1 == sequence {
                runs[runs.count - 1] = last.lowerBound...sequence
            } else {
                runs.append(sequence...sequence)
            }
            received[stream] = runs
        }
        var holds: [String: Int] = [:]
        for (metric, count) in try sampleCounts() { holds[metric.rawValue] = count }
        var report = VerifyReport(macID: macID, createdAt: date, checked: checked, differences: wanted.map {
            VerifyReport.Difference(metric: $0.metric, start: $0.period.start, end: $0.period.end,
                                    phoneCount: $0.phoneCount, macCount: $0.macCount, checked: $0.summarised)
        }, notRepaired: notRepaired, holdsSince: try bounds()?.start, received: received)
        report.holds = holds
        var sources: [String: Int] = [:]
        try connection.statement("SELECT source, COUNT(*) FROM samples WHERE source IS NOT NULL GROUP BY source").forEachRow { row in
            if let source = name(in: row, at: 0) { sources[source] = row.int(1) }
        }
        report.sources = sources
        var unrepaired: Set<Int> = []
        try connection.statement("SELECT DISTINCT start FROM verifications WHERE matched = 0 AND (extras > 0 OR misses > ?)")
            .forEachRow(.int(Int64(Self.repairAttempts))) { unrepaired.insert(UTCMonth.year(UTCMonth.index(of: Self.instant($0.int(0))))) }
        report.unrepaired = unrepaired.sorted()
        return report
    }

    // MARK: - Removing what Health doesn't have

    public struct Removal: Sendable, Equatable, Hashable {
        public var metric: HealthMetric
        public var period: DateInterval
        public var count: Int
        /// When the first sample was removed; entries expire after `removalKept`.
        public var removed: Date
    }

    public struct Extras: Sendable, Equatable {
        public var metric: HealthMetric
        public var period: DateInterval
        public var ids: Set<UUID>
        /// Batch ID of the summary that identified these extras; a newer summary invalidates the confirmation.
        public var revision: Int
    }

    /// `nil` unless the latest result for the period is "Mac has more".
    public func extras(of metric: HealthMetric, in period: DateInterval) throws -> Extras? {
        try extras(of: metric, from: milliseconds(period.start), to: milliseconds(period.end)).map {
            Extras(metric: metric, period: period, ids: Set($0.extras.map(\.id)), revision: $0.revision)
        }
    }

    private func extras(of metric: HealthMetric, from start: Int64, to end: Int64)
        throws -> (revision: Int, extras: [(id: UUID, start: Double)])? {
        var revision: Int?
        try connection.statement("""
            SELECT batch FROM verifications WHERE metric = ? AND start = ? AND end = ? AND matched = 0 AND extras > 0
            """).forEachRow(.text(metric.rawValue), .int(start), .int(end)) { revision = $0.int(0) }
        guard let revision else { return nil }
        return (revision, try holdings(of: metric, from: start, to: end).extras)
    }

    /// Removed rows move to `removed_samples` (restorable via `restoreRemoved` until `removalKept`) and
    /// leave tombstones at their original batch version so older batches cannot restore them while newer
    /// iPhone upserts still win.
    /// Re-verifies inside the transaction that the period still matches `confirmed.revision` and `confirmed.ids`;
    /// returns 0 without modifying anything if the state has changed.
    @discardableResult
    public func removeExtras(_ confirmed: Extras, at date: Date = Date()) throws -> Int {
        let metric = confirmed.metric, start = milliseconds(confirmed.period.start), end = milliseconds(confirmed.period.end)
        return try durably {
            // What the Mac holds may have changed since the result was worked out, without a new check.
            try reevaluate(metric, from: start, to: end)
            guard let current = try extras(of: metric, from: start, to: end), current.revision == confirmed.revision,
                  Set(current.extras.map(\.id)) == confirmed.ids else { return 0 }
            let archive = try connection.statement("""
                INSERT OR REPLACE INTO removed_samples
                    (id, metric, start, end, value, source, details, batch, period_start, period_end, removed, reason)
                SELECT samples.id, samples.metric, samples.start, samples.end, samples.value, samples.source, samples.details,
                    versions.batch, ?, ?, ?, 'notInHealth'
                FROM samples JOIN versions ON versions.id = samples.id
                WHERE samples.metric = ? AND samples.start = ? AND samples.id = ?
                """)
            let remove = try connection.statement("DELETE FROM samples WHERE metric = ? AND start = ? AND id = ?")
            let tombstone = try connection.statement("UPDATE versions SET metric = NULL, start = NULL WHERE id = ?")
            for extra in current.extras {
                try archive.run(.int(start), .int(end), .date(date), key(metric), .double(extra.start), .uuid(extra.id))
                try remove.run(key(metric), .double(extra.start), .uuid(extra.id))
                try tombstone.run(.uuid(extra.id))
            }
            try reevaluate(metric, from: start, to: end)
            return current.extras.count
        }
    }

    /// The archive's rows that can still be put back: nothing newer from the iPhone has touched their sample since, so it
    /// still has the version it was removed with and is still not stored. ?1 metric, ?2 period start.
    private static let restorable = """
        FROM removed_samples JOIN versions ON versions.id = removed_samples.id
            AND versions.batch = removed_samples.batch AND versions.metric IS NULL
        """

    /// Each gets back its row and keeps the version it had, so the receiving rules see it as if it had never left: a
    /// newer upsert or deletion from the iPhone still wins, whether it arrives after the restore or arrived while the
    /// sample was removed (then that sample isn't put back, and Health's later word stands). A version made on the Mac
    /// instead would be dated by the Mac's clock, and could beat a deletion Health made earlier that was still on its way.
    @discardableResult
    public func restoreRemoved(of metric: HealthMetric, in period: DateInterval) throws -> Int {
        let metricKey = key(metric), start = milliseconds(period.start)
        return try durably {
            try connection.statement("""
                INSERT INTO samples (metric, start, id, end, value, source, details)
                SELECT removed_samples.metric, removed_samples.start, removed_samples.id, removed_samples.end,
                    removed_samples.value, removed_samples.source, removed_samples.details
                \(Self.restorable) WHERE removed_samples.metric = ?1 AND removed_samples.period_start = ?2
                """).run(metricKey, .int(start))
            let restored = connection.changes
            try connection.statement("""
                UPDATE versions SET (metric, start) =
                    (SELECT metric, start FROM removed_samples WHERE removed_samples.id = versions.id)
                WHERE versions.metric IS NULL AND versions.id IN (
                    SELECT id FROM removed_samples
                    WHERE metric = ?1 AND period_start = ?2 AND removed_samples.batch = versions.batch)
                """).run(metricKey, .int(start))
            try connection.statement("DELETE FROM removed_samples WHERE metric = ? AND period_start = ?").run(metricKey, .int(start))
            try reevaluate(metric, from: start, to: milliseconds(period.end))
            return restored
        }
    }

    /// Deletes for good the samples removed from `metric`'s `period`, before `removalKept` is up. Their tombstones stay.
    public func deleteRemoved(of metric: HealthMetric, in period: DateInterval) throws {
        try durably {
            try connection.statement("DELETE FROM removed_samples WHERE metric = ? AND period_start = ?")
                .run(key(metric), .int(milliseconds(period.start)))
        }
    }

    /// Empties the archive of samples removed more than `removalKept` before `date`. Their tombstones stay, so an older
    /// batch still can't bring them back.
    public func purgeRemoved(at date: Date = Date()) throws {
        try durably { try Self.purgeRemoved(in: connection, at: date) }
    }

    private static func purgeRemoved(in connection: SQLiteConnection, at date: Date) throws {
        try connection.statement("DELETE FROM removed_samples WHERE removed < ?").run(.date(date.addingTimeInterval(-removalKept)))
    }

    public func removals() throws -> [Removal] {
        var removals: [Removal] = []
        try connection.statement("""
            SELECT removed_samples.metric, period_start, period_end, COUNT(*), MIN(removed) \(Self.restorable)
            GROUP BY removed_samples.metric, period_start, period_end ORDER BY period_start DESC
            """).forEachRow { row in
            guard let metric = name(in: row, at: 0) else { return }
            let start = Self.instant(row.int(1))
            removals.append(Removal(metric: HealthMetric(rawValue: metric), period: DateInterval(start: start, end: max(start, Self.instant(row.int(2)))),
                                    count: row.int(3), removed: row.date(4)))
        }
        return removals
    }

    /// Runs a change the user made on this Mac and commits it at once, so a crash before the inbox's next commit
    /// can't quietly undo it. What the inbox applied so far is committed with it, which is safe: the inbox pulls again
    /// whatever it hadn't saved, and applying a batch twice changes nothing. A change that fails leaves the inbox's alone.
    private func durably<T>(_ change: () throws -> T) throws -> T {
        if !connection.isInTransaction { try connection.execute("BEGIN IMMEDIATE") }
        try connection.execute("SAVEPOINT change")
        do {
            let result = try change()
            try connection.execute("RELEASE change; COMMIT")
            return result
        } catch {
            try? connection.execute("ROLLBACK TO change; RELEASE change")
            throw error
        }
    }

    // MARK: - Samples

    public func latest(_ metric: HealthMetric) throws -> HealthSample? {
        var latest: HealthSample?
        try connection.statement("""
            SELECT id, start, end, value, source, details FROM samples WHERE metric = ? ORDER BY start DESC LIMIT 1
            """).forEachRow(key(metric)) { latest = sample(metric, from: $0) }
        return latest
    }

    /// Sample counts per metric in a single table scan (faster than calling `count(_:)` per metric).
    public func sampleCounts() throws -> [HealthMetric: Int] {
        var counts: [HealthMetric: Int] = [:]
        try connection.statement("SELECT metric, COUNT(*) FROM samples GROUP BY metric").forEachRow { row in
            if let name = name(in: row, at: 0) { counts[HealthMetric(rawValue: name)] = row.int(1) }
        }
        return counts
    }

    public func count(_ metric: HealthMetric) throws -> Int {
        var count = 0
        try connection.statement("SELECT COUNT(*) FROM samples WHERE metric = ?")
            .forEachRow(key(metric)) { count = $0.int(0) }
        return count
    }

    /// The end is that of the sample that started last, which the index finds at once. The true
    /// latest end would mean reading every row (about 40 ms for 630,000 samples), and it only
    /// differs when an earlier, longer sample outlasts the last one, such as a night's time in bed.
    public func bounds(of metric: HealthMetric? = nil) throws -> DateInterval? {
        let statement = try connection.statement("""
            SELECT (SELECT MIN(start) FROM samples WHERE metric = ?1),
                   (SELECT end FROM samples WHERE metric = ?1 ORDER BY start DESC LIMIT 1)
            """)
        var bounds: DateInterval?
        // Across everything, the medication list is left out: its times are when the iPhone read it, not Health data.
        for metric in try metric.map({ [$0] }) ?? metricsWithData().filter({ $0.kind != .medication }) {
            try statement.forEachRow(key(metric)) { row in
                guard !row.isNull(0) else { return }
                // `max` keeps a malformed sample that ends before it starts from trapping in `DateInterval`.
                let start = min(row.date(0), bounds?.start ?? .distantFuture)
                bounds = DateInterval(start: start, end: max(row.date(1), start, bounds?.end ?? .distantPast))
            }
        }
        return bounds
    }

    public func samples(_ metric: HealthMetric, in interval: DateInterval) throws -> [HealthSample] {
        var samples: [HealthSample] = []
        try connection.statement("""
            SELECT id, start, end, value, source, details FROM samples
            WHERE metric = ? AND start >= ? AND start < ? ORDER BY start
            """).forEachRow(key(metric), .date(interval.start), .date(interval.end)) {
            samples.append(sample(metric, from: $0))
        }
        return samples
    }

    public func sample(id: UUID) throws -> HealthSample? {
        var found: HealthSample?
        try connection.statement("""
            SELECT samples.id, samples.start, samples.end, samples.value, samples.source, samples.details, samples.metric
            FROM versions JOIN samples
                ON samples.metric = versions.metric AND samples.start = versions.start AND samples.id = versions.id
            WHERE versions.id = ?
            """).forEachRow(.uuid(id)) { row in
            if let metric = name(in: row, at: 6) { found = sample(HealthMetric(rawValue: metric), from: row) }
        }
        return found
    }

    /// Only routes starting near the workout window are queried; multiple routes linked to the same
    /// workout are merged by timestamp.
    public func route(of workout: HealthSample) throws -> [RoutePoint] {
        let near = DateInterval(start: workout.start.addingTimeInterval(-600),
                                end: max(workout.end, workout.start).addingTimeInterval(600))
        // A route the iPhone couldn't link to a workout (none overlapped it when read) counts if it starts within this one.
        let within = DateInterval(start: workout.start, end: max(workout.end, workout.start))
        return try samples(.workoutRoute, in: near)
            .filter { $0.route?.workout == workout.id || ($0.route?.workout == nil && within.contains($0.start)) }
            .compactMap(\.route).flatMap(\.points).sorted { $0.time < $1.time }
    }

    private func sample(_ metric: HealthMetric, from row: Statement) -> HealthSample {
        var sample = HealthSample(id: row.uuid(0), metric: metric, start: row.date(1), end: row.date(2),
                                  value: row.double(3), source: name(in: row, at: 4))
        if let details = row.text(5).map({ Data($0.utf8) }) {
            let decoder = JSONDecoder()
            switch metric.kind {
            case .workout: sample.workout = try? decoder.decode(Workout.self, from: details)
            case .workoutRoute: sample.route = try? decoder.decode(WorkoutRoute.self, from: details)
            case .medicationDose: sample.medicationDose = try? decoder.decode(MedicationDose.self, from: details)
            case .medication: sample.medication = try? decoder.decode(Medication.self, from: details)
            case .quantity, .category: break
            }
        }
        return sample
    }

    // MARK: - What there is

    /// A recursive index skip-scan, rather than a scan of every sample row.
    public func metricsWithData() throws -> [HealthMetric] {
        var metrics: [HealthMetric] = []
        try connection.statement("""
            WITH RECURSIVE present(metric) AS (
                SELECT MIN(metric) FROM samples
                UNION ALL
                SELECT (SELECT MIN(metric) FROM samples WHERE metric > present.metric) FROM present
                WHERE present.metric IS NOT NULL
            )
            SELECT metric FROM present WHERE metric IS NOT NULL
            """).forEachRow { row in
            if let name = name(in: row, at: 0) { metrics.append(HealthMetric(rawValue: name)) }
        }
        let order = Self.catalogueOrder
        return metrics.sorted { (order[$0] ?? .max, $0.rawValue) < (order[$1] ?? .max, $1.rawValue) }
    }

    private static let catalogueOrder = Dictionary(uniqueKeysWithValues: HealthMetric.allCases.enumerated().map { ($1, $0) })

    public func medications() throws -> [Medication] {
        var medications: [Medication] = []
        try connection.statement("SELECT details FROM samples WHERE metric = ?").forEachRow(key(.medication)) { row in
            if let details = row.text(0), let medication = try? JSONDecoder().decode(Medication.self, from: Data(details.utf8)) {
                medications.append(medication)
            }
        }
        return medications.sorted { ($0.name, $0.conceptIdentifier) < ($1.name, $1.conceptIdentifier) }
    }
}
