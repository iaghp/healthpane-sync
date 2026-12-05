import Foundation
import Testing
import HealthPaneSecurity
import HealthPaneSync
@testable import HealthPaneStore

/// Tests use Eastern Time, so day boundaries are not at UTC midnight.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    calendar.firstWeekday = 2
    return calendar
}()

/// A local time in November 2026 (no daylight saving change), e.g. `at(4, 9, 30)` is 4 Nov 09:30.
private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
}

private func sample(_ metric: HealthMetric, _ value: Double, at start: Date, minutes: Double = 0,
                    source: String = "watch", id: UUID = UUID()) -> HealthSample {
    HealthSample(id: id, metric: metric, start: start, end: start.addingTimeInterval(minutes * 60),
                 value: value, source: source)
}

private func minutes(_ count: Double) -> TimeInterval { count * 60 }

private let stream = UUID()

private func batch(_ sequence: UInt64, upserts: [HealthSample] = [], deletions: [UUID] = [],
                   stream: UUID = stream, createdAt: Date = at(1, 0)) -> ChangeBatch {
    ChangeBatch(streamID: stream, sequence: sequence, deviceID: "iphone", createdAt: createdAt,
                upserts: upserts, deletions: deletions)
}

private func database(with samples: [HealthSample]) async throws -> HealthDatabase {
    let database = try HealthDatabase.inMemory()
    try await database.apply(batch(1, upserts: samples))
    try await database.commit()
    return database
}

private func temporaryFile() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathComponent("health.sqlite")
}

private let everything = DateInterval(start: .distantPast, end: .distantFuture)

private func allSamples(in database: HealthDatabase) async throws -> [UUID: HealthSample] {
    var all: [UUID: HealthSample] = [:]
    for metric in HealthMetric.allCases {
        for sample in try await database.samples(metric, in: everything) { all[sample.id] = sample }
    }
    return all
}

@Suite struct ReceivingTests {
    /// The database must end up exactly where `Replica`, the reference, does, whatever the order,
    /// including when batch clocks move back and collide.
    @Test(arguments: 0..<20)
    func matchesReplicaInAnyOrder(seed: UInt64) async throws {
        var random = SeededRandom(seed: seed)
        let ids = (0..<8).map { _ in UUID() }
        let newStream = UUID()
        var batches: [ChangeBatch] = []
        for sequence in 1...12 {
            let fromNewStream = sequence > 8
            var upserts: [HealthSample] = []
            var deletions: [UUID] = []
            for id in ids where Int.random(in: 0..<3, using: &random) == 0 {
                if Bool.random(using: &random) {
                    upserts.append(sample(.heartRate, Double(sequence), at: at(3, sequence), id: id))
                } else {
                    deletions.append(id)
                }
            }
            var next = batch(UInt64(fromNewStream ? sequence - 8 : sequence), upserts: upserts, deletions: deletions,
                             stream: fromNewStream ? newStream : stream,
                             createdAt: at(1, Int.random(in: 0..<4, using: &random)))
            // Now and then a repair's manifest, over a few hours, listing some of the samples.
            if Int.random(in: 0..<4, using: &random) == 0 {
                let from = Int.random(in: 0..<12, using: &random)
                next.manifest = PeriodManifest(metric: .heartRate, start: at(3, from), end: at(3, from + Int.random(in: 1..<8, using: &random)),
                                               ids: ids.filter { _ in Bool.random(using: &random) })
            }
            batches.append(next)
        }
        let delivered = (batches + batches.prefix(4)).shuffled(using: &random)

        var replica = Replica()
        let database = try HealthDatabase.inMemory()
        for batch in delivered {
            replica.apply(batch)
            try await database.apply(batch)
        }
        try await database.commit()

        #expect(try await allSamples(in: database) == replica.samples)
        // And the order doesn't matter: the same batches applied oldest first end the same.
        var inOrder = Replica()
        for batch in batches { inOrder.apply(batch) }
        #expect(inOrder.samples == replica.samples)
    }

    /// A clock rollback followed by a new stream must converge to the same state in every delivery order.
    @Test func convergesWhenTheClockMovesBackAcrossStreams() async throws {
        let id = UUID(), otherStream = UUID()
        let batches = [
            batch(1, upserts: [sample(.heartRate, 60, at: at(3, 9), id: id)], createdAt: at(1, 10)),
            batch(2, deletions: [id], createdAt: at(1, 1)),
            batch(1, upserts: [sample(.heartRate, 80, at: at(3, 9), id: id)], stream: otherStream, createdAt: at(1, 5)),
        ]
        var results: [[UUID: HealthSample]] = []
        for order in [[0, 1, 2], [2, 0, 1], [1, 2, 0], [2, 1, 0]] {
            let database = try HealthDatabase.inMemory()
            for index in order { try await database.apply(batches[index]) }
            results.append(try await allSamples(in: database))
        }
        #expect(Set(results.map { $0.values.map(\.value) }).count == 1)
        #expect(results[0][id]?.value == 60)
    }

