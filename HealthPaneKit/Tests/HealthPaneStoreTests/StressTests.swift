import Foundation
import Testing
import HealthPaneSecurity
import HealthPaneSync
@testable import HealthPaneStore
#if canImport(Darwin)
import Darwin
#endif

/// Runs the real sync pipeline on disk with a lot of made-up Health data and prints what each stage costs:
/// time, samples per second, peak memory and bytes on disk. Skipped unless `HEALTHPANE_STRESS=1`.
///
/// Serialized, so the stages' times and memory aren't shared with each other.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HEALTHPANE_STRESS"] == "1"))
struct StressTests {
    /// How many samples the history has: `HEALTHPANE_STRESS_SAMPLES`, or a million.
    static let sampleCount = ProcessInfo.processInfo.environment["HEALTHPANE_STRESS_SAMPLES"].flatMap(Int.init) ?? 1_000_000

    /// iPhone → outbox → envelope folder → inbox → database, then the dashboard's queries, then the edge cases.
    @Test func pipeline() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = SyntheticHealth(total: Self.sampleCount, phase: .history)
        let total = history.historyTotal
        var report = Report("Pipeline: \(total.formatted()) samples")

        // The iPhone's side: read every metric page by page, seal each page into the outbox, then send.
        let envelopes = try EnvelopeFolder(directory: folder.appending("envelopes"))
        let outbox = try Outbox(directory: folder.appending("outbox"))
        let state = try SyncState(file: folder.appending("state.json"))
        let engine = SyncEngine(source: history, outbox: outbox, state: state, transport: envelopes,
                                sealer: Keys.sealer, metrics: SyntheticHealth.metrics)
        let batches = try await report.stage("iPhone: read, encode and seal into the outbox", samples: total) {
            try await engine.collect()
        }
        report.size("outbox after reading everything", of: folder.appending("outbox"))
        let sent = await report.stage("iPhone: send the outbox to the Mac's folder", samples: total) { await engine.flush() }
        #expect(sent.error == nil && sent.sent == batches)
        let envelopeBytes = report.size("envelopes received by the Mac", of: folder.appending("envelopes"))
        report.line("batches", "\(batches.formatted())")
        report.line("envelope bytes per sample", "\(envelopeBytes / max(total, 1))")
        // Kept to resend later, as an iPhone does when a receipt is lost.
        let resent = try await envelopes.pull(after: nil).envelopes.prefix(20)

        // The Mac's side, stopped halfway as if the app quit, then started again.
        let databaseFile = folder.appending("health.sqlite")
        let inboxFolder = folder.appending("inbox")
        try await report.stage("Mac: open and apply everything (quitting halfway)", samples: total) {
            do {
                let stopping = StoppingStore(try HealthDatabase(file: databaseFile), after: batches / 2)
                let inbox = try Inbox(transport: envelopes, keyring: Keys.keyring, store: stopping, directory: inboxFolder)
                await #expect(throws: StoppingStore.Stopped.self) { try await inbox.receive() }
            }
            // The first database and its connection are gone, as after a quit: what wasn't committed is rolled back.
            let inbox = try Inbox(transport: envelopes, keyring: Keys.keyring, store: HealthDatabase(file: databaseFile),
                                  directory: inboxFolder)
            let result = try await inbox.receive()
            #expect(result.rejected.isEmpty && result.held == 0)
        }
        let database = try HealthDatabase(file: databaseFile)
        #expect(try await storedCount(in: database) == total)
        try await history.spotCheck(database)
        report.databaseSize(databaseFile)
        report.size("envelopes kept on the Mac", of: folder.appending("envelopes"))

        let inbox = try Inbox(transport: envelopes, keyring: Keys.keyring, store: database, directory: inboxFolder)
        try await report.stage("Mac: receive with nothing new", samples: 0) { _ = try await inbox.receive() }
        try await report.stage("Mac: an exact resend of \(resent.count) envelopes", samples: 0) {
            for bytes in resent { try await envelopes.push(SealedEnvelope(encoded: bytes)) }
            _ = try await inbox.receive()
        }
        #expect(try await storedCount(in: database) == total)

        try await queries(database, into: &report)

        // A reinstall or new pairing: a new stream sends the whole history again, every sample a newer version.
        let again = try SyncEngine(source: history, outbox: outbox, state: SyncState(file: folder.appending("state-2.json")),
                                   transport: envelopes, sealer: Keys.sealer, metrics: SyntheticHealth.metrics)
        try await report.stage("Resend everything under a new stream: iPhone", samples: total) { try await again.sync() }
        try await report.stage("Resend everything under a new stream: Mac", samples: total) { _ = try await inbox.receive() }
        #expect(try await storedCount(in: database) == total)
        report.databaseSize(databaseFile)

