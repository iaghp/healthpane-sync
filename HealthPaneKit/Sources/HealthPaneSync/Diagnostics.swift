import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Never Health data: no values, no sample contents, no names of medications, sources or places. Only the
/// names of kinds of data (`HealthMetric.rawValue`), counts, sizes, times, batch numbers and the names of
/// errors, never their messages.
public struct DiagnosticsEntry: Codable, Sendable, Equatable {
    public enum Event: String, Codable, Sendable {
        case launch, wake, sync, receive, error
    }

    /// The format of a line. Bumped when a field's meaning changes. 2: sequence numbers as runs (`SequenceRuns`)
    /// rather than a lowest and highest, which hid gaps.
    public static let currentVersion = 2

    public var v = Self.currentVersion
    public var at: Date
    public var event: Event
    public var launch: Launch?
    public var wake: Wake?
    public var sync: PhoneSync?
    public var receive: MacReceive?
    public var context: String?
    public var error: String?

    public init(at: Date = Date(), event: Event, launch: Launch? = nil, wake: Wake? = nil, sync: PhoneSync? = nil,
                receive: MacReceive? = nil, context: String? = nil, error: String? = nil) {
        self.at = at
        self.event = event
        self.launch = launch
        self.wake = wake
        self.sync = sync
        self.receive = receive
        self.context = context
        self.error = error
    }

    public static func failure(_ error: any Error, in context: String, at date: Date = Date()) -> DiagnosticsEntry {
        DiagnosticsEntry(at: date, event: .error, context: context, error: describe(error))
    }

    public struct Launch: Codable, Sendable, Equatable {
        public var app: String
        public var os: String
        /// The model identifier, such as "iPhone16,1" or "Mac15,6". Never the device's name.
        public var device: String
        public var background: Bool?
        public var upgradedFrom: Int?
        public var openSeconds: Double?
        public var databaseBytes: Int?

        public init(background: Bool? = nil, upgradedFrom: Int? = nil, openSeconds: Double? = nil, databaseBytes: Int? = nil) {
            self.app = ProcessDiagnostics.appVersion
            self.os = ProcessDiagnostics.os
            self.device = ProcessDiagnostics.model
            self.background = background
            self.upgradedFrom = upgradedFrom
            self.openSeconds = openSeconds
            self.databaseBytes = databaseBytes
        }
    }

    public struct Wake: Codable, Sendable, Equatable {
        public enum Via: String, Codable, Sendable {
            case health
            case refresh
            case iCloud, relay
            case carryOn
        }

        public var via: Via
        public var types: [String]?
        public var sent: Date?
        public var appState: String

        public init(via: Via, types: Set<HealthMetric>? = nil, sent: Date? = nil, appState: String) {
            self.via = via
            self.types = types?.map(\.rawValue).sorted()
            self.sent = sent
            self.appState = appState
        }
    }

    /// The name of an error, without its message or anything it carries: an error's message or payload can
    /// hold a path, an address or text from elsewhere. An enum's case names, as in
    /// "ReceiveError.envelope.badSignature"; anything else its type and its `NSError` domain and code.
    public static func describe(_ error: any Error) -> String {
        if error is CancellationError { return "cancelled" }
        let type = String(reflecting: Swift.type(of: error))
        if Mirror(reflecting: error).displayStyle == .enum { return "\(type).\(caseName(error))" }
        let error = error as NSError
        return "\(type) \(error.domain) \(error.code)"
    }

    /// An enum value's case name, and its payload's when that is an enum too. Never the payload itself.
    private static func caseName(_ value: Any) -> String {
        let mirror = Mirror(reflecting: value)
        guard let child = mirror.children.first, let label = child.label else {
            // A case without a payload prints as its name, unless the type describes itself, which could say anything.
            if value is CustomStringConvertible || value is CustomDebugStringConvertible { return "?" }
            return String(describing: value)
        }
        return Mirror(reflecting: child.value).displayStyle == .enum ? "\(label).\(caseName(child.value))" : label
    }
}

func streamPrefix(_ stream: UUID) -> String {
    String(stream.uuidString.prefix(8))
}

/// Sequence numbers as runs of consecutive numbers, lowest first: batches 1 and 3 are `[[1, 1], [3, 3]]`, never
/// `1...3`, so a batch missing between two others shows when the two logs are compared.
/// At most `limit` runs, to keep a line small however gappy the numbers. A number that would start one more is
/// left out and `more` is set: the list is then incomplete, and says so rather than merging runs into a guess.
public struct SequenceRuns: Codable, Sendable, Equatable {
    public static let limit = 32