    @Test func aDeletionBeatsALateOlderUpsert() async throws {
        let kept = sample(.heartRate, 60, at: at(3, 9))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(2, deletions: [kept.id]))
        try await database.apply(batch(1, upserts: [kept]))
        #expect(try await database.count(.heartRate) == 0)
    }

    /// What the iPhone's Send again does: the same samples, unchanged, in a later batch of the same stream.
    @Test func aResentSampleIsStoredOnceAndCountedOnce() async throws {
        let steps = sample(.stepCount, 500, at: at(4, 9), minutes: 60)
        let workout = sample(.workout, 30, at: at(4, 18), minutes: 30)
        let database = try await database(with: [steps, workout])
        try await database.apply(batch(2, upserts: [steps, workout], createdAt: at(2, 0)))
        try await database.commit()

        #expect(try await allSamples(in: database) == [steps.id: steps, workout.id: workout])
        #expect(try await database.count(.stepCount) == 1)
        #expect(try await database.today(.stepCount, now: at(4, 20), calendar: calendar).value == 500)
        #expect(try await database.today(.workout, now: at(4, 20), calendar: calendar).value == 30)
    }

    @Test func keepsOnlyCommittedBatchesAcrossRestarts() async throws {
        let file = temporaryFile()
        let committed = sample(.heartRate, 60, at: at(3, 9))
        let uncommitted = sample(.heartRate, 70, at: at(3, 10))

        var database: HealthDatabase? = try HealthDatabase(file: file)
        try await database!.apply(batch(1, upserts: [committed]))
        try await database!.commit()
        try await database!.apply(batch(2, upserts: [uncommitted]))
        #expect(try await database!.count(.heartRate) == 2)
        database = nil

        let reopened = try HealthDatabase(file: file)
        #expect(try await allSamples(in: reopened) == [committed.id: committed])
    }

    /// The Mac's real path: envelopes from a transport, opened by the inbox, committed per page.
    @Test func storesWhatTheInboxReceives() async throws {
        let iPhone = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let sealer = EnvelopeSealer(datasetID: UUID(), key: key, signer: iPhone)
        let keyring = Keyring(datasetID: sealer.datasetID, datasetKeys: [key], trustedProducers: [iPhone.deviceID: iPhone.publicKey])
        let transport = InMemoryTransport(pageSize: 1)
        let first = sample(.heartRate, 60, at: at(3, 9)), second = sample(.heartRate, 70, at: at(3, 10))
        try await transport.push(sealer.seal(batch(1, upserts: [first])))
        try await transport.push(sealer.seal(batch(2, upserts: [second], deletions: [first.id])))
        let file = temporaryFile()

        let inbox = try Inbox(transport: transport, keyring: keyring, store: HealthDatabase(file: file),
                              directory: file.deletingLastPathComponent().appendingPathComponent("inbox"))
        #expect(try await inbox.receive().applied == 2)

        #expect(try await allSamples(in: HealthDatabase(file: file)) == [second.id: second])
    }

    @Test func keepsWorkoutDetails() async throws {
        var run = sample(.workout, 32, at: at(4, 18), minutes: 32)
        run.workout = Workout(activityType: 37, energy: 340, distance: 5_200)
        let database = try await database(with: [run])
        #expect(try await database.latest(.workout) == run)
        #expect(try await database.today(.workout, now: at(4, 20), calendar: calendar).value == 32)
    }

    /// Workouts stored before format version 3 keep their details as they were; a re-read from the iPhone,
    /// with the same ID, replaces them with the new details.
    @Test func replacesAStoredWorkoutWithItsFullerDetails() async throws {
        var run = sample(.workout, 32, at: at(4, 18), minutes: 32)
        run.workout = Workout(activityType: 37, energy: 340, distance: 5_200)
        let database = try await database(with: [run])
        run.workout?.temperature = 14.5
        run.workout?.events = [WorkoutEvent(type: "pause", start: at(4, 18, 10), end: at(4, 18, 10))]
        try await database.apply(batch(2, upserts: [run], createdAt: at(2, 0)))
        #expect(try await database.samples(.workout, in: everything) == [run])
    }

    @Test func findsAWorkoutsRouteAndAnySampleByID() async throws {
        var run = sample(.workout, 540, at: at(4, 18), minutes: 540)
        run.workout = Workout(activityType: 37)
        let other = sample(.workout, 20, at: at(4, 18, 5), minutes: 20)
        let points = (0..<30_000).map { second in
            RoutePoint(time: at(4, 18).addingTimeInterval(Double(second)), latitude: 45, longitude: 7,
                       altitude: 80, horizontalAccuracy: 4, speed: 3)
        }
        let parts = WorkoutRoute.samples(route: UUID(), workout: run.id, start: run.start, end: run.end, points: points,
                                         source: "watch")
        let stray = WorkoutRoute.samples(route: UUID(), workout: other.id, start: other.start, end: other.end,
                                         points: Array(points.prefix(10)), source: "phone")
        let database = try await database(with: [run, other] + parts.reversed() + stray)

        #expect(parts.count == 2)
        #expect(try await database.route(of: run) == points, "both parts, in time order, and not the other workout's")
        #expect(try await database.route(of: other).count == 10)
        #expect(try await database.sample(id: run.id) == run)
        #expect(try await database.sample(id: parts[1].id)?.route?.part == 1)
        #expect(try await database.sample(id: UUID()) == nil)
    }

    /// A route the iPhone couldn't link (no workout overlapped it when it was read) belongs to the workout it starts in.
    @Test func findsAnUnlinkedRouteThatStartsInTheWorkout() async throws {
        let walk = sample(.workout, 30, at: at(5, 9), minutes: 30)
        func route(startingAt start: Date) -> [HealthSample] {
            WorkoutRoute.samples(route: UUID(), workout: nil, start: start, end: start, points: [
                RoutePoint(time: start, latitude: 45, longitude: 7, horizontalAccuracy: 4),
            ], source: "watch")
        }
        let database = try await database(with: [walk] + route(startingAt: at(5, 9, 1)) + route(startingAt: at(5, 8, 55)))
        #expect(try await database.route(of: walk).map(\.time) == [at(5, 9, 1)], "not the one that started before it")
    }

    @Test func upgradesAVersion1File() async throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = try SQLiteConnection(path: file.path)
        try old.execute("""
            CREATE TABLE samples (metric TEXT NOT NULL, start REAL NOT NULL, id BLOB NOT NULL, end REAL NOT NULL,
                                  value REAL NOT NULL, source TEXT, PRIMARY KEY (metric, start, id)) WITHOUT ROWID;
            CREATE UNIQUE INDEX samples_by_id ON samples (id);
            CREATE TABLE versions (id BLOB PRIMARY KEY, stream BLOB NOT NULL, sequence INTEGER NOT NULL,
                                   created REAL NOT NULL) WITHOUT ROWID;
            INSERT INTO samples VALUES ('stepCount', 0, x'00112233445566778899AABBCCDDEEFF', 60, 120, 'watch');
            PRAGMA user_version = 1;
            """)

        let database = try HealthDatabase(file: file)
        #expect(try await database.count(.stepCount) == 1)
        var run = sample(.workout, 45, at: at(4, 18))
        run.workout = Workout(activityType: 52)
        try await database.apply(batch(1, upserts: [run]))
        #expect(try await database.latest(.workout) == run)
        var version = 0
        try old.statement("PRAGMA user_version").forEachRow { version = $0.int(0) }
        #expect(version == HealthDatabase.schemaVersion)
    }

    @Test func upgradesAVersion2File() async throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = try SQLiteConnection(path: file.path)
        try old.execute("""
            CREATE TABLE samples (metric TEXT NOT NULL, start REAL NOT NULL, id BLOB NOT NULL, end REAL NOT NULL,
                                  value REAL NOT NULL, source TEXT, workout TEXT, PRIMARY KEY (metric, start, id)) WITHOUT ROWID;
            CREATE UNIQUE INDEX samples_by_id ON samples (id);
            CREATE TABLE versions (id BLOB PRIMARY KEY, stream BLOB NOT NULL, sequence INTEGER NOT NULL,
                                   created REAL NOT NULL) WITHOUT ROWID;
            INSERT INTO samples VALUES ('workout', 100, x'00000000000000000000000000000001', 1900, 30, 'watch', '{"activityType":37}');
            INSERT INTO samples VALUES ('appleStandHour', 0, x'00000000000000000000000000000002', 3600, 1, 'watch', NULL);
            INSERT INTO samples VALUES ('appleStandHour', 3600, x'00000000000000000000000000000003', 7200, 0, 'watch', NULL);
            INSERT INTO samples VALUES ('mindfulSession', 0, x'00000000000000000000000000000004', 600, 10, 'phone', NULL);
            PRAGMA user_version = 2;
            """)

        let database = try HealthDatabase(file: file)
        #expect(try await database.latest(.workout)?.workout == Workout(activityType: 37), "workout details carried over")
        let stood = try await database.samples(.appleStandHour, in: everything).map(\.value)
        #expect(stood == [0, 1], "stood is now HealthKit's 0, idle its 1")
        #expect(try await database.latest(.mindfulSession)?.value == 0, "a mindful session's time is its start and end")
        let firstHours = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 7200)
        #expect(try await database.rollups(of: .appleStandHour, by: .day, in: firstHours, calendar: calendar).map(\.value) == [1],
                "one hour stood")
        var version = 0
        try old.statement("PRAGMA user_version").forEachRow { version = $0.int(0) }
        #expect(version == HealthDatabase.schemaVersion)
    }

    /// Version 4 moves names and batch versions out of the rows. Everything the receiving rules remember
    /// must come across: which batch last touched each ID, tombstones, and where each sample is.
    @Test func upgradesAVersion3File() async throws {
        let file = temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = try SQLiteConnection(path: file.path)
        let created = at(1, 0).timeIntervalSince1970 + 0.000_4 // stored in seconds; compared in whole milliseconds
        let kept = sample(.heartRate, 60, at: at(3, 9), source: "com.apple.health.11111111-2222-3333-4444-555555555555")
        var moved = sample(.stepCount, 120, at: at(3, 10))
        moved.source = nil
        let deleted = UUID()
        try old.execute("""
            CREATE TABLE samples (metric TEXT NOT NULL, start REAL NOT NULL, id BLOB NOT NULL, end REAL NOT NULL,
                                  value REAL NOT NULL, source TEXT, details TEXT, PRIMARY KEY (metric, start, id)) WITHOUT ROWID;
            CREATE UNIQUE INDEX samples_by_id ON samples (id);
            CREATE TABLE versions (id BLOB PRIMARY KEY, stream BLOB NOT NULL, sequence INTEGER NOT NULL,
                                   created REAL NOT NULL) WITHOUT ROWID;
            PRAGMA user_version = 3;
            """)
        for (sample, source) in [(kept, SQLValue.text(kept.source)), (moved, .null)] {
            try old.statement("INSERT INTO samples VALUES ('\(sample.metric.rawValue)', ?, ?, ?, ?, ?, NULL)")
                .run(.date(sample.start), .uuid(sample.id), .date(sample.end), .double(sample.value), source)
        }
        for id in [kept.id, moved.id, deleted] {
            try old.statement("INSERT INTO versions VALUES (?, ?, 5, ?)").run(.uuid(id), .uuid(stream), .double(created))
        }

        let database = try HealthDatabase(file: file)
        #expect(database.upgradedFrom == 3)
        #expect(try HealthDatabase(file: file).upgradedFrom == nil, "already current")
        #expect(try HealthDatabase.inMemory().upgradedFrom == nil, "new")
        #expect(try await allSamples(in: database) == [kept.id: kept, moved.id: moved])

        var older = kept
        older.value = 99
        try await database.apply(batch(4, upserts: [older], createdAt: at(1, 0)))
        try await database.apply(batch(1, upserts: [sample(.heartRate, 1, at: at(3, 11), id: deleted)], createdAt: at(1, 0)))
        #expect(try await allSamples(in: database) == [kept.id: kept, moved.id: moved], "older versions and tombstones still lose")

        var later = moved
        later.start = at(3, 12)
        try await database.apply(batch(6, upserts: [later], deletions: [kept.id], createdAt: at(1, 0)))
        #expect(try await allSamples(in: database) == [moved.id: later], "a newer batch finds the old rows to replace and delete")

        var version = 0
        try old.statement("PRAGMA user_version").forEachRow { version = $0.int(0) }
        #expect(version == HealthDatabase.schemaVersion)
        var indexes = 0
        try old.statement("SELECT COUNT(*) FROM sqlite_schema WHERE name = 'samples_by_id'").forEachRow { indexes = $0.int(0) }
        #expect(indexes == 0)
    }

    /// Names are cached in memory. A batch that fails takes the names it added with it, and their numbers
    /// can be handed out again, so the cache must forget them too.
    @Test func aFailedBatchTakesItsNewNamesWithIt() async throws {
        let file = temporaryFile()
        let database = try HealthDatabase(file: file)
        let unreadable = sample(.heartRate, .nan, at: at(3, 9)) // NaN is stored as NULL, which `value` refuses
        await #expect(throws: (any Error).self) {
            try await database.apply(batch(1, upserts: [sample(.heartRate, 60, at: at(3, 8), source: "first"), unreadable]))
        }
        let second = sample(.heartRate, 61, at: at(3, 10), source: "second")
        let first = sample(.heartRate, 62, at: at(3, 11), source: "first")
        try await database.apply(batch(2, upserts: [second]))
        try await database.apply(batch(3, upserts: [first]))
        try await database.commit()
        #expect(try await allSamples(in: HealthDatabase(file: file)) == [second.id: second, first.id: first])
    }

    /// Batches with the same creation time are ordered by stream ID, whichever stream the database saw first.
    @Test func breaksTiesByStreamWhicheverArrivesFirst() async throws {
        let id = UUID()
        let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let high = UUID(uuidString: "F0000000-0000-0000-0000-000000000000")!
        let fromHigh = batch(7, upserts: [sample(.heartRate, 99, at: at(3, 9), id: id)], stream: high)
        let fromLow = batch(900, upserts: [sample(.heartRate, 60, at: at(3, 9), id: id)], stream: low)
        for order in [[fromHigh, fromLow], [fromLow, fromHigh]] {
            let database = try HealthDatabase.inMemory()
            for batch in order { try await database.apply(batch) }
            #expect(try await database.latest(.heartRate)?.value == 99)
        }
    }

    @Test func refusesAFileFromANewerVersion() throws {
        let file = temporaryFile()
        _ = try HealthDatabase(file: file)
        try SQLiteConnection(path: file.path).execute("PRAGMA user_version = 99")
        #expect(throws: HealthDatabase.OpenError.newerSchema(99)) { _ = try HealthDatabase(file: file) }
    }
}