        // Edits and deletions: 1% of every metric edited and 1% deleted, and a fifth of heart rate deleted at once.
        let changes = SyntheticHealth(total: Self.sampleCount, phase: .changes)
        let changing = try SyncEngine(source: changes, outbox: outbox, state: SyncState(file: folder.appending("state-2.json")),
                                      transport: envelopes, sealer: Keys.sealer, metrics: SyntheticHealth.metrics)
        try await report.stage("Edits and a burst of deletions: iPhone", samples: changes.changeTotal) { try await changing.sync() }
        try await report.stage("Edits and a burst of deletions: Mac", samples: changes.changeTotal) { _ = try await inbox.receive() }
        #expect(try await storedCount(in: database) == total - changes.deletionTotal)
        try await changes.spotCheck(database)

        // One page whose details are too big for one envelope, so the iPhone halves it until it fits.
        let large = SyntheticHealth(total: Self.sampleCount, phase: .largeDetails)
        let splitting = try SyncEngine(source: large, outbox: outbox, state: SyncState(file: folder.appending("state-2.json")),
                                       transport: envelopes, sealer: Keys.sealer, metrics: [.medication])
        let split = try await report.stage("One page of 2,000 samples with 2 KB details", samples: 2_000) {
            try await splitting.sync()
        }
        _ = try await inbox.receive()
        report.line("envelopes it took", "\(split.sent)")
        #expect(try await database.medications().count == 2_000 + SyntheticHealth.medicationCount)