    public private(set) var runs: [ClosedRange<UInt64>] = []
    /// `true` when some numbers were left out. `nil` rather than `false`, so a complete list doesn't carry it.
    public private(set) var more: Bool?

    public init(_ runs: [ClosedRange<UInt64>] = []) {
        for run in runs { insert(run) }
    }

    public var isEmpty: Bool { runs.isEmpty }

    public mutating func insert(_ number: UInt64) {
        insert(number...number)
    }

    public mutating func insert(_ range: ClosedRange<UInt64>) {
        var joined = range
        var others: [ClosedRange<UInt64>] = []
        for run in runs {
            if run.touches(joined) {
                joined = min(run.lowerBound, joined.lowerBound)...max(run.upperBound, joined.upperBound)
            } else {
                others.append(run)
            }
        }
        guard others.count < Self.limit else {
            more = true
            return
        }
        runs = (others + [joined]).sorted { $0.lowerBound < $1.lowerBound }
    }

    public mutating func formUnion(_ other: SequenceRuns) {
        for run in other.runs { insert(run) }
        if other.more == true { more = true }
    }
}

private extension ClosedRange<UInt64> {
    /// Overlapping, or next to each other with no number between. Written without `+ 1` so it can't overflow.
    func touches(_ other: ClosedRange<UInt64>) -> Bool {
        (lowerBound <= other.upperBound || lowerBound - other.upperBound == 1)
            && (other.lowerBound <= upperBound || other.lowerBound - upperBound == 1)
    }
}

public struct PhoneSync: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case sync
        case resend
        case everything
        case verify
        case repair
    }

    /// What asked for the sync. A sync can serve several: requests that come while one runs join the next.
    public enum Trigger: String, Codable, Sendable {
        case syncNow, appOpened, healthChange, refresh, iCloudWake, relayWake, paired, healthAccess, medications,
             sendAgain, sendEverything, verify, rollingVerify, report, carryOn
    }

    public enum Outcome: String, Codable, Sendable {
        case done
        /// Read or sent part, then a send failed or iOS stopped it; the rest goes with the next sync.
        case interrupted
        case failed
        /// Reading stopped because the iPhone was locked, when HealthKit can't be read: normal for a background wake.
        case locked
        case stopped
        /// The Mac was forgotten, or the sync started over, while it ran; or there was no Mac to send to.
        case abandoned
    }

    public var id: String
    public var kind: Kind
    public var triggers: [Trigger]
    /// The kinds of data asked for. `nil`: every kind.
    public var only: [String]?
    public var start: Date
    public var end: Date?
    public var seconds: Double?
    public var live: Bool
    public var continuedTask: Bool
    public var startState: String
    public var endState: String?
    public var lockedAtEnd: Bool?
    /// The sync before this one ended without saving its counts: iOS stopped the app mid-sync.
    public var previousCutShort: Bool?

    /// The batch stream's first eight characters, and the sequence numbers this sync read into batches and sent, as runs.
    /// Sent can include batches an earlier sync left. The Mac's log has the same numbers, by stream.
    public var stream: String?
    public var queued: SequenceRuns?
    public var sent: SequenceRuns?
    public var batchesQueued = 0
    public var batchesSent = 0
    public var bytesSent = 0
    public var viaRelay = 0
    public var waiting = 0
    public var kindsRead = 0
    public var samples: [String: Int] = [:]
    public var pages: [String: Int] = [:]
    public var stoppedReading: String?

    public var outcome: Outcome?
    public var error: String?
    public var footprintBytes: Int?
    public var thermal: String?

    /// Verify and repair: summaries sent, kinds left unchecked (Health kept changing, or showed none), manifests sent,
    /// the periods differing in the Mac's report, and the periods repaired, as "heartRate 2026-10" (UTC months).
    public var checks: Int?
    public var unsteady: [String]?
    public var unreadable: [String]?
    public var manifests: Int?
    public var differences: Int?
    public var repaired: [String]?

    public init(kind: Kind, triggers: Set<Trigger>, only: Set<HealthMetric>?, live: Bool, continuedTask: Bool,
                startState: String, start: Date = Date()) {
        id = String(UUID().uuidString.prefix(8))
        self.kind = kind
        self.triggers = triggers.sorted { $0.rawValue < $1.rawValue }
        self.only = only?.map(\.rawValue).sorted()
        self.start = start
        self.live = live
        self.continuedTask = continuedTask
        self.startState = startState
    }

    public mutating func record(_ progress: SyncEngine.Progress) {
        stream = progress.stream.map(streamPrefix)
        queued = progress.queuedSequences.isEmpty ? nil : progress.queuedSequences
        sent = progress.sentSequences.isEmpty ? nil : progress.sentSequences
        batchesQueued = progress.batchesQueued
        batchesSent = progress.sent
        bytesSent = progress.bytesSent
        waiting = progress.waiting
        kindsRead = progress.finished.count
        samples = Dictionary(uniqueKeysWithValues: progress.samplesRead.filter { $0.value > 0 }.map { ($0.key.rawValue, $0.value) })
        pages = Dictionary(uniqueKeysWithValues: progress.pagesRead.filter { $0.value > 0 }.map { ($0.key.rawValue, $0.value) })
        stoppedReading = progress.reading?.rawValue
    }

    public mutating func record(_ result: SyncEngine.VerifyResult) {
        checks = result.checks
        unsteady = result.unsteady.isEmpty ? nil : result.unsteady.map(\.rawValue)
        unreadable = result.unreadable.isEmpty ? nil : result.unreadable.map(\.rawValue)
        manifests = result.manifests == 0 ? nil : result.manifests
        batchesQueued = result.flush.queued
    }

    /// A period as the log names it: "heartRate 2026-10", its UTC month.
    public static func name(_ metric: HealthMetric, _ period: DateInterval) -> String {
        let month = UTCMonth.index(of: period.start)
        let year = month >= 0 ? month / 12 : (month - 11) / 12
        return "\(metric.rawValue) \(year)-\(String(format: "%02d", Int(month - year * 12 + 1)))"
    }

    /// Closes the record: how it ended, and the process's state then. A read that failed with the iPhone locked ended
    /// because of the lock, so it is logged as `locked`, apart from failures worth looking into.
    public mutating func end(_ outcome: Outcome, error: (any Error)? = nil, endState: String, locked: Bool, at date: Date = Date()) {
        self.outcome = outcome == .failed && locked ? .locked : outcome
        self.error = error.map(DiagnosticsEntry.describe)
        end = date
        seconds = (date.timeIntervalSince(start) * 1000).rounded() / 1000
        self.endState = endState
        lockedAtEnd = locked
        footprintBytes = ProcessDiagnostics.footprint()
        thermal = ProcessDiagnostics.thermalState
    }
}