@Suite struct SampleQueryTests {
    @Test func latestCountAndRange() async throws {
        let morning = sample(.heartRate, 58, at: at(3, 8))
        let noon = sample(.heartRate, 75, at: at(3, 12))
        let evening = sample(.heartRate, 64, at: at(3, 19))
        let database = try await database(with: [noon, evening, morning, sample(.stepCount, 100, at: at(3, 23))])

        #expect(try await database.latest(.heartRate) == evening)
        #expect(try await database.latest(.restingHeartRate) == nil)
        #expect(try await database.count(.heartRate) == 3)
        #expect(try await database.samples(.heartRate, in: DateInterval(start: at(3, 8), end: at(3, 19))) == [morning, noon])
    }

    @Test func boundsOfOneMetricAndOfEverything() async throws {
        #expect(try await HealthDatabase.inMemory().bounds() == nil)

        let database = try await database(with: [
            sample(.heartRate, 75, at: at(3, 12)),
            sample(.heartRate, 58, at: at(3, 8)),
            sample(.heartRate, 64, at: at(3, 19), minutes: 1),
            sample(.stepCount, 100, at: at(2, 7), minutes: 10),
            sample(.stepCount, 100, at: at(2, 9), minutes: 10),
        ])
        #expect(try await database.bounds(of: .heartRate) == DateInterval(start: at(3, 8), end: at(3, 19, 1)))
        #expect(try await database.bounds(of: .stepCount) == DateInterval(start: at(2, 7), end: at(2, 9, 10)))
        #expect(try await database.bounds(of: .restingHeartRate) == nil)
        #expect(try await database.bounds() == DateInterval(start: at(2, 7), end: at(3, 19, 1)))
    }
}

@Suite struct RollupTests {
    let threeDays = DateInterval(start: at(2, 0), end: at(5, 0))

    @Test func averagesReadingsPerDayInLocalTime() async throws {
        let database = try await database(with: [
            sample(.heartRate, 60, at: at(2, 23, 30)),
            sample(.heartRate, 80, at: at(2, 0, 10)),
            sample(.heartRate, 100, at: at(4, 0, 10)),
        ])
        let rollups = try await database.rollups(of: .heartRate, by: .day, in: threeDays, calendar: calendar)

        #expect(rollups.map(\.interval.start) == [at(2, 0), at(3, 0), at(4, 0)])
        #expect(rollups.map(\.value) == [70, nil, 100])
        #expect(rollups.map(\.count) == [2, 0, 1])
        #expect(rollups[0].minimum == 60 && rollups[0].maximum == 80)
    }

    @Test func countsStepsFromTwoDevicesOnce() async throws {
        let database = try await database(with: [
            // 9 am: both counted the same walk. The Watch saw a little more.
            sample(.stepCount, 400, at: at(3, 9, 0), source: "watch"),
            sample(.stepCount, 300, at: at(3, 9, 20), source: "watch"),
            sample(.stepCount, 650, at: at(3, 9, 5), source: "phone"),
            // 6 pm: only the phone, the Watch was charging.
            sample(.stepCount, 1_000, at: at(3, 18), source: "phone"),
        ])
        let rollups = try await database.rollups(of: .stepCount, by: .day, in: threeDays, calendar: calendar)

        #expect(rollups.map(\.value) == [nil, 1_700, nil])
        #expect(rollups[1].count == 4)
        #expect(rollups[1].minimum == nil)
    }

