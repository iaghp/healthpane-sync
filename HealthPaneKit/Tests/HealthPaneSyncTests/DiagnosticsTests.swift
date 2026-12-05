import Foundation
import HealthPaneSecurity
import Testing
@testable import HealthPaneSync

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func lines(_ file: URL) throws -> [String] {
    try String(decoding: Data(contentsOf: file), as: UTF8.self).split(separator: "\n").map(String.init)
}

private func error(_ number: Int) -> DiagnosticsEntry {
    DiagnosticsEntry(at: Date(timeIntervalSince1970: 1_800_000_000), event: .error, context: "test \(number)", error: "x")
}

@MainActor @Suite struct DiagnosticsLogTests {
    @Test func staysUnderItsLimitByDroppingTheOlderHalf() throws {
        let file = try temporaryDirectory().appendingPathComponent("diagnostics.jsonl")
        let log = DiagnosticsLog(file: file, limit: 4_000)
        for number in 0..<200 { log.write(error(number)) }

        let size = try Data(contentsOf: file).count
        #expect(size <= 4_000 && size > 1_000)
        let kept = try lines(file)
        // Every line is whole after trimming, and the newest are the ones kept.
        let entries = try kept.map { try JSONDecoder.diagnostics.decode(DiagnosticsEntry.self, from: Data($0.utf8)) }
        #expect(entries.last?.context == "test 199")
        #expect(entries.first?.context != "test 0")
        #expect(entries.map(\.context) == entries.indices.map { "test \(200 - entries.count + $0)" })
    }

    @Test func heldLinesWaitForTheNextWrite() throws {
        let file = try temporaryDirectory().appendingPathComponent("diagnostics.jsonl")
        let log = DiagnosticsLog(file: file)
        log.hold(error(1))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        log.write(error(2))
        log.write(error(3))
        #expect(try lines(file).count == 3)

        log.hold(error(4))
        let export = file.deletingLastPathComponent().appendingPathComponent("export.jsonl")
        try log.export(to: export)
        #expect(try lines(export).count == 4, "exporting writes what was held first")
        #expect(DiagnosticsLog.exportName(device: "iPhone", at: Date(timeIntervalSince1970: 1_800_000_000))
            == "HealthPane-iPhone-diagnostics-2027-01-15.jsonl")
    }

    @Test func exportingSinceATimeLeavesOutTheOlderLines() throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("diagnostics.jsonl")
        let log = DiagnosticsLog(file: file)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func entry(_ number: Int, after seconds: TimeInterval) -> DiagnosticsEntry {
            DiagnosticsEntry(at: start.addingTimeInterval(seconds), event: .error, context: "test \(number)", error: "x")
        }
        log.write(entry(1, after: 0))
        log.write(entry(2, after: 3600))
        // A line that isn't the log's own, between two that are: its time can't be read.
        try Data((String(decoding: Data(contentsOf: file), as: UTF8.self) + "not a line\n").utf8).write(to: file)
        log.write(entry(3, after: 7200))
        log.hold(entry(4, after: 60))
        log.hold(entry(5, after: 7260))

        let export = directory.appendingPathComponent("export.jsonl")
        try log.export(to: export, since: start.addingTimeInterval(3600))
        let contexts = try lines(export).map { line in
            (try? JSONDecoder.diagnostics.decode(DiagnosticsEntry.self, from: Data(line.utf8)))?.context ?? line
        }
        #expect(contexts == ["test 2", "not a line", "test 3", "test 5"],
                "from the time on, held lines too, and a line without a time is kept")
        #expect(try lines(file).count == 6, "the log itself keeps everything")

        // Times are written to the whole second, so a line from within the second may be from after the time asked.
        try log.export(to: export, since: start.addingTimeInterval(3600.5))
        #expect(try lines(export).count == 4)
        try log.export(to: export, since: start.addingTimeInterval(3601))
        #expect(try lines(export).count == 3)

        try log.export(to: export)
        #expect(try lines(export).count == 6, "without a time, everything")
    }

    @Test func linesAreCompactWithUTCTimes() throws {
        let file = try temporaryDirectory().appendingPathComponent("diagnostics.jsonl")
        DiagnosticsLog(file: file).write(error(1))
        #expect(try lines(file) == [#"{"at":"2027-01-15T08:00:00Z","context":"test 1","error":"x","event":"error","v":2}"#])
    }

    @Test func exportingOverTheLogItselfIsRefusedAndKeepsIt() throws {
        let file = try temporaryDirectory().appendingPathComponent("diagnostics.jsonl")
        let log = DiagnosticsLog(file: file)
        log.write(error(1))
        log.hold(error(2))
        let sameFile = file.deletingLastPathComponent().appendingPathComponent("sub/../diagnostics.jsonl")
        for destination in [file, sameFile] {
            #expect(throws: DiagnosticsLog.ExportError.destinationIsTheLog) { try log.export(to: destination) }
        }
        log.flush()
        #expect(try lines(file).count == 2, "the log and what was held are still there")
    }

    @Test func aFailedExportLeavesTheEarlierOne() throws {
        let directory = try temporaryDirectory()
        let export = directory.appendingPathComponent("export.jsonl")
        try Data("earlier\n".utf8).write(to: export)
        // A folder where the log should be: it can't be read, so the export fails.
        let file = directory.appendingPathComponent("diagnostics.jsonl")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let log = DiagnosticsLog(file: file)
        #expect(throws: (any Error).self) { try log.export(to: export) }
        #expect(try lines(export) == ["earlier"])
    }
}