        report.size("envelopes kept on the Mac at the end", of: folder.appending("envelopes"))
        report.databaseSize(databaseFile)
        report.print()
    }

    /// The dashboard's queries on the big database.
    private func queries(_ database: HealthDatabase, into report: inout Report) async throws {
        let everything = try #require(try await database.bounds())
        let lastYear = DateInterval(start: everything.end.addingTimeInterval(-365 * 86_400), end: everything.end)
        try await report.time("metricsWithData") { _ = try await database.metricsWithData() }
        try await report.time("bounds of everything") { _ = try await database.bounds() }
        try await report.time("latest heart rate") { _ = try await database.latest(.heartRate) }
        try await report.time("count of active energy") { _ = try await database.count(.activeEnergyBurned) }
        try await report.time("a day of heart rate samples") {
            _ = try await database.samples(.heartRate, in: DateInterval(start: lastYear.start, duration: 86_400))
        }
        for metric in [HealthMetric.heartRate, .stepCount] {
            for (name, interval) in [("all time", everything), ("one year", lastYear)] {
                for period in [Period.day, .week, .month, .year] {
                    try await report.time("\(metric.rawValue) by \(period), \(name)") {
                        _ = try await database.rollups(of: metric, by: period, in: interval)
                    }
                }
            }
        }
        try await report.time("sleep by day, one year") { _ = try await database.sleep(by: .day, in: lastYear) }
    }

    /// Benchmarks upgrading a large schema 3 database to the current schema.
    /// The fixture is populated directly with SQL since the pipeline only writes the current schema.
    /// Set `HEALTHPANE_STRESS_MIGRATION_ROWS` to override the row count.
    @Test func migratingAVersion3File() async throws {
        let rows = ProcessInfo.processInfo.environment["HEALTHPANE_STRESS_MIGRATION_ROWS"].flatMap(Int.init) ?? 4_160_000
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending("health.sqlite")
        var report = Report("Migrating a schema 3 file of \(rows.formatted()) samples")
        try await report.stage("Make the schema 3 file with SQL", samples: rows) { try makeVersion3File(file, rows: rows) }
        report.databaseSize(file)
        let database = try await report.stage("Open it, which upgrades it", samples: rows) { try HealthDatabase(file: file) }
        report.databaseSize(file)
        #expect(try await database.count(.heartRate) > 0)
        let everything = try #require(try await database.bounds())
        try await report.time("stepCount by month, all time") { _ = try await database.rollups(of: .stepCount, by: .month, in: everything) }
        report.print()
    }

    /// Benchmarks Verify: computing monthly totals on the iPhone, comparing them inside `apply` on the Mac
    /// for `sampleCount` heart rate samples over eight years, applying a single-month repair manifest,
    /// and removing the one extra sample it identifies.
    @Test func verifying() async throws {
        let count = Self.sampleCount
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending("health.sqlite")
        var report = Report("Verify, \(count.formatted()) heart rate samples over eight years")
        let start = Date(timeIntervalSince1970: 1_540_000_000)
        let step = 8 * 365 * 86_400 / Double(count)
        let samples = (0..<count).map { index in
            let at = start.addingTimeInterval(Double(index) * step)
            return HealthSample(id: UUID(), metric: .heartRate, start: at, end: at, value: 60 + Double(index % 40),
                                source: "com.apple.health.11111111-2222-3333-4444-555555555555")
        }
        let stream = UUID()
        let database = try HealthDatabase(file: file)
        try await report.stage("Mac: store them", samples: count) {
            for (index, page) in stride(from: 0, to: count, by: 2_000).map({ samples[$0..<min($0 + 2_000, count)] }).enumerated() {
                try await database.apply(ChangeBatch(streamID: stream, sequence: UInt64(index + 1), deviceID: "iphone",
                                                     createdAt: start, upserts: Array(page), deletions: []))
            }
            try await database.commit()
        }
        let months = UTCMonth.months(overlapping: DateInterval(start: start, end: samples.last!.start.addingTimeInterval(1)))
        var tallies: [Int64: PeriodSummary.Tally] = [:]
        await report.stage("iPhone: total them per month", samples: count) {
            for sample in samples { tallies[UTCMonth.index(of: sample.start), default: PeriodSummary.Tally()].add(sample) }
        }
        let summaries = months.map { PeriodSummary(metric: .heartRate, period: $0, tally: tallies[UTCMonth.index(of: $0.start)] ?? .init()) }
        var check = ChangeBatch(streamID: stream, sequence: 100_000, deviceID: "iphone", createdAt: start.addingTimeInterval(1),
                                upserts: [], deletions: [])
        check.summaries = summaries
        try await report.stage("Mac: compare \(months.count) months in one batch", samples: count) {
            try await database.apply(check)
            try await database.commit()
        }
        #expect(try await database.verification().verifiedKinds == 1)
        let month = months[months.count / 2]
        let inMonth = samples.filter { month.contains($0.start) && $0.start < month.end }
        var repair = ChangeBatch(streamID: stream, sequence: 100_001, deviceID: "iphone", createdAt: start.addingTimeInterval(2),
                                 upserts: [], deletions: [])
        repair.manifest = PeriodManifest(metric: .heartRate, start: month.start, end: month.end, ids: inMonth.dropFirst().map(\.id))
        try await report.time("Mac: a manifest of one month (\(inMonth.count.formatted()) samples), one listed") {
            try await database.apply(repair)
            try await database.commit()
        }
        #expect(try await database.count(.heartRate) == count)
        // The repair's fresh summary, which shows the month as "Mac has more": only then is anything offered to remove.
        var tally = PeriodSummary.Tally()
        for sample in inMonth.dropFirst() { tally.add(sample) }
        var recheck = ChangeBatch(streamID: stream, sequence: 100_002, deviceID: "iphone", createdAt: start.addingTimeInterval(3),
                                  upserts: [], deletions: [])
        recheck.summaries = [PeriodSummary(metric: .heartRate, period: month, tally: tally)]
        try await database.apply(recheck)
        try await database.commit()
        #expect(try await database.verification().differences.first?.extras == 1)
        var removed = 0
        try await report.time("Mac: remove confirmed extra") { removed = try await database.removeShown(of: .heartRate, in: month) }
        #expect(removed == 1)
        #expect(try await database.count(.heartRate) == count - 1)
        report.print()
    }

    /// What one batch costs on each side, stage by stage, measured on 50 full pages.
    @Test func costPerBatch() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var report = Report("Cost per batch of 2,000 samples")
        let source = SyntheticHealth(total: 1_000_000, phase: .history)
        var batches: [ChangeBatch] = []
        for metric in [HealthMetric.activeEnergyBurned, .heartRate, .stepCount, .sleepAnalysis, .physicalEffort] {
            var anchor: Data?
            for _ in 0..<10 {
                let page = try await source.changes(for: metric, after: anchor)
                anchor = page.anchor
                batches.append(ChangeBatch(streamID: Keys.stream, sequence: UInt64(batches.count + 1), deviceID: "iphone",
                                           createdAt: Date(), upserts: page.upserts, deletions: page.deletions))
            }
        }
        let samples = batches.reduce(0) { $0 + $1.upserts.count }

        // Once untimed first: the first pass through the encoder is slower, which made the first row look worse.
        _ = try batches.map(BatchCodec.encode)
        let encoded = try await report.perBatch("iPhone: encode (BatchCodec, JSON)", batches.count) { try batches.map(BatchCodec.encode) }
        let sealed = try await report.perBatch("iPhone: seal (encrypt and sign)", batches.count) {
            try zip(batches, encoded).map { try Keys.sealer.seal($1, streamID: $0.streamID, sequence: $0.sequence, batchID: $0.id) }
        }
        let outbox = try Outbox(directory: folder.appending("outbox"))
        try await report.perBatch("iPhone: outbox write", batches.count) { for envelope in sealed { try await outbox.enqueue(envelope) } }
        try await report.perBatch("iPhone: outbox read and remove, \(batches.count) queued", batches.count) {
            while let envelope = try await outbox.oldest() { try await outbox.remove(envelope) }
        }
        // Simulates streaming during a read: each envelope is queued, then popped and removed immediately.
        try await report.perBatch("iPhone: outbox write, then take it and remove it, one at a time", batches.count) {
            for envelope in sealed {
                try await outbox.enqueue(envelope)
                if let next = try await outbox.oldest() { try await outbox.remove(next) }
            }
        }
        let opener = EnvelopeOpener(keyring: Keys.keyring)
        let opened = try await report.perBatch("Mac: open (verify and decrypt)", batches.count) { try sealed.map(opener.open) }
        _ = try await report.perBatch("Mac: decode (BatchCodec)", batches.count) { try opened.map(BatchCodec.decode) }

        let plaintextBytes = encoded.reduce(0) { $0 + $1.count }
        let envelopeBytes = sealed.reduce(0) { $0 + $1.encoded.count }
        report.line("JSON bytes per sample", "\(plaintextBytes / samples)")
        report.line("envelope bytes per sample", "\(envelopeBytes / samples)")
        #if canImport(Darwin)
        for algorithm in [NSData.CompressionAlgorithm.lz4, .zlib, .lzfse, .lzma] {
            let compressed = try await report.perBatch("iPhone: compress with \(algorithm.name)", batches.count) {
                try encoded.map { try ($0 as NSData).compressed(using: algorithm) as Data }
            }
            let bytes = compressed.reduce(0) { $0 + $1.count }
            report.line("  \(algorithm.name): bytes per sample, ratio", "\(bytes / samples), \(String(format: "%.1f", Double(plaintextBytes) / Double(bytes)))×")
            _ = try await report.perBatch("Mac: decompress \(algorithm.name)", batches.count) {
                try compressed.map { try ($0 as NSData).decompressed(using: algorithm) as Data }
            }
        }
        #endif

        // Per-batch state overhead: reserve a sequence number, then save one metric's anchor (~417 bytes).
        // Measures both a typical active subset and the full metric set; byte counts come from the kernel and include metadata.
        func realSizedAnchor(_ next: Int) -> Data { SyntheticHealth.anchor(phase: 1, next: next) + Data(count: 101) }
        for anchors in [69, HealthMetric.allCases.count] {
            let stateFolder = folder.appending("state-\(anchors)")
            try FileManager.default.createDirectory(at: stateFolder, withIntermediateDirectories: true)
            let state = try SyncState(file: stateFolder.appending("state.json"))
            for metric in HealthMetric.allCases.prefix(anchors) { try await state.save(realSizedAnchor(0), for: metric) }
            let writtenBefore = bytesWritten()
            try await report.perBatch("iPhone: reserve a batch number and save its anchor, \(anchors) anchors", 100) {
                for next in 1...100 {
                    _ = try await state.reserveBatch(at: Date())
                    try await state.save(realSizedAnchor(next), for: .heartRate)
                }
            }
            if let before = writtenBefore, let after = bytesWritten() {
                report.line("  bytes written per batch", "\((after - before) / 100)")
            }
            report.size("  SyncState files", of: stateFolder)
        }
        report.print()
    }
}