    /// One device's steps alone are all of its own, where combined keeps the higher count of each hour.
    @Test func countsOneSourcesStepsAlone() async throws {
        let database = try await database(with: [
            sample(.stepCount, 400, at: at(3, 9, 0), source: "watch"),
            sample(.stepCount, 300, at: at(3, 9, 20), source: "watch"),
            sample(.stepCount, 650, at: at(3, 9, 5), source: "phone"),
            sample(.stepCount, 1_000, at: at(3, 18), source: "phone"),
        ])
        func days(_ source: SourceChoice) async throws -> [Rollup] {
            try await database.rollups(of: .stepCount, by: .day, in: threeDays, source: source, calendar: calendar)
        }

        #expect(try await days(.only("watch")).map(\.value) == [nil, 700, nil])
        #expect(try await days(.only("watch"))[1].count == 2)
        #expect(try await days(.only("phone")).map(\.value) == [nil, 1_650, nil])
        // A source with nothing stored is no data, not everyone's.
        #expect(try await days(.only("ring")).map(\.value) == [nil, nil, nil])
        // Combined is what it was before there was a choice, and what you get without asking.
        #expect(try await days(.combined).map(\.value) == [nil, 1_700, nil])
        #expect(try await days(.combined) == database.rollups(of: .stepCount, by: .day, in: threeDays, calendar: calendar))

        // By the hour and by the week, one source's bars still add up to its day.
        let day = calendar.dateInterval(of: .day, for: at(3, 12))!
        let hours = try await database.rollups(of: .stepCount, by: .hour, in: day, source: .only("phone"), calendar: calendar)
        #expect(hours[9].value == 650 && hours[18].value == 1_000 && hours.compactMap(\.value).reduce(0, +) == 1_650)
        let week = try await database.rollups(of: .stepCount, by: .week, in: threeDays, source: .only("phone"), calendar: calendar)
        #expect(week.map(\.value) == [1_650])
    }

    /// A watch and a chest strap read the same heart differently; one alone is only its own readings.
    @Test func averagesOneSourcesReadingsAlone() async throws {
        let database = try await database(with: [
            sample(.heartRate, 60, at: at(2, 8), source: "watch"),
            sample(.heartRate, 80, at: at(2, 9), source: "watch"),
            sample(.heartRate, 100, at: at(2, 9), source: "strap"),
            sample(.heartRate, 120, at: at(4, 9), source: "strap"),
        ])
        func days(_ source: SourceChoice) async throws -> [Rollup] {
            try await database.rollups(of: .heartRate, by: .day, in: threeDays, source: source, calendar: calendar)
        }

        let watch = try await days(.only("watch"))
        #expect(watch.map(\.value) == [70, nil, nil])
        #expect(watch[0].count == 2 && watch[0].minimum == 60 && watch[0].maximum == 80)
        #expect(try await days(.only("strap")).map(\.value) == [100, nil, 120])
        #expect(try await days(.only("ring")).map(\.count) == [0, 0, 0])

        // Combined averages every reading, as before.
        let combined = try await days(.combined)
        #expect(combined.map(\.value) == [80, nil, 120])
        #expect(combined[0].count == 3 && combined[0].minimum == 60 && combined[0].maximum == 100)
        #expect(combined == (try await database.rollups(of: .heartRate, by: .day, in: threeDays, calendar: calendar)))
    }

    /// Logged entries, durations and occurrences follow the choice too.
    @Test func addsUpOneSourcesEntriesAlone() async throws {
        let database = try await database(with: [
            sample(.dietaryWater, 250, at: at(4, 9, 5), source: "water-app"),
            sample(.dietaryWater, 300, at: at(4, 9, 40), source: "food-app"),
            sample(.mindfulSession, 0, at: at(4, 7), minutes: 10, source: "calm"),
            sample(.mindfulSession, 0, at: at(4, 8), minutes: 5, source: "watch"),
            sample(.appleStandHour, 0, at: at(4, 9), minutes: 60, source: "watch"),
            sample(.appleStandHour, 0, at: at(4, 10), minutes: 60, source: "old-watch"),
        ])
        func day(_ metric: HealthMetric, _ source: SourceChoice) async throws -> Double? {
            try await database.rollups(of: metric, by: .day, in: DateInterval(start: at(4, 0), end: at(5, 0)),
                                       source: source, calendar: calendar)[0].value
        }

        #expect(try await day(.dietaryWater, .only("water-app")) == 250)
        #expect(try await day(.dietaryWater, .combined) == 550)
        #expect(try await day(.mindfulSession, .only("calm")) == 10)
        #expect(try await day(.mindfulSession, .combined) == 15)
        #expect(try await day(.appleStandHour, .only("old-watch")) == 1)
        #expect(try await day(.appleStandHour, .combined) == 2)
    }

    @Test func listsAMetricsSourcesWithNames() async throws {
        let watch = "com.apple.health.WATCH", oldWatch = "com.apple.health.OLDWATCH", phone = "com.apple.health.PHONE"
        var unknown = sample(.stepCount, 5, at: at(4, 9))
        unknown.source = nil
        let database = try await database(with: [
            sample(.stepCount, 100, at: at(3, 9), minutes: 10, source: watch),
            sample(.stepCount, 100, at: at(1, 9), minutes: 10, source: oldWatch),
            sample(.stepCount, 100, at: at(2, 9), source: phone),
            sample(.stepCount, 100, at: at(4, 9), minutes: 30, source: phone),
            sample(.stepCount, 100, at: at(3, 9), source: "com.ouraring.oura"),
            sample(.stepCount, 100, at: at(3, 9), source: "com.apple.Health"),
            unknown,
            // Apple Watches are distinguished from other Apple devices by heart rate variability samples,
            // not stand hours (which iPhones can also record).
            sample(.heartRateVariabilitySDNN, 40, at: at(3, 9), source: watch),
            sample(.heartRateVariabilitySDNN, 40, at: at(1, 9), source: oldWatch),
            sample(.appleStandHour, 0, at: at(3, 9), source: watch),
            sample(.appleStandHour, 1, at: at(1, 9), source: oldWatch),
            sample(.appleStandHour, 0, at: at(2, 9), source: phone),
            sample(.sleepAnalysis, Double(SleepStage.inBed.rawValue), at: at(2, 23), source: phone),
            sample(.heartRate, 60, at: at(3, 9), source: watch),
            sample(.heartRate, 60, at: at(3, 9), source: "com.polar.beat"),
        ])

        let steps = try await database.sources(of: .stepCount)
        // Entered by hand, then Apple's devices by name and most recent first, then apps. No entry for the sample without a source.
        #expect(steps.map(\.name) == ["Entered in Health", "Apple Watch", "Apple Watch 2", "Apple device", "Oura"])
        #expect(steps.map(\.id) == ["com.apple.Health", watch, oldWatch, phone, "com.ouraring.oura"])
        // The dates are those of this metric alone: the phone's steps, not its time in bed.
        #expect(steps[3].recorded == at(2, 9)...at(4, 9, 30))
        // Each metric has its own list.
        #expect(try await database.sources(of: .heartRate).map(\.name) == ["Apple Watch", "Beat"])
        #expect(try await database.sources(of: .bodyMass).isEmpty)
        // A source that only logged absent values (such as idle stand hours) would show an empty chart, so it is omitted.
        #expect(try await database.sources(of: .appleStandHour).map(\.name) == ["Apple Watch", "Apple device"])
        // Each listed source can be picked alone.
        for source in steps {
            let alone = try await database.rollups(of: .stepCount, by: .year, in: threeDays, source: .only(source.id), calendar: calendar)
            #expect(alone[0].value != nil)
        }
    }

    /// Water logged in two apps during the same hour represents two separate entries, so both sum rather than deduplicating by source.
    @Test func addsUpEntriesLoggedInDifferentApps() async throws {
        let database = try await database(with: [
            sample(.dietaryWater, 250, at: at(4, 9, 5), source: "water-app"),
            sample(.dietaryWater, 300, at: at(4, 9, 40), source: "food-app"),
        ])
        let today = try await database.today(.dietaryWater, now: at(4, 12), calendar: calendar)
        #expect(today.value == 550 && today.count == 2)

        let (hours, day) = try await hourlyBars(of: .dietaryWater, on: calendar.dateInterval(of: .day, for: at(4, 12))!,
                                                in: database, calendar: calendar)
        #expect(hours[9].value == 550 && day == 550)
        let week = try await database.rollups(of: .dietaryWater, by: .week, in: threeDays, calendar: calendar)
        #expect(week.map(\.value) == [550])
    }