@Suite struct SequenceRunsTests {
    @Test func aGapStaysAGap() throws {
        var runs = SequenceRuns()
        runs.insert(3)
        runs.insert(1)
        #expect(runs.runs == [1...1, 3...3])
        let json = String(decoding: try JSONEncoder().encode(runs), as: UTF8.self)
        #expect(json == #"{"runs":[[1,1],[3,3]]}"#)
        runs.insert(2)
        #expect(runs.runs == [1...3], "filling the gap joins the runs")
    }

    @Test func touchingAndOverlappingRunsJoin() {
        var runs = SequenceRuns([1...2, 5...6, 10...10])
        runs.insert(3...4)
        #expect(runs.runs == [1...6, 10...10])
        runs.formUnion(SequenceRuns([6...9]))
        #expect(runs.runs == [1...10])
        runs.insert(UInt64.max)
        runs.insert(0)
        #expect(runs.runs == [0...10, UInt64.max...UInt64.max])
    }

    @Test func pastTheLimitItSaysSomeAreMissing() throws {
        var runs = SequenceRuns()
        for number in 0..<UInt64(SequenceRuns.limit) { runs.insert(number * 2) }
        #expect(runs.runs.count == SequenceRuns.limit && runs.more == nil)
        runs.insert(1_000)
        #expect(runs.runs.count == SequenceRuns.limit && runs.more == true)
        #expect(!runs.runs.contains { $0.contains(1_000) })
        // Numbers that join a run still count.
        runs.insert(1)
        #expect(runs.runs.first == 0...2 && runs.runs.count == SequenceRuns.limit - 1)
        #expect(String(decoding: try JSONEncoder().encode(runs), as: UTF8.self).contains(#""more":true"#))
        var burst = SequenceRuns([5...5])
        burst.formUnion(runs)
        #expect(burst.more == true, "a burst of passes keeps the mark")
    }
}

@Suite struct DiagnosticsErrorTests {
    enum Failure: Error {
        case refused(String)
        case nested(EnvelopeError)
        case offline
    }

    enum Described: Error, CustomStringConvertible {
        case plain
        var description: String { "a description that could say anything" }
    }

    struct Wrapped: Error {
        var secret = "secret"
    }