// MARK: - Made-up Health data

/// A Health store that hands out made-up samples page by page, as HealthKit's anchored queries do,
/// without ever holding them all. Everything follows from the metric and the sample's index,
/// so a later phase can edit or delete samples an earlier one sent.
struct SyntheticHealth: ChangeSource {
    enum Phase: UInt64, Sendable {
        /// Multi-year sample history across a representative mix of metrics.
        case history = 1
        /// 1% of every metric edited and 1% deleted, and a fifth of heart rate deleted at once.
        case changes
        /// 2,000 medications with long names, too big for one envelope.
        case largeDetails
    }

    /// Typical high-volume metrics and their sample shares, plus several lower-volume types.
    static let mix: [(metric: HealthMetric, share: Double)] = [
        (.activeEnergyBurned, 0.255), (.heartRate, 0.16), (.physicalEffort, 0.135), (.basalEnergyBurned, 0.118),
        (.distanceWalkingRunning, 0.11), (.stepCount, 0.063), (.appleExerciseTime, 0.03), (.appleStandTime, 0.03),
        (.flightsClimbed, 0.02), (.respiratoryRate, 0.02), (.heartRateVariabilitySDNN, 0.01), (.oxygenSaturation, 0.01),
        (.sleepAnalysis, 0.02), (.appleStandHour, 0.015), (.workout, 0.002), (.medicationDoseEvent, 0.002),
    ]
    static let metrics = mix.map(\.metric) + [.medication]
    static let medicationCount = 5