/// What the Mac received and applied over a burst of receive passes: during a sync the Mac runs a pass for
/// about every batch, so a line per pass would fill the log in one whole-history sync. Written once the
/// burst has been quiet for a while (see `MacModel`).
public struct MacReceive: Codable, Sendable, Equatable {
    public var start: Date
    public var end: Date
    public var passes = 0
    public var applySeconds = 0.0
    public var wifi = 0
    public var wifiBytes = 0
    public var relay = 0
    public var pulled = 0
    public var bytes = 0
    public var applied = 0
    /// Envelopes kept for later at the end (a newer app, an unknown device or key, waiting for an update).
    public var held = 0
    public var rejected: [String: Int] = [:]
    public var upserts = 0
    public var deletions = 0
    public var streams: [String: SequenceRuns] = [:]
    public var checks = 0
    public var manifests = 0
    public var differences: Int?
    public var databaseBytes: Int?
    public var footprintBytes: Int?

    public init(at date: Date = Date()) {
        start = date
        end = date
    }

    public mutating func arrived(_ count: Int = 1, bytes: Int? = nil, viaRelay: Bool, at date: Date = Date()) {
        if viaRelay {
            relay += count
        } else {
            wifi += count
            wifiBytes += bytes ?? 0
        }
        end = max(end, date)
    }

    public mutating func add(_ result: Inbox.ReceiveResult, seconds: Double, at date: Date = Date()) {
        passes += 1
        applySeconds = ((applySeconds + seconds) * 1000).rounded() / 1000
        pulled += result.pulled
        bytes += result.bytes
        applied += result.applied
        held = result.held
        upserts += result.upserts
        deletions += result.deletions
        checks += result.checks
        manifests += result.manifests
        for rejection in result.rejected {
            rejected[DiagnosticsEntry.describe(rejection.reason), default: 0] += 1
        }
        for (stream, runs) in result.sequences {
            streams[streamPrefix(stream), default: SequenceRuns()].formUnion(runs)
        }
        end = max(end, date)
    }
}

/// Local JSON Lines diagnostics log capped at `limit` bytes. Never leaves the device unless explicitly exported.
/// Each line is appended to the file; once it would pass `limit`, one rewrite keeps the newer half. Lines
/// written with `hold` wait in memory and go with the next `write`, so a wake and the sync it starts are
/// one write to flash. Failing to write never stops anything: the line is dropped.
@MainActor
public final class DiagnosticsLog {
    public let file: URL
    private let limit: Int
    private var pending = Data()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    public init(file: URL, limit: Int = 512 * 1024) {
        self.file = file
        self.limit = limit
    }