    @Test func namesErrorsWithoutWhatTheyCarry() {
        #expect(DiagnosticsEntry.describe(Failure.refused("secret")) == "HealthPaneSyncTests.DiagnosticsErrorTests.Failure.refused")
        #expect(DiagnosticsEntry.describe(Failure.nested(.malformed("secret"))).hasSuffix("Failure.nested.malformed"))
        #expect(DiagnosticsEntry.describe(Failure.offline).hasSuffix("Failure.offline"))
        #expect(DiagnosticsEntry.describe(Described.plain).hasSuffix("Described.?"))
        #expect(!DiagnosticsEntry.describe(Wrapped()).contains("secret"))
        #if canImport(Darwin)
        // URLError is in FoundationNetworking on Linux.
        #expect(DiagnosticsEntry.describe(URLError(.notConnectedToInternet)).hasSuffix("NSURLErrorDomain -1009"))
        #endif
        #expect(DiagnosticsEntry.describe(CancellationError()) == "cancelled")
        #expect(DiagnosticsEntry.describe(ReceiveError.envelope(.badSignature)) == "HealthPaneSync.ReceiveError.envelope.badSignature")
    }
}

/// A source with one page of a heart rate and a medication, both carrying things that must never reach the log.
private struct SecretSource: ChangeSource {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let sampleID = UUID()

    func changes(for metric: HealthMetric, after anchor: Data?) -> SourceChanges {
        guard anchor == nil else { return SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false) }
        var sample = HealthSample(id: metric == .medication ? UUID() : Self.sampleID, metric: metric, start: Self.start, end: Self.start, value: 123.456,
                                  source: "com.example.secret-app")
        if metric == .medication {
            sample.medication = Medication(conceptIdentifier: "secret-concept", name: "Secretmed", nickname: "my pills",
                                           form: "tablet", isArchived: false, hasSchedule: true)
        }
        return SourceChanges(upserts: [sample], deletions: [UUID()], anchor: Data("1".utf8), hasMore: false)
    }
}

@Suite struct DiagnosticsRecordTests {
    /// The keys a line may have, at every level. Anything else needs a look at docs/diagnostics.md first.
    static let allowed: Set<String> = [
        "v", "at", "event", "launch", "wake", "sync", "receive", "context", "error",
        "app", "os", "device", "background", "upgradedFrom", "openSeconds", "databaseBytes",
        "via", "types", "sent", "appState",
        "id", "kind", "triggers", "only", "start", "end", "seconds", "live", "continuedTask", "startState", "endState",
        "lockedAtEnd", "previousCutShort", "stream", "queued", "batchesQueued", "batchesSent", "bytesSent", "viaRelay",
        "waiting", "kindsRead", "samples", "pages", "stoppedReading", "outcome", "footprintBytes", "thermal",
        "passes", "applySeconds", "wifi", "wifiBytes", "relay", "pulled", "bytes", "applied", "held", "rejected",
        "upserts", "deletions", "streams", "runs", "more",
        "checks", "unsteady", "unreadable", "manifests", "differences", "repaired",
    ]

    /// Every key in `json`, except those of maps keyed by a kind of data, a stream or a reason, whose values are counts.
    static func keys(_ json: Any, under parent: String? = nil) -> Set<String> {
        guard let object = json as? [String: Any] else { return [] }
        if ["samples", "pages", "streams", "rejected"].contains(parent) { return [] }
        return object.reduce(into: Set(object.keys)) { $0.formUnion(keys($1.value, under: $1.key)) }
    }