    @Test func todaySoFar() async throws {
        let database = try await database(with: [
            sample(.stepCount, 500, at: at(3, 23)),
            sample(.stepCount, 200, at: at(4, 0, 30)),
            sample(.stepCount, 300, at: at(4, 8)),
            sample(.heartRate, 60, at: at(4, 7)),
            sample(.heartRate, 80, at: at(4, 8)),
        ])
        let now = at(4, 9, 30)

        #expect(try await database.today(.stepCount, now: now, calendar: calendar).value == 500)
        #expect(try await database.today(.heartRate, now: now, calendar: calendar).value == 70)
        #expect(try await database.today(.restingHeartRate, now: now, calendar: calendar).value == nil)
    }

    /// Lord Howe Island moves its clocks by half an hour, so 4 October 2026 is 23.5 hours long.
    @Test func keepsDailyTotalsInsideTheirDayAcrossHalfHourShifts() async throws {
        var lordHowe = Calendar(identifier: .gregorian)
        lordHowe.timeZone = TimeZone(identifier: "Australia/Lord_Howe")!
        let fifth = lordHowe.date(from: DateComponents(year: 2026, month: 10, day: 5))!
        let database = try await database(with: [sample(.stepCount, 100, at: fifth.addingTimeInterval(600))])

        let both = DateInterval(start: lordHowe.date(byAdding: .day, value: -1, to: fifth)!,
                                end: lordHowe.date(byAdding: .day, value: 1, to: fifth)!)
        #expect(try await database.rollups(of: .stepCount, by: .day, in: both, calendar: lordHowe).map(\.value) == [nil, 100])
    }

    /// A month's total must equal the sum of its daily totals, even across half-hour DST transitions like Lord Howe Island.
    @Test func monthlyTotalMatchesItsDailyTotalsAcrossHalfHourShifts() async throws {
        var lordHowe = Calendar(identifier: .gregorian)
        lordHowe.timeZone = TimeZone(identifier: "Australia/Lord_Howe")!
        func at(_ hour: Int, _ minute: Int) -> Date {
            lordHowe.date(from: DateComponents(year: 2026, month: 10, day: 5, hour: hour, minute: minute))!
        }
        let database = try await database(with: [
            sample(.stepCount, 100, at: at(3, 10), source: "watch"),
            sample(.stepCount, 100, at: at(3, 40), source: "phone"),
        ])
        let october = lordHowe.dateInterval(of: .month, for: at(3, 10))!

        let days = try await database.rollups(of: .stepCount, by: .day, in: october, calendar: lordHowe)
        let month = try await database.rollups(of: .stepCount, by: .month, in: october, calendar: lordHowe)
        #expect(days.compactMap(\.value).reduce(0, +) == 100)
        #expect(month.map(\.value) == [100])
    }

    /// The day's hourly bars, checked against its daily total.
    private func hourlyBars(of metric: HealthMetric, on day: DateInterval, in database: HealthDatabase,
                       calendar: Calendar) async throws -> (hours: [Rollup], day: Double?) {
        let hours = try await database.rollups(of: metric, by: .hour, in: day, calendar: calendar)
        let total = try await database.rollups(of: metric, by: .day, in: day, calendar: calendar)
        #expect(hours.first?.interval.start == day.start && hours.last?.interval.end == day.end)
        #expect(hours.compactMap(\.value).reduce(0, +) == total[0].value ?? 0)
        #expect(hours.map(\.count).reduce(0, +) == total[0].count)
        return (hours, total[0].value)
    }

    @Test func hourlyTotalsAddUpToTheDay() async throws {
        let database = try await database(with: [
            sample(.stepCount, 400, at: at(3, 9, 0), source: "watch"),
            sample(.stepCount, 300, at: at(3, 9, 20), source: "watch"),
            sample(.stepCount, 650, at: at(3, 9, 5), source: "phone"),
            sample(.stepCount, 1_000, at: at(3, 18), source: "phone"),
            sample(.stepCount, 5, at: at(3, 23, 59), source: "phone"),
        ])
        let (hours, day) = try await hourlyBars(of: .stepCount, on: calendar.dateInterval(of: .day, for: at(3, 0))!,
                                                in: database, calendar: calendar)

        #expect(hours.count == 24)
        #expect(hours[9].interval == DateInterval(start: at(3, 9), end: at(3, 10)))
        #expect(hours[9].value == 700 && hours[9].count == 3)
        #expect(hours[18].value == 1_000 && hours[23].value == 5 && hours[10].value == nil)
        #expect(day == 1_705)
    }

    /// Eastern Time clocks go back on 1 November 2026, so the day has 25 hours and 1 am happens twice.
    @Test func hourlyTotalsAddUpToTheDayWhenTheClocksGoBack() async throws {
        let first = calendar.dateInterval(of: .day, for: at(1, 12))!
        func hour(_ elapsed: Double) -> Date { first.start.addingTimeInterval(elapsed * 3_600) }
        let database = try await database(with: [
            sample(.stepCount, 100, at: hour(1.5), source: "watch"),   // the first 1:30
            sample(.stepCount, 100, at: hour(2.5), source: "phone"),   // the second 1:30
            sample(.stepCount, 40, at: hour(24.5), source: "phone"),   // 11:30 pm
        ])
        let (hours, day) = try await hourlyBars(of: .stepCount, on: first, in: database, calendar: calendar)

        #expect(first.duration == 25 * 3_600)
        #expect(hours.count == 25)
        #expect(hours.map(\.value)[1...2] == [100, 100])
        #expect(hours[24].value == 40)
        #expect(day == 240)
    }

    /// Lord Howe's clocks jump from 2:00 to 2:30 on 4 October 2026, so the day is 23.5 hours
    /// and its last hour is 30 minutes. By the clock both walks below fall in "3 am" and would
    /// count once; counted from midnight they are separate hours, as in the daily total.
    @Test func hourlyTotalsAddUpToTheDayAcrossHalfHourShifts() async throws {
        var lordHowe = Calendar(identifier: .gregorian)
        lordHowe.timeZone = TimeZone(identifier: "Australia/Lord_Howe")!
        func at(_ hour: Int, _ minute: Int) -> Date {
            lordHowe.date(from: DateComponents(year: 2026, month: 10, day: 4, hour: hour, minute: minute))!
        }
        let database = try await database(with: [
            sample(.stepCount, 100, at: at(3, 10), source: "watch"),
            sample(.stepCount, 100, at: at(3, 40), source: "phone"),
            sample(.stepCount, 7, at: at(23, 45), source: "phone"),
        ])
        let fourth = lordHowe.dateInterval(of: .day, for: at(12, 0))!
        let (hours, day) = try await hourlyBars(of: .stepCount, on: fourth, in: database, calendar: lordHowe)

        #expect(hours.count == 24)
        #expect(hours.last?.interval.duration == 1_800)
        #expect(hours.last?.value == 7)
        #expect(day == 207)
    }

    @Test func hourlyReadings() async throws {
        let database = try await database(with: [
            sample(.heartRate, 60, at: at(3, 9, 5)),
            sample(.heartRate, 90, at: at(3, 9, 30)),
            sample(.heartRate, 75, at: at(3, 9, 55)),
            sample(.heartRate, 50, at: at(3, 10, 0)),
        ])
        let hours = try await database.rollups(of: .heartRate, by: .hour,
                                               in: DateInterval(start: at(3, 9, 15), end: at(3, 11)), calendar: calendar)

        #expect(hours.map(\.interval.start) == [at(3, 9), at(3, 10)])
        #expect(hours[0].value == 75 && hours[0].minimum == 60 && hours[0].maximum == 90 && hours[0].count == 3)
        #expect(hours[1].value == 50 && hours[1].count == 1)
    }

    @Test func groupsByWeekMonthAndYear() async throws {
        let database = try await database(with: [
            sample(.stepCount, 10, at: at(1, 12)),   // Sunday: still the week of 26 October
            sample(.stepCount, 20, at: at(2, 12)),   // Monday
            sample(.stepCount, 30, at: at(30, 12)),
            sample(.stepCount, 40, at: calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12))!),
        ])
        let november = calendar.dateInterval(of: .month, for: at(10, 0))!

        let weeks = try await database.rollups(of: .stepCount, by: .week, in: november, calendar: calendar)
        #expect(weeks.count == 6)
        #expect(weeks.first?.interval.start == calendar.date(from: DateComponents(year: 2026, month: 10, day: 26)))
        #expect(weeks.map(\.value) == [10, 20, nil, nil, nil, 70])

        let months = try await database.rollups(of: .stepCount, by: .month, in: DateInterval(start: at(1, 0), end: at(30, 0)), calendar: calendar)
        #expect(months.map(\.value) == [60])

        let year = calendar.dateInterval(of: .year, for: at(1, 0))!
        let years = try await database.rollups(of: .stepCount, by: .year, in: year, calendar: calendar)
        #expect(years.map(\.value) == [100])
    }
}