    public func hold(_ entry: DiagnosticsEntry) {
        guard let line = try? encoder.encode(entry) else { return }
        pending.append(line)
        pending.append(UInt8(ascii: "\n"))
    }

    public func write(_ entry: DiagnosticsEntry) {
        hold(entry)
        flush()
    }

    public func flush() {
        guard !pending.isEmpty else { return }
        defer { pending.removeAll() }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd(), Int(size) + pending.count <= limit {
                try? handle.write(contentsOf: pending)
                return
            }
        }
        // The first line, or over the limit: keep the newer half, from the start of a line.
        var data = (try? Data(contentsOf: file)) ?? Data()
        data.append(pending)
        if data.count > limit {
            let half = data.index(data.endIndex, offsetBy: -limit / 2)
            let cut = data[half...].firstIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.endIndex
            data = Data(data[cut...])
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    public enum ExportError: Error {
        case destinationIsTheLog
    }

    /// Copies the log, and anything held, to `destination` for sharing or saving. The log is at most `limit`
    /// bytes, so it's read whole first and then replaces `destination` in one atomic write: a failure leaves an
    /// earlier export there as it was, and the log can never be written over itself.
    /// With `since`, only the lines written at or after it, held ones included. A line whose time can't be read is
    /// kept: better too much than a silent hole.
    public func export(to destination: URL, since: Date? = nil) throws {
        guard !isLog(destination) else { throw ExportError.destinationIsTheLog }
        var data = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : Data()
        data.append(pending)
        flush()
        if let since { data = Self.lines(of: data, since: since) }
        try data.write(to: destination, options: .atomic)
    }

    private static func lines(of log: Data, since: Date) -> Data {
        struct Line: Decodable { var at: Date }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var kept = Data()
        for line in log.split(separator: UInt8(ascii: "\n")) {
            // Times are written to the whole second, so a line stamped less than a second before `since` may be from after it.
            if let at = try? decoder.decode(Line.self, from: line).at, at.addingTimeInterval(1) <= since { continue }
            kept.append(line)
            kept.append(UInt8(ascii: "\n"))
        }
        return kept
    }

    /// `url` names the log's file: the same path once `..` and links are resolved, or, if it exists, the same
    /// file by another name (a case-insensitive volume, a hard link).
    private func isLog(_ url: URL) -> Bool {
        func resolved(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        if resolved(url) == resolved(file) { return true }
        func identity(_ url: URL) -> [AnyHashable]? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let device = attributes[.systemNumber] as? AnyHashable, let inode = attributes[.systemFileNumber] as? AnyHashable
            else { return nil }
            return [device, inode]
        }
        return identity(url).map { $0 == identity(file) } ?? false
    }

    public var size: Int {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int) ?? 0
    }

    /// "HealthPane-iPhone-diagnostics-2026-11-20.jsonl", the date in UTC like the log's times.
    nonisolated public static func exportName(device: String, at date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        return "HealthPane-\(device)-diagnostics-\(formatter.string(from: date)).jsonl"
    }
}

public enum ProcessDiagnostics {
    /// "1.0 (12)", or "1.0 (0101.1200)" when stamped with `build-stamp.txt` (generated at build time; see project.yml).
    /// Distinguishes local builds that share the same marketing and build version numbers.
    public static var appVersion: String {
        let info = Bundle.main.infoDictionary
        return version(short: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String,
                       stamp: Bundle.main.url(forResource: "build-stamp", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) })
    }

    static func version(short: String?, build: String?, stamp: String?) -> String {
        let stamp = stamp?.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(short ?? "?") (\(stamp.flatMap { $0.isEmpty ? nil : $0 } ?? build ?? "?"))"
    }

    /// The physical memory footprint, the figure Activity Monitor and Xcode show. `nil` where it can't be read.
    public static func footprint() -> Int? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : nil
        #else
        return nil
        #endif
    }

    public static var thermalState: String? {
        #if canImport(Darwin)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        #else
        nil
        #endif
    }

    public static var os: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let name = "iOS"
        #elseif os(macOS)
        let name = "macOS"
        #else
        let name = "Linux"
        #endif
        return "\(name) \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// Hardware model identifier ("iPhone16,1", "Mac15,6"), never the user-assigned device name.
    public static var model: String {
        #if canImport(Darwin)
        #if os(macOS)
        let key = "hw.model"
        #else
        let key = "hw.machine"
        #endif
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        var bytes = [UInt8](repeating: 0, count: max(size, 1))
        sysctlbyname(key, &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        #else
        return "unknown"
        #endif
    }
}