    /// A real sync, from a source through sealing and the Mac's inbox, logged on both sides: no line holds
    /// a value, a source, a medication's name or a sample's ID, and the two sides' sequence numbers match.
    @MainActor @Test func theLinesOfARealSyncHoldNoHealthData() async throws {
        let directory = try temporaryDirectory()
        let signer = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let sealer = EnvelopeSealer(datasetID: UUID(), key: key, signer: signer)
        let folder = try EnvelopeFolder(directory: directory.appendingPathComponent("envelopes"))
        let engine = SyncEngine(source: SecretSource(), outbox: try Outbox(directory: directory.appendingPathComponent("outbox")),
                                state: try SyncState(file: directory.appendingPathComponent("state.json")),
                                transport: folder, sealer: sealer, metrics: [.heartRate, .medication])

        var phone = PhoneSync(kind: .sync, triggers: [.healthChange, .appOpened], only: nil, live: false,
                              continuedTask: false, startState: "background", start: SecretSource.start)
        let progress = ProgressBox()
        try await engine.sync { update in progress.set(update) }
        phone.record(try #require(progress.last))
        phone.end(.done, endState: "background", locked: true, at: SecretSource.start.addingTimeInterval(1.5))

        let inbox = try Inbox(transport: folder, keyring: Keyring(datasetID: sealer.datasetID, datasetKeys: [key],
                                                                  trustedProducers: [signer.deviceID: signer.publicKey]),
                              store: ReplicaStore(), directory: directory.appendingPathComponent("inbox"))
        var mac = MacReceive(at: SecretSource.start)
        mac.arrived(2, bytes: 2_000, viaRelay: false, at: SecretSource.start)
        mac.add(try await inbox.receive(), seconds: 0.25, at: SecretSource.start.addingTimeInterval(2))

        #expect(phone.batchesSent == 2 && phone.batchesQueued == 2 && phone.sent == SequenceRuns([1...2])
                && phone.queued == SequenceRuns([1...2]))
        #expect(phone.samples == ["heartRate": 1, "medication": 1] && phone.pages == ["heartRate": 1, "medication": 1])
        #expect(phone.bytesSent == mac.bytes && phone.bytesSent > 0)
        #expect(mac.streams == [phone.stream!: SequenceRuns([1...2])] && mac.applied == 2 && mac.upserts == 2 && mac.deletions == 2)

        // A verify of the month, and its repair as the report would ask, logged the same way.
        let month = UTCMonth.interval(UTCMonth.index(of: SecretSource.start))
        var verify = PhoneSync(kind: .verify, triggers: [.verify], only: nil, live: true, continuedTask: false,
                               startState: "active", start: SecretSource.start)
        let checked = try await engine.verify(month)
        verify.record(checked)
        verify.differences = 1
        verify.repaired = [PhoneSync.name(.heartRate, month)]
        verify.end(.done, endState: "active", locked: false)
        #expect(verify.checks == 1 && verify.repaired == ["heartRate 2027-01"])
        mac.add(try await inbox.receive(), seconds: 0.1)
        mac.differences = 0
        #expect(mac.checks == 1)

        let log = DiagnosticsLog(file: directory.appendingPathComponent("diagnostics.jsonl"))
        log.write(DiagnosticsEntry(at: SecretSource.start, event: .sync, sync: verify))
        log.hold(DiagnosticsEntry(at: SecretSource.start, event: .wake,
                                  wake: .init(via: .health, types: [.heartRate], appState: "background")))
        log.write(DiagnosticsEntry(at: SecretSource.start, event: .sync, sync: phone))
        log.write(DiagnosticsEntry(at: SecretSource.start, event: .receive, receive: mac))
        log.write(DiagnosticsEntry(event: .launch, launch: .init(background: true)))
        log.write(.failure(EnvelopeError.malformed("Secretmed 123.456"), in: "receive"))
        let text = String(decoding: try Data(contentsOf: log.file), as: UTF8.self)
        for secret in ["123.456", "secret", "Secretmed", "my pills", "tablet", sealer.datasetID.uuidString,
                       SecretSource.sampleID.uuidString, signer.deviceID.uuidString] {
            #expect(!text.localizedCaseInsensitiveContains(secret), "\(secret) reached the log")
        }
        for line in text.split(separator: "\n") {
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8))
            #expect(Self.keys(json).subtracting(Self.allowed).isEmpty, "unexpected keys in \(line)")
        }
    }

    @Test func aBurstAddsUpItsPasses() {
        let stream = UUID()
        var burst = MacReceive(at: Date(timeIntervalSince1970: 0))
        var first = Inbox.ReceiveResult()
        first.applied = 1
        first.held = 2
        first.sequences = [stream: SequenceRuns([5...5])]
        var second = Inbox.ReceiveResult()
        second.applied = 2
        second.held = 1
        second.sequences = [stream: SequenceRuns([6...7, 9...9])]
        second.rejected = [.init(batchID: nil, reason: .envelope(.badSignature))]
        burst.add(first, seconds: 0.1, at: Date(timeIntervalSince1970: 1))
        burst.add(second, seconds: 0.2, at: Date(timeIntervalSince1970: 3))
        #expect(burst.passes == 2 && burst.applied == 3 && burst.held == 1 && burst.applySeconds == 0.3)
        #expect(burst.streams.keys.sorted() == [String(stream.uuidString.prefix(8))])
        #expect(burst.streams.values.first?.runs == [5...7, 9...9])
        #expect(burst.rejected == ["HealthPaneSync.ReceiveError.envelope.badSignature": 1])
        #expect(burst.end == Date(timeIntervalSince1970: 3))
    }

    /// iOS stopping a read partway (the phone locked): the line still counts the batches queued before it.
    @MainActor @Test func aReadThatFailsKeepsTheBatchesItQueued() async throws {
        let directory = try temporaryDirectory()
        let signer = SoftwareSigner(deviceID: UUID())
        let sealer = EnvelopeSealer(datasetID: UUID(), key: DatasetKey.generate(version: 1), signer: signer)
        let engine = SyncEngine(source: FailsOnSecondPage(), outbox: try Outbox(directory: directory.appendingPathComponent("outbox")),
                                state: try SyncState(file: directory.appendingPathComponent("state.json")),
                                transport: try EnvelopeFolder(directory: directory.appendingPathComponent("envelopes")),
                                sealer: sealer, metrics: [.heartRate])
        let progress = ProgressBox()
        await #expect(throws: FailsOnSecondPage.Locked.self) { try await engine.sync { progress.set($0) } }
        var phone = PhoneSync(kind: .everything, triggers: [.sendEverything], only: nil, live: true,
                              continuedTask: false, startState: "active")
        phone.record(try #require(progress.last))
        #expect(phone.batchesQueued == 1 && phone.queued == SequenceRuns([1...1]))
        #expect(phone.batchesSent == 1 && phone.sent == SequenceRuns([1...1]))
    }

    /// The Mac applying batches 1 and 3 says so, not 1 to 3: the iPhone's batch 2 never arrived.
    @Test func aPassKeepsTheGapsInWhatItApplied() async throws {
        let directory = try temporaryDirectory()
        let signer = SoftwareSigner(deviceID: UUID())
        let key = DatasetKey.generate(version: 1)
        let sealer = EnvelopeSealer(datasetID: UUID(), key: key, signer: signer)
        let folder = try EnvelopeFolder(directory: directory.appendingPathComponent("envelopes"))
        let stream = UUID()
        for sequence: UInt64 in [1, 3] {
            try await folder.push(sealer.seal(ChangeBatch(streamID: stream, sequence: sequence, deviceID: signer.deviceID.uuidString,
                                                          createdAt: Date(timeIntervalSince1970: Double(sequence)),
                                                          upserts: [], deletions: [UUID()])))
        }
        let inbox = try Inbox(transport: folder, keyring: Keyring(datasetID: sealer.datasetID, datasetKeys: [key],
                                                                  trustedProducers: [signer.deviceID: signer.publicKey]),
                              store: ReplicaStore(), directory: directory.appendingPathComponent("inbox"))
        let result = try await inbox.receive()
        #expect(result.applied == 2 && result.sequences[stream]?.runs == [1...1, 3...3])
        var burst = MacReceive()
        burst.add(result, seconds: 0.1)
        #expect(burst.streams[String(stream.uuidString.prefix(8))]?.runs == [1...1, 3...3])
    }
}