    /// Real-looking source bundle identifiers: two watches, a phone, the Health app and two other apps.
    static let sources = [
        "com.apple.health.11111111-2222-3333-4444-555555555555", "com.apple.health.9B1E5C3A-2D4F-4E6A-8B7C-1D2E3F4A5B6C",
        "com.apple.health.7C3D9E2F-1A4B-4C5D-8E6F-2A3B4C5D6E7F", "com.apple.Health", "com.strava.stravaride", "com.ouraring.oura",
    ]

    let total: Int
    let phase: Phase
    let pageSize = 2_000

    func historyCount(_ metric: HealthMetric) -> Int {
        if metric == .medication { return Self.medicationCount }
        return Int(Double(total) * (Self.mix.first { $0.metric == metric }?.share ?? 0))
    }

    var historyTotal: Int { Self.metrics.reduce(0) { $0 + historyCount($1) } }

    /// In the changes phase, how many of a metric's first samples are deleted, and how many after those are edited.
    func deletions(_ metric: HealthMetric) -> Int {
        metric == .medication ? 0 : historyCount(metric) / (metric == .heartRate ? 5 : 100)
    }
    func edits(_ metric: HealthMetric) -> Int { metric == .medication ? 0 : historyCount(metric) / 100 }

    var deletionTotal: Int { Self.metrics.reduce(0) { $0 + deletions($1) } }
    var changeTotal: Int { Self.metrics.reduce(0) { $0 + deletions($1) + edits($1) } }