@Suite struct CategoryRollupTests {
    let day = DateInterval(start: at(3, 0), end: at(4, 0))

    @Test func addsUpMinutesForDurations() async throws {
        let database = try await database(with: [
            sample(.mindfulSession, 0, at: at(3, 8), minutes: 10, source: "phone"),
            sample(.mindfulSession, 0, at: at(3, 8, 30), minutes: 5, source: "phone"),
            // A session in another app in the same hour is another session: it counts too.
            sample(.mindfulSession, 0, at: at(3, 8, 45), minutes: 9, source: "watch"),
            sample(.mindfulSession, 0, at: at(3, 21), minutes: 20, source: "watch"),
        ])
        let rollup = try await database.rollups(of: .mindfulSession, by: .day, in: day, calendar: calendar)[0]
        #expect(rollup.value == 44)
        #expect(rollup.minimum == nil && rollup.maximum == nil)
        #expect(try await database.rollups(of: .mindfulSession, by: .hour, in: day, calendar: calendar)[8].value == 24)
    }

    @Test func countsOccurrencesButNotOnesMarkedAbsent() async throws {
        let database = try await database(with: [
            sample(.headache, 3, at: at(3, 9), source: "phone"),          // moderate
            sample(.headache, 1, at: at(3, 13), source: "phone"),         // not present
            sample(.headache, 4, at: at(3, 18), source: "phone"),         // severe
            sample(.headache, 2, at: at(3, 18, 5), source: "symptoms"),   // logged in another app: entries all count
            sample(.appleStandHour, 0, at: at(3, 10), minutes: 60),       // stood
            sample(.appleStandHour, 1, at: at(3, 11), minutes: 60),       // idle
            sample(.appleStandHour, 0, at: at(3, 12), minutes: 60),
        ])
        #expect(try await database.rollups(of: .headache, by: .day, in: day, calendar: calendar)[0].value == 3)
        let standing = try await database.rollups(of: .appleStandHour, by: .day, in: day, calendar: calendar)[0]
        #expect(standing.value == 2 && standing.count == 2)
    }

    @Test func listsTheMetricsThatHaveData() async throws {
        #expect(try await HealthDatabase.inMemory().metricsWithData().isEmpty)
        let future = HealthMetric(rawValue: "aaaFutureMetric")
        let database = try await database(with: [
            sample(.sleepAnalysis, 3, at: at(3, 1)), sample(.stepCount, 10, at: at(3, 9)), sample(.stepCount, 20, at: at(3, 10)),
            sample(.bodyTemperature, 36.6, at: at(3, 7)), sample(.headache, 2, at: at(3, 8)), sample(future, 1, at: at(3, 9)),
        ])
        #expect(try await database.metricsWithData() == [.stepCount, .sleepAnalysis, .headache, .bodyTemperature, future],
                "catalogue order, unknown ones last")
    }

    @Test func listsMedicationsAndFollowsTheirChanges() async throws {
        let ibuprofen = Medication(conceptIdentifier: "b", name: "Ibuprofen", form: "tablet", isArchived: false, hasSchedule: false)
        let insulin = Medication(conceptIdentifier: "a", name: "Insulin", nickname: "Morning pen", form: "injection",
                                 isArchived: false, hasSchedule: true)
        func listed(_ medication: Medication) -> HealthSample {
            HealthSample(id: medication.sampleID, metric: .medication, start: at(4, 12), end: at(4, 12), value: 0,
                         medication: medication)
        }
        var dose = sample(.medicationDoseEvent, 1, at: at(3, 9))
        dose.medicationDose = MedicationDose(medication: "a", status: "taken", quantity: 1, unit: "count")
        let database = try await database(with: [listed(insulin), listed(ibuprofen), dose])
        #expect(try await database.medications() == [ibuprofen, insulin])
        #expect(try await database.latest(.medicationDoseEvent) == dose)

        var archived = ibuprofen
        archived.isArchived = true
        try await database.apply(batch(2, upserts: [listed(archived)], deletions: [insulin.sampleID], createdAt: at(4, 0)))
        #expect(try await database.medications() == [archived], "archiving replaces, leaving the list deletes")
        #expect(try await database.bounds() == DateInterval(start: at(3, 9), end: at(3, 9)), "the list's read times aren't data")
    }
}

@Suite struct SleepTests {
    let twoDays = DateInterval(start: at(3, 0), end: at(5, 0))