/// One page of heart rate, then an error, as HealthKit throws when the phone locks mid-read.
private struct FailsOnSecondPage: ChangeSource {
    struct Locked: Error {}

    func changes(for metric: HealthMetric, after anchor: Data?) throws -> SourceChanges {
        guard anchor == nil else { throw Locked() }
        let sample = HealthSample(id: UUID(), metric: metric, start: Date(timeIntervalSince1970: 0),
                                  end: Date(timeIntervalSince1970: 0), value: 60)
        return SourceChanges(upserts: [sample], deletions: [], anchor: Data("1".utf8), hasMore: true)
    }
}

/// Keeps the engine's last progress report, which arrives on the engine's actor.
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: SyncEngine.Progress?
    var last: SyncEngine.Progress? { lock.withLock { value } }
    func set(_ progress: SyncEngine.Progress) { lock.withLock { value = progress } }
}

extension JSONDecoder {
    static var diagnostics: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

@Suite struct LockedSyncTests {
    private let period = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 86_400)

    /// A background wake interrupted by device lock is logged with outcome "locked" rather than "failed".
    @Test func aReadTheLockStoppedIsLoggedAsLocked() {
        var line = PhoneSync(kind: .sync, triggers: [.iCloudWake], only: nil, live: false, continuedTask: false, startState: "background")
        line.end(.failed, error: CancellationError(), endState: "background", locked: true)
        #expect(line.outcome == .locked)
        line.end(.failed, error: CancellationError(), endState: "active", locked: false)
        #expect(line.outcome == .failed)
        line.end(.done, endState: "background", locked: true)
        #expect(line.outcome == .done)
    }