    func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        var next = 0
        if let anchor, anchor.prefix(8) == Data(Self.bigEndian(phase.rawValue)) {
            next = Int(anchor.dropFirst(8).prefix(8).reduce(0) { $0 << 8 | UInt64($1) })
        }
        let count = switch phase {
        case .history: historyCount(metric)
        case .changes: deletions(metric) + edits(metric)
        case .largeDetails: metric == .medication ? pageSize : 0
        }
        guard next < count else { return SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false) }
        let end = min(next + pageSize, count)
        var upserts: [HealthSample] = []
        var deleted: [UUID] = []
        for index in next..<end {
            switch phase {
            case .history: upserts.append(sample(metric, index))
            case .changes where index < deletions(metric): deleted.append(Self.id(metric, index))
            case .changes:
                var edited = sample(metric, index)
                edited.value += 1
                upserts.append(edited)
            case .largeDetails: upserts.append(Self.medication(index + Self.medicationCount, at: Date(), nameLength: 2_000))
            }
        }
        return SourceChanges(upserts: upserts, deletions: deleted, anchor: Self.anchor(phase: phase.rawValue, next: end), hasMore: end < count)
    }

    /// HealthKit's anchors are archived objects of a few hundred bytes; this one keeps the phase and the next index.
    static func anchor(phase: UInt64, next: Int) -> Data {
        Data(bigEndian(phase)) + Data(bigEndian(UInt64(next))) + Data(repeating: 0xA5, count: 300)
    }

    private static func bigEndian(_ value: UInt64) -> [UInt8] { (0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }

    func sample(_ metric: HealthMetric, _ index: Int) -> HealthSample {
        if metric == .medication { return Self.medication(index, at: Self.firstDay, nameLength: 20) }
        var random = SplitMix(seed: Self.seed(metric, index) ^ 0x5EED)
        let step = Self.span / Double(max(historyCount(metric), 1))
        let start = Self.firstDay.addingTimeInterval(Double(index) * step + random.unit() * step / 2)
        let source = Self.sources[random.pick([0.4, 0.3, 0.05, 0.12, 0.08, 0.05])]
        func reading(_ low: Double, _ high: Double, whole: Bool = false) -> Double {
            let value = low + random.unit() * (high - low)
            return whole ? value.rounded() : value
        }
        var sample = HealthSample(id: Self.id(metric, index), metric: metric, start: start, end: start, value: 0, source: source)
        switch metric {
        case .heartRate: sample.value = reading(48, 165, whole: true)
        case .respiratoryRate: sample.value = reading(11, 20)
        case .heartRateVariabilitySDNN: sample.value = reading(15, 120)
        case .oxygenSaturation: sample.value = reading(93, 100, whole: true)
        case .physicalEffort: sample.value = reading(1, 12)
        case .stepCount, .flightsClimbed: sample.value = reading(1, 180, whole: true)
        case .appleExerciseTime, .appleStandTime: sample.value = 1
        case .sleepAnalysis: sample.value = reading(0, 5, whole: true)
        case .appleStandHour: sample.value = reading(0, 1, whole: true)
        case .workout:
            sample.value = reading(15, 95)
            sample.workout = Workout(activityType: [37, 52, 13, 20][random.pick([0.4, 0.3, 0.2, 0.1])],
                                     energy: reading(80, 900), distance: reading(500, 20_000))
        case .medicationDoseEvent:
            sample.value = 1
            sample.medicationDose = MedicationDose(medication: "concept-\(index % Self.medicationCount)", status: "taken",
                                                   quantity: 1, unit: "count", scheduledDate: start)
        default: sample.value = reading(0.05, 40) // energy, distance
        }
        let duration: TimeInterval = switch metric.kind {
        case .workout: sample.value * 60
        case .category: metric == .appleStandHour ? 3_600 : 1_800
        default: metric.isCumulative ? min(step, 600) : 0
        }
        sample.end = start.addingTimeInterval(duration)
        return sample
    }

    static func medication(_ index: Int, at date: Date, nameLength: Int) -> HealthSample {
        let name = "Medication \(index) " + String(repeating: "x", count: nameLength)
        let medication = Medication(conceptIdentifier: "concept-\(index)", name: name, form: "tablet", isArchived: false, hasSchedule: true)
        return HealthSample(id: medication.sampleID, metric: .medication, start: date, end: date, value: 0,
                            source: "com.apple.Health", medication: medication)
    }

    /// Checks a few samples arrived exactly as made, edits included, and that deleted ones are gone.
    func spotCheck(_ database: HealthDatabase) async throws {
        for metric in [HealthMetric.heartRate, .stepCount, .workout, .medicationDoseEvent, .sleepAnalysis] {
            let count = historyCount(metric)
            for index in [0, deletions(metric), count / 2, count - 1] where index < count {
                var expected: HealthSample? = sample(metric, index)
                if phase == .changes, index < deletions(metric) { expected = nil }
                if phase == .changes, index >= deletions(metric), index < deletions(metric) + edits(metric) { expected!.value += 1 }
                let interval = DateInterval(start: sample(metric, index).start.addingTimeInterval(-1), duration: 2)
                var stored = try await database.samples(metric, in: interval).first { $0.id == Self.id(metric, index) }
                // Times travel in whole milliseconds, so they come back within a rounding error, not bit for bit.
                if let original = expected, let copy = stored, abs(copy.start.timeIntervalSince(original.start)) < 0.000_1,
                   abs(copy.end.timeIntervalSince(original.end)) < 0.000_1 {
                    stored?.start = original.start
                    stored?.end = original.end
                    stored?.medicationDose?.scheduledDate = original.medicationDose?.scheduledDate
                }
                #expect(stored == expected, "\(metric.rawValue) #\(index)")
            }
        }
    }

    static let firstDay = Date(timeIntervalSince1970: 1_514_764_800) // 1 January 2018
    static let span: TimeInterval = 8.8 * 365 * 86_400

    /// A random-looking version 4 UUID, the same every time for the same metric and index.
    static func id(_ metric: HealthMetric, _ index: Int) -> UUID {
        var random = SplitMix(seed: seed(metric, index))
        var bytes = withUnsafeBytes(of: (random.next(), random.next())) { Array($0) }
        bytes[6] = bytes[6] & 0x0F | 0x40
        bytes[8] = bytes[8] & 0x3F | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func seed(_ metric: HealthMetric, _ index: Int) -> UInt64 {
        let ordinal = UInt64(metrics.firstIndex(of: metric) ?? 99)
        return ordinal << 40 | UInt64(index)
    }
}

/// SplitMix64: fast, seeded and good enough for made-up data.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }

    /// An index into `weights`, chosen in proportion to them.
    mutating func pick(_ weights: [Double]) -> Int {
        var remaining = unit() * weights.reduce(0, +)
        for (index, weight) in weights.enumerated() {
            remaining -= weight
            if remaining < 0 { return index }
        }
        return weights.count - 1
    }
}

// MARK: - Plumbing