    @Test func countsANightForTheDayYouWakeUp() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.inBed.rawValue), at: at(2, 22, 30), minutes: 510),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 240),
            sample(.sleepAnalysis, Double(SleepStage.awake.rawValue), at: at(3, 3), minutes: 15),
            sample(.sleepAnalysis, Double(SleepStage.deep.rawValue), at: at(3, 3, 15), minutes: 60),
            sample(.sleepAnalysis, Double(SleepStage.rem.rawValue), at: at(3, 4, 15), minutes: 120),
            // A nap on the 4th.
            sample(.sleepAnalysis, Double(SleepStage.asleepUnspecified.rawValue), at: at(4, 14), minutes: 30),
        ])
        let nights = try await database.sleep(by: .day, in: twoDays, calendar: calendar)

        #expect(nights.map(\.nights) == [1, 1])
        #expect(nights[0].durations == [.inBed: minutes(510), .core: minutes(240), .awake: minutes(15), .deep: minutes(60), .rem: minutes(120)])
        #expect(nights[0].asleep == minutes(420))
        #expect(nights[1].asleep == minutes(30))

        let rollups = try await database.rollups(of: .sleepAnalysis, by: .week, in: twoDays, calendar: calendar)
        #expect(rollups.map(\.value) == [minutes(225)])
        #expect(rollups.map(\.count) == [2])
        #expect(rollups[0].minimum == minutes(30) && rollups[0].maximum == minutes(420))
    }

    /// Santiago's clocks go back at midnight on 4 April 2026, repeating 23:00 to midnight.
    @Test func usesTheLocalSixPMCutoffAcrossClockChanges() async throws {
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago")!
        let start = santiago.date(from: DateComponents(year: 2026, month: 4, day: 4, hour: 18, minute: 30))!
        let database = try await database(with: [sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: start, minutes: 60)])

        let fifth = santiago.dateInterval(of: .day, for: start.addingTimeInterval(86_400))!
        #expect(try await database.sleep(by: .day, in: fifth, calendar: santiago).map(\.nights) == [1])
    }

    /// Overlapping sleep samples from the same source must not be double-counted.
    @Test func countsOverlapsWithinASourceOnce() async throws {
        let start = at(2, 23)
        func stage(_ stage: SleepStage, from: Double, to: Double) -> HealthSample {
            sample(.sleepAnalysis, Double(stage.rawValue), at: start.addingTimeInterval(minutes(from)),
                   minutes: to - from, source: "sleep-app")
        }
        let database = try await database(with: [
            stage(.inBed, from: -30, to: 480),
            stage(.inBed, from: 0, to: 500),               // a second, overlapping time in bed
            stage(.asleepUnspecified, from: 0, to: 480),   // asleep all night...
            stage(.asleepUnspecified, from: 60, to: 120),  // ...a duplicate inside it...
            stage(.deep, from: 120, to: 180),              // ...a detailed stage inside it...
            stage(.awake, from: 300, to: 315),             // ...and a moment awake.
        ])
        let night = try #require(try await database.sleep(by: .day, in: twoDays, calendar: calendar).first)

        #expect(night.durations == [.inBed: minutes(530), .asleepUnspecified: minutes(405),
                                    .deep: minutes(60), .awake: minutes(15)])
        #expect(night.asleep == minutes(465))
    }

    @Test func countsOneSourceAlone() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.inBed.rawValue), at: at(2, 23), minutes: 480, source: "phone"),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23, 15), minutes: 400, source: "watch"),
            sample(.sleepAnalysis, Double(SleepStage.asleepUnspecified.rawValue), at: at(2, 23), minutes: 300, source: "sleep-app"),
            // A night only the sleep app recorded.
            sample(.sleepAnalysis, Double(SleepStage.asleepUnspecified.rawValue), at: at(3, 23), minutes: 60, source: "sleep-app"),
        ])
        let nights = try await database.sleep(by: .day, in: twoDays, source: .only("watch"), calendar: calendar)

        #expect(nights.map(\.nights) == [1, 0])
        #expect(nights[0].durations == [.core: minutes(400)])
        #expect(try await database.sleepSegments(wakingOn: at(3, 12), source: .only("watch"), calendar: calendar)
            == [SleepSegment(start: at(2, 23, 15), end: at(3, 5, 55), stage: .core)])
        #expect(try await database.sleepSegments(wakingOn: at(4, 12), source: .only("watch"), calendar: calendar).isEmpty)
        #expect(try await database.sleep(by: .day, in: twoDays, source: .only("phone"), calendar: calendar)[0].durations
            == [.inBed: minutes(480)])
    }

    /// Combines sleep sources with Apple Health priority: the Watch's stages take precedence, while a
    /// third-party app fills uncovered gaps and supplies time in bed when the Watch does not record it.
    @Test func combinesSourcesTheWayHealthDoes() async throws {
        let watch = "com.apple.health.WATCH001", app = "com.neybox.Pillow"
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 120, source: watch),
            sample(.sleepAnalysis, Double(SleepStage.awake.rawValue), at: at(3, 1), minutes: 10, source: watch),
            sample(.sleepAnalysis, Double(SleepStage.deep.rawValue), at: at(3, 1, 10), minutes: 50, source: watch),
            // The Watch's gap from 2:00 to 2:10, then plain "asleep".
            sample(.sleepAnalysis, Double(SleepStage.asleepUnspecified.rawValue), at: at(3, 2, 10), minutes: 50, source: watch),
            // The app says asleep all night with more sleep than the Watch, and in bed around it.
            sample(.sleepAnalysis, Double(SleepStage.inBed.rawValue), at: at(2, 22, 30), minutes: 300, source: app),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 22, 40), minutes: 260, source: app),
        ])
        let night = try #require(try await database.sleep(by: .day, in: twoDays, calendar: calendar).first)

        // Apple's device ranks first even though the app logged more total sleep: the app fills 22:40 to 23:00 and the gap,
        // without overriding the Watch's 10 minutes awake.
        #expect(night.nights == 1)
        #expect(night.durations == [.inBed: minutes(300), .core: minutes(120 + 20 + 10), .awake: minutes(10),
                                    .deep: minutes(50), .asleepUnspecified: minutes(50)])
        let segments = try await database.sleepSegments(wakingOn: at(3, 12), calendar: calendar)
        #expect(segments.map(\.stage) == [.core, .awake, .deep, .core, .asleepUnspecified])
        #expect(segments[0] == SleepSegment(start: at(2, 22, 40), end: at(3, 1), stage: .core))
        #expect(segments[3] == SleepSegment(start: at(3, 2), end: at(3, 2, 10), stage: .core))

        var added: [SleepStage: TimeInterval] = [:]
        for segment in segments { added[segment.stage, default: 0] += segment.end.timeIntervalSince(segment.start) }
        #expect(added == night.durations.filter { $0.key != .inBed })
        let rollup = try #require(try await database.rollups(of: .sleepAnalysis, by: .day, in: twoDays, calendar: calendar).first)
        #expect(rollup.value == night.asleep)
    }

    /// Among Apple devices, detailed sleep stages take precedence over a longer unspecified "asleep" span from another device.
    @Test func ranksAppleSourcesWithStagesFirst() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.asleepUnspecified.rawValue), at: at(2, 22), minutes: 540,
                   source: "com.apple.health.PHONE"),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 200, source: "com.apple.health.WATCH"),
            sample(.sleepAnalysis, Double(SleepStage.awake.rawValue), at: at(3, 2, 20), minutes: 10, source: "com.apple.health.WATCH"),
            sample(.sleepAnalysis, Double(SleepStage.rem.rawValue), at: at(3, 2, 30), minutes: 90, source: "com.apple.health.WATCH"),
        ])
        let night = try #require(try await database.sleep(by: .day, in: twoDays, calendar: calendar).first)

        // The Watch keeps its stages and its awake time; the phone only fills 22:00 to 23:00 and 4:00 to 7:00.
        #expect(night.durations == [.core: minutes(200), .awake: minutes(10), .rem: minutes(90),
                                    .asleepUnspecified: minutes(60 + 180)])
    }

    /// Time in bed averages must count only nights that actually recorded in-bed samples.
    @Test func countsNightsWithTimeInBed() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.inBed.rawValue), at: at(2, 22, 30), minutes: 500, source: "app"),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 420, source: "watch"),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(3, 23), minutes: 400, source: "watch"),
        ])
        let nights = try await database.sleep(by: .day, in: twoDays, calendar: calendar)

        #expect(nights.map(\.nights) == [1, 1])
        #expect(nights.map(\.nightsInBed) == [1, 0])
    }

    @Test func listsSleepSourcesWithNames() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.rem.rawValue), at: at(1, 23), source: "com.apple.health.AAAA"),
            sample(.sleepAnalysis, Double(SleepStage.inBed.rawValue), at: at(2, 23), source: "com.apple.health.BBBB"),
            sample(.sleepAnalysis, Double(SleepStage.deep.rawValue), at: at(2, 23), minutes: 30, source: "com.apple.health.CCCC"),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), source: "com.neybox.Pillow"),
            sample(.sleepAnalysis, Double(SleepStage.asleepUnspecified.rawValue), at: at(2, 23), source: "com.whoop.iphone"),
            sample(.stepCount, 10, at: at(3, 9), source: "com.example.steps"),
        ])
        let sources = try await database.sources(of: .sleepAnalysis)
        // The most recently used watch is "Apple Watch" and earlier ones are numbered. A device that only
        // recorded time in bed is omitted since selecting it alone shows zero sleep.
        #expect(sources.map(\.name) == ["Apple Watch", "Apple Watch 2", "Pillow", "Whoop"])
        #expect(sources.map(\.id).prefix(2) == ["com.apple.health.CCCC", "com.apple.health.AAAA"])
        #expect(sources[0].recorded == at(2, 23)...at(2, 23, 30))
        #expect(SampleSource.name(for: "com.apple.Health", watch: false) == "Entered in Health")
        #expect(SampleSource.name(for: "com.apple.health.BBBB", watch: false) == "Apple device")
    }

    /// An Apple source keeps the same display name across all metrics: an iPhone recording unspecified "asleep"
    /// stays "Apple device", while a watch without staged sleep is still identified by heart rate variability.
    @Test func namesAnAppleSourceTheSameOnEveryList() async throws {
        let watch = "com.apple.health.WATCH", oldWatch = "com.apple.health.OLDWATCH", phone = "com.apple.health.PHONE"
        let asleep = Double(SleepStage.asleepUnspecified.rawValue)
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(3, 23), source: watch),
            sample(.sleepAnalysis, asleep, at: at(1, 23), source: oldWatch),
            sample(.heartRateVariabilitySDNN, 40, at: at(1, 9), source: oldWatch),
            sample(.sleepAnalysis, asleep, at: at(2, 23), source: phone),
            sample(.stepCount, 100, at: at(3, 9), source: watch),
            sample(.stepCount, 100, at: at(1, 9), source: oldWatch),
            sample(.stepCount, 100, at: at(2, 9), source: phone),
        ])
        let names = ["Apple Watch": watch, "Apple Watch 2": oldWatch, "Apple device": phone]
        for metric in [HealthMetric.sleepAnalysis, .stepCount] {
            let sources = try await database.sources(of: metric)
            #expect(Dictionary(uniqueKeysWithValues: sources.map { ($0.name, $0.id) }) == names)
        }
    }

    /// Samples with a nil source must not match `.only("")` for sleep or any other metric.
    @Test func samplesWithoutASourceCantBePickedAlone() async throws {
        var unknown = sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 420)
        unknown.source = nil
        var steps = sample(.stepCount, 100, at: at(3, 9))
        steps.source = nil
        let database = try await database(with: [unknown, steps])

        #expect(try await database.sleep(by: .day, in: twoDays, calendar: calendar).map(\.nights) == [1, 0])
        #expect(try await database.sleep(by: .day, in: twoDays, source: .only(""), calendar: calendar).map(\.nights) == [0, 0])
        #expect(try await database.sleepSegments(wakingOn: at(3, 12), source: .only(""), calendar: calendar).isEmpty)
        for metric in [HealthMetric.sleepAnalysis, .stepCount] {
            let alone = try await database.rollups(of: metric, by: .day, in: twoDays, source: .only(""), calendar: calendar)
            #expect(alone.map(\.value) == [nil, nil])
            #expect(try await database.rollups(of: metric, by: .day, in: twoDays, calendar: calendar).map(\.count) == [1, 0])
            #expect(try await database.sources(of: metric).isEmpty)
        }
    }

    /// The night's segments must add up to what `sleep(by:)` reports for it.
    @Test func segmentsAddUpToTheNight() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.inBed.rawValue), at: at(2, 22, 30), minutes: 510),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 240),
            sample(.sleepAnalysis, Double(SleepStage.awake.rawValue), at: at(3, 3), minutes: 15),
            sample(.sleepAnalysis, Double(SleepStage.deep.rawValue), at: at(3, 3, 15), minutes: 60),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(3, 4, 15), minutes: 30),
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(3, 4, 45), minutes: 30),
            sample(.sleepAnalysis, Double(SleepStage.rem.rawValue), at: at(3, 5, 15), minutes: 120),
            // A nap on the 3rd belongs to the same night.
            sample(.sleepAnalysis, Double(SleepStage.asleepUnspecified.rawValue), at: at(3, 14), minutes: 30),
            // The next night, which must not leak in.
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(3, 23), minutes: 60),
        ])
        let segments = try await database.sleepSegments(wakingOn: at(3, 8), calendar: calendar)
        let night = try #require(try await database.sleep(by: .day, in: twoDays, calendar: calendar).first)

        var durations: [SleepStage: TimeInterval] = [:]
        for segment in segments { durations[segment.stage, default: 0] += segment.end.timeIntervalSince(segment.start) }
        #expect(durations == night.durations.filter { $0.key != .inBed })
        #expect(zip(segments, segments.dropFirst()).allSatisfy { $0.end <= $1.start && !($0.end == $1.start && $0.stage == $1.stage) })
        // The two back-to-back core samples become one segment.
        #expect(segments.map(\.stage) == [.core, .awake, .deep, .core, .rem, .asleepUnspecified])
        #expect(segments[3] == SleepSegment(start: at(3, 4, 15), end: at(3, 5, 15), stage: .core))
    }

    @Test func segmentsResolveOverlapsLikeTheTotals() async throws {
        let start = at(2, 23)
        func stage(_ stage: SleepStage, from: Double, to: Double) -> HealthSample {
            sample(.sleepAnalysis, Double(stage.rawValue), at: start.addingTimeInterval(minutes(from)),
                   minutes: to - from, source: "sleep-app")
        }
        func segment(_ stage: SleepStage, from: Double, to: Double) -> SleepSegment {
            SleepSegment(start: start.addingTimeInterval(minutes(from)), end: start.addingTimeInterval(minutes(to)), stage: stage)
        }
        let database = try await database(with: [
            stage(.inBed, from: -30, to: 500),
            stage(.asleepUnspecified, from: 0, to: 480),
            stage(.asleepUnspecified, from: 60, to: 120),
            stage(.deep, from: 120, to: 180),
            stage(.awake, from: 300, to: 315),
        ])

        #expect(try await database.sleepSegments(wakingOn: at(3, 0), calendar: calendar) == [
            segment(.asleepUnspecified, from: 0, to: 120),
            segment(.deep, from: 120, to: 180),
            segment(.asleepUnspecified, from: 180, to: 300),
            segment(.awake, from: 300, to: 315),
            segment(.asleepUnspecified, from: 315, to: 480),
        ])
    }

    /// Two sources with exactly as much sleep: every query must rank them the same way, so the same one wins where they overlap.
    @Test func breaksSourceTiesTheSameWayEveryTime() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 300, source: "phone"),
            sample(.sleepAnalysis, Double(SleepStage.deep.rawValue), at: at(2, 23, 30), minutes: 300, source: "watch"),
        ])
        for _ in 0..<5 {
            #expect(try await database.sleepSegments(wakingOn: at(3, 8), calendar: calendar).map(\.stage) == [.core, .deep])
            #expect(try await database.sleep(by: .day, in: twoDays, calendar: calendar).first?.durations
                == [.core: minutes(30), .deep: minutes(300)])
        }
    }

    @Test func noSegmentsWithoutANight() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 60),
        ])
        #expect(try await database.sleepSegments(wakingOn: at(4, 8), calendar: calendar) == [])
        #expect(try await HealthDatabase.inMemory().sleepSegments(wakingOn: at(3, 8), calendar: calendar) == [])
    }

    /// A night is filed under the midnight it wakes up on; hourly bars must not pick it up there.
    @Test func sleepByTheHourIsEmpty() async throws {
        let database = try await database(with: [
            sample(.sleepAnalysis, Double(SleepStage.core.rawValue), at: at(2, 23), minutes: 480),
        ])
        let third = calendar.dateInterval(of: .day, for: at(3, 0))!

        let rollups = try await database.rollups(of: .sleepAnalysis, by: .hour, in: third, calendar: calendar)
        #expect(rollups.count == 24)
        #expect(rollups.allSatisfy { $0.count == 0 && $0.value == nil })
        let sleep = try await database.sleep(by: .hour, in: third, calendar: calendar)
        #expect(sleep.count == 24 && sleep.allSatisfy { $0.nights == 0 })
        #expect(try await database.sleep(by: .day, in: third, calendar: calendar).map(\.nights) == [1])
    }
}