    @Test func onlyAUserStartedSyncIsOfferedAgain() {
        #expect(PausedSync.after(.sync, live: true, locked: true, stopped: false, finished: false) != nil)
        #expect(PausedSync.after(.sync, live: false, locked: true, stopped: false, finished: false) == nil, "a background wake")
        #expect(PausedSync.after(.sync, live: true, locked: false, stopped: false, finished: false) == nil, "Mac out of reach")
        #expect(PausedSync.after(.sync, live: true, locked: true, stopped: true, finished: false) == nil, "the user tapped Stop")
        #expect(PausedSync.after(.sync, live: true, locked: true, stopped: false, finished: true) == nil)
    }

    @Test func carriesOnWithWhatWasLeft() {
        var progress = SyncEngine.Progress(reading: .stepCount, sent: 0, waiting: 0, earliestSample: nil)
        progress.metrics = [.heartRate, .stepCount, .bodyMass]
        progress.finished = [.heartRate]
        #expect(PausedSync.Operation.resend(metrics: [.heartRate, .stepCount], period: period).remaining(after: progress)
                == .resend(metrics: [.stepCount], period: period))
        #expect(PausedSync.Operation.verify(range: period, metrics: nil).remaining(after: progress)
                == .verify(range: period, metrics: [.stepCount, .bodyMass]))
        #expect(PausedSync.Operation.verify(range: period, metrics: nil).remaining(after: nil) == .verify(range: period, metrics: nil),
                "stopped before reading: everything again")
        #expect(PausedSync.Operation.sync.remaining(after: progress) == .sync, "Send everything again doesn't start over again")
        progress.finished = [.heartRate, .stepCount, .bodyMass]
        #expect(PausedSync.Operation.verify(range: period, metrics: nil).remaining(after: progress) == .sync, "only sending is left")
        let paused = PausedSync(.sync)
        #expect(paused.isCarriedOn(by: .sync, outcome: .done))
        #expect(!paused.isCarriedOn(by: .sync, outcome: .locked))
        #expect(!PausedSync(.resend(metrics: [.stepCount], period: period)).isCarriedOn(by: .sync, outcome: .done))
        let saved = try? JSONDecoder().decode(PausedSync.self, from: JSONEncoder().encode(PausedSync(.verify(range: period, metrics: [.bodyMass]))))
        #expect(saved?.operation == .verify(range: period, metrics: [.bodyMass]))
    }
}

/// A build's stamp stands in for the build number, which only changes at a release. Without one, the build number.
@Test func theVersionShowsTheBuildStampWhenThereIsOne() {
    #expect(ProcessDiagnostics.version(short: "0.1", build: "1", stamp: "0101.1200\n") == "0.1 (0101.1200)")
    #expect(ProcessDiagnostics.version(short: "0.1", build: "1", stamp: nil) == "0.1 (1)")
    #expect(ProcessDiagnostics.version(short: "0.1", build: "1", stamp: " \n") == "0.1 (1)")
}