/// The keys of one paired iPhone and Mac.
private enum Keys {
    static let iPhone = SoftwareSigner(deviceID: UUID())
    static let datasetKey = DatasetKey.generate(version: 1)
    static let sealer = EnvelopeSealer(datasetID: UUID(), key: datasetKey, signer: iPhone)
    static let keyring = Keyring(datasetID: sealer.datasetID, datasetKeys: [datasetKey],
                                 trustedProducers: [iPhone.deviceID: iPhone.publicKey])
    static let stream = UUID()
}

/// A store that fails after a number of batches, like an app that quits partway through.
private actor StoppingStore: BatchStore {
    struct Stopped: Error {}
    let inner: HealthDatabase
    var remaining: Int

    init(_ inner: HealthDatabase, after batches: Int) {
        self.inner = inner
        remaining = batches
    }

    func apply(_ batch: ChangeBatch) async throws {
        guard remaining > 0 else { throw Stopped() }
        remaining -= 1
        try await inner.apply(batch)
    }

    func commit() async throws { try await inner.commit() }
}

/// A schema 3 database as HealthPane wrote it until version 4: names as text on every row, a version per ID,
/// and an index by ID. One batch of 2,000 per sequence number, and 1% more IDs that are tombstones.
private func makeVersion3File(_ file: URL, rows: Int) throws {
    let connection = try SQLiteConnection(path: file.path)
    var cumulative = 0.0
    let metric = "CASE " + SyntheticHealth.mix.map { entry in
        cumulative += entry.share
        return "WHEN i % 1000 < \(Int((cumulative * 1000).rounded())) THEN '\(entry.metric.rawValue)'"
    }.joined(separator: " ") + " ELSE 'medication' END"
    let sources = SyntheticHealth.sources.enumerated().map { "WHEN \($0.offset) THEN '\($0.element)'" }.joined(separator: " ")
    let spacing = SyntheticHealth.span / Double(rows)
    try connection.execute("""
        PRAGMA journal_mode = WAL;
        CREATE TABLE samples (metric TEXT NOT NULL, start REAL NOT NULL, id BLOB NOT NULL, end REAL NOT NULL,
                              value REAL NOT NULL, source TEXT, details TEXT, PRIMARY KEY (metric, start, id)) WITHOUT ROWID;
        CREATE UNIQUE INDEX samples_by_id ON samples (id);
        CREATE TABLE versions (id BLOB PRIMARY KEY, stream BLOB NOT NULL, sequence INTEGER NOT NULL,
                               created REAL NOT NULL) WITHOUT ROWID;
        PRAGMA user_version = 3;
        BEGIN;
        CREATE TEMP TABLE made (i INTEGER PRIMARY KEY, id BLOB);
        WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows - 1))
        INSERT INTO made SELECT i, randomblob(16) FROM n;
        INSERT INTO samples
            SELECT metric, start, id, start + 60, value, source, NULL FROM (
                SELECT \(metric) AS metric, \(SyntheticHealth.firstDay.timeIntervalSince1970) + i * \(spacing) + (abs(random()) % 1000) / 1000.0 AS start,
                       id, abs(random()) % 2000 / 10.0 AS value, CASE i % 6 \(sources) END AS source
                FROM made
            ) ORDER BY metric, start, id;
        INSERT INTO versions
            SELECT id, x'A0B1C2D3E4F54A6B8C7D9E0F1A2B3C4D', i / 2000 + 1, 1793650000.0 + i / 2000 * 0.4231 FROM made
            UNION ALL
            SELECT randomblob(16), x'A0B1C2D3E4F54A6B8C7D9E0F1A2B3C4D', i / 2000 + 1, 1793650000.0 + i / 2000 * 0.4231
            FROM made WHERE i % 100 = 0
            ORDER BY 1;
        DROP TABLE made;
        COMMIT;
        PRAGMA wal_checkpoint(TRUNCATE);
        """)
}

private func storedCount(in database: HealthDatabase) async throws -> Int {
    var total = 0
    for metric in SyntheticHealth.metrics { total += try await database.count(metric) }
    return total
}