/// A small deterministic generator, so a failing shuffle can be replayed.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}


/// A paired device gone wrong could date a batch years ahead, and by the receiving rules it would beat every later
/// batch and every repair for good. Its version is taken as no more than a day ahead of this device's clock.
@Test func aBatchDatedFarAheadDoesNotBeatLaterOnesForGood() async throws {
    let database = try HealthDatabase.inMemory()
    let id = UUID(), received = at(1, 0)
    func value() async throws -> [Double] { try await database.samples(.heartRate, in: everything).map(\.value) }
    try await database.apply(batch(1, upserts: [sample(.heartRate, 60, at: at(1, 0), id: id)],
                                   createdAt: received.addingTimeInterval(10 * 365 * 86_400)), receivedAt: received)
    let later = received.addingTimeInterval(2 * 86_400)
    try await database.apply(batch(2, upserts: [sample(.heartRate, 70, at: at(1, 0), id: id)], createdAt: later), receivedAt: later)
    #expect(try await value() == [70])
    // A batch dated within a day ahead keeps its own version, whenever it arrives: clocks differ a little.
    try await database.apply(batch(3, upserts: [sample(.heartRate, 80, at: at(1, 0), id: id)],
                                   createdAt: later.addingTimeInterval(3_600)), receivedAt: later)
    try await database.apply(batch(4, upserts: [sample(.heartRate, 75, at: at(1, 0), id: id)],
                                   createdAt: later.addingTimeInterval(1_800)), receivedAt: later.addingTimeInterval(7_200))
    #expect(try await value() == [80])
}