private func scratchFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending("healthpane-stress-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

extension URL {
    fileprivate func appending(_ name: String) -> URL { appendingPathComponent(name) }
}

#if canImport(Darwin)
extension NSData.CompressionAlgorithm {
    fileprivate var name: String {
        switch self {
        case .lz4: "lz4"
        case .zlib: "zlib"
        case .lzfse: "lzfse"
        case .lzma: "lzma"
        @unknown default: "?"
        }
    }
}
#endif

/// The process's physical footprint, the number Activity Monitor and Xcode show as memory. `nil` off Apple platforms.
private func footprint() -> UInt64? {
    #if canImport(Darwin)
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : nil
    #else
    return nil
    #endif
}

/// Bytes this process has written to files so far, as the kernel counts each write (before caching).
/// `nil` where it can't be read.
private func bytesWritten() -> UInt64? {
    #if canImport(Darwin)
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return result == 0 ? info.ri_logical_writes : nil
    #else
    return nil
    #endif
}

/// The highest footprint since `reset()`, polled every 20 ms on a thread of its own.
private final class FootprintPeak: @unchecked Sendable {
    static let shared = FootprintPeak()
    private let lock = NSLock()
    private var peak: UInt64 = 0

    private init() {
        Thread.detachNewThread { [self] in
            while true {
                if let now = footprint() { lock.withLock { peak = max(peak, now) } }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }

    func reset() { lock.withLock { peak = footprint() ?? 0 } }
    var value: UInt64 { lock.withLock { peak } }
}

/// Collects the measurements and prints them as a table.
private struct Report {
    private var lines: [(String, String)] = []
    private let title: String

    init(_ title: String) { self.title = title }

    mutating func line(_ name: String, _ value: String) {
        lines.append((name, value))
    }

    /// Times one stage, with its throughput and peak memory.
    @discardableResult
    mutating func stage<T>(_ name: String, samples: Int, _ work: () async throws -> T) async rethrows -> T {
        FootprintPeak.shared.reset()
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await work()
        let seconds = (clock.now - start).seconds
        var value = String(format: "%.2f s", seconds)
        if samples > 0 { value += ", \(Int(Double(samples) / seconds).formatted()) samples/s" }
        if footprint() != nil { value += ", peak \(megabytes(FootprintPeak.shared.value))" }
        line(name, value)
        return result
    }

    /// Times something quick, in milliseconds.
    mutating func time(_ name: String, _ work: () async throws -> Void) async rethrows {
        let clock = ContinuousClock()
        let start = clock.now
        try await work()
        line("  " + name, String(format: "%.1f ms", (clock.now - start).seconds * 1_000))
    }

    /// Times work over `count` batches and reports the time per batch.
    @discardableResult
    mutating func perBatch<T>(_ name: String, _ count: Int, _ work: () async throws -> T) async rethrows -> T {
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await work()
        line(name, String(format: "%.2f ms per batch", (clock.now - start).seconds * 1_000 / Double(count)))
        return result
    }

    /// Bytes of every file under `url`.
    @discardableResult
    mutating func size(_ name: String, of url: URL) -> Int {
        let bytes = fileBytes(url)
        line(name, megabytes(UInt64(bytes)))
        return bytes
    }

    /// The database file, its write-ahead log, and how its pages split between tables and indexes.
    mutating func databaseSize(_ file: URL) {
        let main = fileBytes(file)
        let wal = fileBytes(URL(fileURLWithPath: file.path + "-wal"))
        line("database file (and its log)", "\(megabytes(UInt64(main))) (\(megabytes(UInt64(wal))))")
        guard let connection = try? SQLiteConnection(path: file.path) else { return }
        var count = 0
        try? connection.statement("SELECT COUNT(*) FROM versions").forEachRow { count = $0.int(0) }
        // dbstat needs SQLite built with it, as Apple's is. Skipped where it isn't.
        try? connection.statement("SELECT name, SUM(pgsize) FROM dbstat GROUP BY name ORDER BY 2 DESC").forEachRow {
            let bytes = $0.int(1)
            line("  \($0.text(0) ?? "?")", "\(megabytes(UInt64(bytes))), \(bytes / max(count, 1)) B per version")
        }
    }

    func print() {
        let width = (lines.map(\.0.count).max() ?? 0) + 2
        var text = "\n\(title)\n"
        for (name, value) in lines {
            text += name.padding(toLength: width, withPad: " ", startingAt: 0) + value + "\n"
        }
        Swift.print(text)
    }

    private func megabytes(_ bytes: UInt64) -> String { String(format: "%.1f MB", Double(bytes) / 1_000_000) }

    /// By path each time: a URL caches its resource values, so asking one URL again gives its old size.
    private func fileBytes(_ url: URL) -> Int {
        let manager = FileManager.default
        func size(_ path: String) -> Int { (try? manager.attributesOfItem(atPath: path)[.size] as? Int) ?? 0 }
        var isFolder: ObjCBool = false
        guard manager.fileExists(atPath: url.path, isDirectory: &isFolder) else { return 0 }
        guard isFolder.boolValue else { return size(url.path) }
        return (manager.subpaths(atPath: url.path) ?? []).reduce(0) { $0 + size(url.path + "/" + $1) }
    }
}

extension Duration {
    fileprivate var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
