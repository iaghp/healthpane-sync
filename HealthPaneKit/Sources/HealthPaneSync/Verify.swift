import Foundation
import HealthPaneSecurity

/// Whole milliseconds since 1970, the precision times travel in. Both sides round to it before comparing:
/// a time goes out as a JSON number of milliseconds and comes back from SQLite as seconds, which can differ
/// from the original in the last bit.
public func milliseconds(_ date: Date) -> Int64 {
    let value = (date.timeIntervalSince1970 * 1000).rounded()
    return value.isFinite ? Int64(clamping: value) : 0
}

extension Int64 {
    fileprivate init(clamping value: Double) {
        if value >= 9.2e18 { self = .max } else if value <= -9.2e18 { self = .min } else { self = Int64(value) }
    }
}

/// What one side holds of one metric in one period: how many samples start in it, and two order-independent
/// hashes of them. Equal summaries mean the same samples with the same times and values, to within rounding.
/// A sample belongs to the period its start falls in, `[start, end)` in whole milliseconds, so no sample counts
/// in two periods. The hashes are wrapping sums of a 64-bit hash per sample, so the order samples are read in
/// doesn't matter, and the values are rounded to integers before hashing, so neither does floating point.
public struct PeriodSummary: Codable, Sendable, Equatable {
    public var metric: HealthMetric
    public var start: Date
    public var end: Date
    public var count: Int
    public var checksum: UInt64
    /// Sum of a hash of each sample's ID alone: equal when both sides hold the same samples, whatever their values.
    public var fingerprint: UInt64

    public init(metric: HealthMetric, period: DateInterval, tally: Tally) {
        self.metric = metric
        start = period.start
        end = period.end
        count = tally.count
        checksum = tally.checksum
        fingerprint = tally.fingerprint
    }

    public var period: DateInterval { DateInterval(start: start, end: max(start, end)) }

    public func matches(_ other: PeriodSummary) -> Bool {
        (count, checksum, fingerprint) == (other.count, other.checksum, other.fingerprint)
    }

    enum CodingKeys: String, CodingKey { case metric, start, end, count, checksum, fingerprint }

    // The hashes travel as 16 hex digits, so a reader in a language whose JSON numbers are doubles reads them exactly.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        metric = try container.decode(HealthMetric.self, forKey: .metric)
        start = try container.decode(Date.self, forKey: .start)
        end = try container.decode(Date.self, forKey: .end)
        count = try container.decode(Int.self, forKey: .count)
        func hash(_ key: CodingKeys) throws -> UInt64 {
            guard let value = UInt64(try container.decode(String.self, forKey: key), radix: 16) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "not 16 hex digits")
            }
            return value
        }
        checksum = try hash(.checksum)
        fingerprint = try hash(.fingerprint)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(metric, forKey: .metric)
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
        try container.encode(count, forKey: .count)
        try container.encode(Self.hex(checksum), forKey: .checksum)
        try container.encode(Self.hex(fingerprint), forKey: .fingerprint)
    }

    static func hex(_ value: UInt64) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}

extension PeriodSummary {
    /// Adds samples into a summary one at a time, so a month of heart rate never has to be held at once.
    public struct Tally: Sendable, Equatable {
        public private(set) var count = 0
        public private(set) var checksum: UInt64 = 0
        public private(set) var fingerprint: UInt64 = 0

        public init() {}

        public mutating func add(_ sample: HealthSample) {
            add(id: sample.id, start: milliseconds(sample.start), end: milliseconds(sample.end), value: sample.value,
                source: sample.source)
        }

        public mutating func add(id: UUID, start: Int64, end: Int64, value: Double, source: String?) {
            var idBytes = Data(capacity: 16)
            withUnsafeBytes(of: id.uuid) { idBytes.append(contentsOf: $0) }
            var bytes = idBytes
            for field in [start, end, Self.quantized(value)] {
                withUnsafeBytes(of: field.bigEndian) { bytes.append(contentsOf: $0) }
            }
            // A marker first, so a missing source and an empty one hash apart.
            if let source {
                bytes.append(1)
                bytes.append(contentsOf: source.utf8)
            } else {
                bytes.append(0)
            }
            count += 1
            checksum &+= Self.first64Bits(of: bytes)
            fingerprint &+= Self.first64Bits(of: idBytes)
        }

        public mutating func add(_ other: Tally) {
            count += other.count
            checksum &+= other.checksum
            fingerprint &+= other.fingerprint
        }

        /// A value in millionths, as an integer. Rounding first means the hash doesn't depend on the last bit of a
        /// double: SQLite, for one, stores -0.0 as the integer 0 and reads it back as 0.0. A millionth is far
        /// below any unit's resolution in Health, and far above a double's rounding error for its values.
        static func quantized(_ value: Double) -> Int64 {
            let scaled = (value * 1_000_000).rounded()
            return scaled.isNaN ? 0 : Int64(clamping: scaled)
        }

        private static func first64Bits(of bytes: Data) -> UInt64 {
            SealedEnvelope.digest(of: bytes).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
        }
    }
}

/// UTC rather than local time so period bounds stay stable across travel and daylight-saving changes.
/// Uses integer arithmetic (Howard Hinnant's civil-date algorithms) since it runs on every sample.
public enum UTCMonth {
    /// The month a time falls in, as months since year 0.
    public static func index(of date: Date) -> Int64 { index(ofMilliseconds: milliseconds(date)) }

    public static func index(ofMilliseconds ms: Int64) -> Int64 {
        let days = ms >= 0 ? ms / 86_400_000 : (ms - 86_399_999) / 86_400_000
        let (year, month) = civil(fromDays: days)
        return year * 12 + month - 1
    }

    public static func year(_ index: Int64) -> Int { Int(index >= 0 ? index / 12 : (index - 11) / 12) }

    public static func interval(_ index: Int64) -> DateInterval {
        DateInterval(start: start(index), end: start(index + 1))
    }

    /// Every month that overlaps `interval`, oldest first. A month that only touches its end isn't included.
    public static func months(overlapping interval: DateInterval) -> [DateInterval] {
        let first = index(of: interval.start)
        let last = index(ofMilliseconds: max(milliseconds(interval.end) - 1, milliseconds(interval.start)))
        return (first...last).map(Self.interval)
    }

    static func start(_ index: Int64) -> Date {
        let year = index >= 0 ? index / 12 : (index - 11) / 12
        let days = days(fromYear: year, month: index - year * 12 + 1)
        return Date(timeIntervalSince1970: TimeInterval(days) * 86_400)
    }

    /// Year and month (1-12) of a day counted from 1 January 1970.
    private static func civil(fromDays days: Int64) -> (Int64, Int64) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month)
    }

    /// The day counted from 1 January 1970 that a month starts on.
    private static func days(fromYear year: Int64, month: Int64) -> Int64 {
        let year = month <= 2 ? year - 1 : year
        let era = (year >= 0 ? year : year - 399) / 400
        let yearOfEra = year - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}

/// Complete list of a metric's Health sample IDs starting in `[start, end)`, sent during repair.
/// Informational only: the Mac uses it to identify Mac-only samples for user review rather than
/// deleting them automatically.
/// Large periods are split into self-contained sub-ranges (`PeriodManifest.split`) so each fits
/// inside one envelope and can be applied independently in any order.
public struct PeriodManifest: Codable, Sendable, Equatable {
    public var metric: HealthMetric
    public var start: Date
    public var end: Date
    public var ids: [UUID]

    public init(metric: HealthMetric, start: Date, end: Date, ids: [UUID]) {
        self.metric = metric
        self.start = start
        self.end = end
        self.ids = ids
    }

    /// Most IDs in one manifest: about 390 KB of JSON, well inside an envelope.
    public static let idsPerManifest = 10_000

    /// One or more manifests that together cover `period` and list every sample in it. A range boundary only falls
    /// between two different start times (whole milliseconds), since membership is by start.
    public static func split(_ metric: HealthMetric, period: DateInterval, samples: [(id: UUID, start: Int64)],
                             limit: Int = idsPerManifest) -> [PeriodManifest] {
        let sorted = samples.sorted { $0.start < $1.start }
        var manifests: [PeriodManifest] = []
        var current: [UUID] = []
        var currentStart = period.start
        for (index, sample) in sorted.enumerated() {
            if current.count >= limit, sample.start != sorted[index - 1].start {
                let boundary = Date(timeIntervalSince1970: TimeInterval(sample.start) / 1000)
                manifests.append(PeriodManifest(metric: metric, start: currentStart, end: boundary, ids: current))
                current = []
                currentStart = boundary
            }
            current.append(sample.id)
        }
        manifests.append(PeriodManifest(metric: metric, start: currentStart, end: period.end, ids: current))
        return manifests
    }
}

/// What the Mac found when it compared the iPhone's summaries with its own: the periods that differ. It travels
/// back to the iPhone sealed with the dataset key and signed by the Mac, as an envelope like any batch, and the
/// iPhone only acts on one that checks out against the Mac key it scanned when pairing.
public struct VerifyReport: Codable, Sendable, Equatable {
    public struct Difference: Codable, Sendable, Equatable, Hashable {
        public var metric: HealthMetric
        public var start: Date
        public var end: Date
        public var phoneCount: Int
        public var macCount: Int
        /// When the iPhone made the summary this answers (its batch's `createdAt`), so two checks of one period
        /// are told apart and each is repaired once.
        public var checked: Date

        public init(metric: HealthMetric, start: Date, end: Date, phoneCount: Int, macCount: Int, checked: Date) {
            self.metric = metric
            self.start = start
            self.end = end
            self.phoneCount = phoneCount
            self.macCount = macCount
            self.checked = checked
        }

        public var period: DateInterval { DateInterval(start: start, end: max(start, end)) }
    }

    /// The report's format: 2 since it lists the checks it answers by batch and the periods given up on. A report
    /// of another format, or anything else sealed with the dataset key, doesn't open as one.
    public var report = 2
    public var macID: UUID
    public var createdAt: Date
    /// The batches whose summaries the Mac has compared, as sequence numbers by stream (its UUID string): the
    /// newest `checksListed` of them. A check is answered when its batch is listed, whatever order checks arrived in.
    public var checked: [String: [UInt64]]
    public var differences: [Difference]
    /// Count of mismatching periods the Mac will not request repairs for until a later check matches:
    /// periods that exhausted `HealthDatabase.repairAttempts` and periods with only Mac-only extras.
    public var notRepaired: Int
    /// Earliest sample date held by the Mac so full verification covers months only the Mac holds.
    public var holdsSince: Date?
    /// The batches this Mac has applied in its newest streams (by UUID string), as runs of sequence numbers. It is
    /// the Mac's own word that each of those batches reached it, so the iPhone says its data is on the Mac from this,
    /// never from what a relay reports. Every batch is named, not just the newest: a later one that came over Wi-Fi
    /// says nothing about an earlier one still on the relay. `nil` from a Mac that doesn't say.
    public var received: [String: [ClosedRange<UInt64>]]?
    /// Timestamp when this Mac last detected pruned relay history and requested a full resend.
    /// Signed as part of the report so an untrusted relay cannot trigger full resends.
    public var missedHistory: Date?
    public var seeding: Seeding?
    public var holds: [String: Int]?
    public var sources: [String: Int]?
    /// The UTC years with a month counted in `notRepaired`. The count alone doesn't say where those months are, so
    /// without this nothing vouches for any year while it isn't zero. `nil` from a Mac that doesn't say.
    public var unrepaired: [Int]?

    public var held: [HealthMetric: Int] {
        Dictionary((holds ?? [:]).map { (HealthMetric(rawValue: $0.key), $0.value) }, uniquingKeysWith: +)
    }

    public struct Seeding: Codable, Sendable, Equatable {
        public var from: UUID
        public var done: Int
        public var total: Int
        /// Everything is copied. Kept saying so, so an iPhone that missed the last report still learns it.
        public var finished: Bool

        public init(from: UUID, done: Int, total: Int, finished: Bool) {
            self.from = from
            self.done = done
            self.total = total
            self.finished = finished
        }

        /// How much is copied, from 0 to 1 whatever the numbers say: they are another device's word.
        public var share: Double {
            total > 0 ? min(1, max(0, Double(done) / Double(total))) : 0
        }
    }

    /// Most check batches a report lists: more than a check of the whole history sends.
    public static let checksListed = 1_000

    public init(macID: UUID, createdAt: Date, checked: [String: [UInt64]], differences: [Difference], notRepaired: Int = 0,
                holdsSince: Date? = nil, received: [String: [ClosedRange<UInt64>]]? = nil) {
        self.macID = macID
        self.createdAt = createdAt
        self.checked = checked
        self.differences = differences
        self.notRepaired = notRepaired
        self.holdsSince = holdsSince
        self.received = received
    }

    /// A gap found after the last request needs a new one, since the iPhone may have answered that one already. But a
    /// new request at most once a day: the relay's word is all a Mac has for a gap, and one that kept saying so would
    /// otherwise have the iPhone resend its whole history on every sync. Until the day is up the gap waits, so call
    /// this again later with the same `lastGap`.
    public static func missedHistory(published: Date?, lastGap: Date?, now: Date) -> Date? {
        guard let lastGap, published.map({ lastGap > $0 }) ?? true else { return published }
        if let published, now.timeIntervalSince(published) < 86_400 { return published }
        return now
    }

    public func hasReceived(_ sequence: UInt64, of stream: UUID) -> Bool {
        received?[stream.uuidString]?.contains { $0.contains(sequence) } ?? false
    }

    public enum OpenError: Error, Equatable {
        case notFromThisMac
    }

    public func sealed(by sealer: EnvelopeSealer) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let ms = milliseconds(createdAt)
        return try sealer.seal(encoder.encode(self), streamID: macID, sequence: UInt64(max(ms, 0)), batchID: UUID()).encoded
    }

    /// `keyring` must trust only the paired Mac's signing key.
    public init(opening data: Data, keyring: Keyring, macID: UUID) throws {
        let envelope = try SealedEnvelope(encoded: data)
        guard envelope.header.producerID == macID else { throw OpenError.notFromThisMac }
        let plaintext = try EnvelopeOpener(keyring: keyring).open(envelope)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let report = try? decoder.decode(VerifyReport.self, from: plaintext), report.report == 2,
              report.macID == macID else { throw OpenError.notFromThisMac }
        self = report
    }
}

/// What the iPhone remembers of Verify between launches: which checks wait for the Mac's answer, the newest report it
/// took, and the differences it has dealt with, so a report fetched twice, or replayed, repairs each one once.
public struct VerifyLedger: Codable, Sendable, Equatable {
    /// Since when checks or repairs have waited. `nil` when nothing waits: every check sent is answered, and every
    /// difference the last answer listed is repaired or can't be from here.
    public private(set) var awaiting: Date?
    /// The newest report taken from each device, by its ID and the report's `createdAt`. An older one from the same
    /// device is ignored. Each device's own, so one whose clock runs ahead doesn't hide the others' reports.
    /// Optional, so a ledger saved before it decodes.
    private var lastReports: [String: Date]?
    public private(set) var answer: Answer?
    public private(set) var macHoldsSince: Date?
    private var stream: UUID?
    private var unanswered: [UInt64] = []
    /// Checks a full report retired without listing them: never confirmed. No later report can list them, so they count
    /// against every answer until a new run's checks, or a new stream, replace the answer. Optional, so a ledger saved
    /// before it decodes.
    private var unconfirmed: Int?
    private var owed: [String] = []
    /// Differences already repaired, and ones that can't be from here, by metric, period and the check they answer:
    /// the newest 500 of each.
    private var repaired: [String] = []
    private var skipped: [String] = []
    public var rolling = Rolling()

    /// Verify in the background, a little at a time (docs/verify.md): the last two months once a day, since recent
    /// data still changes, and otherwise one older month per chance, going back a month each time and starting over
    /// at the history's start. Each chance reads one or two months of every kind, never the whole history.
    public struct Rolling: Codable, Sendable, Equatable {
        public var recentCheckedAt: Date?
        public var monthsBack = 1

        public init() {}

        public mutating func next(now: Date, earliest: Date?) -> DateInterval {
            let current = UTCMonth.index(of: now)
            if recentCheckedAt.map({ now.timeIntervalSince($0) >= 86_400 || now < $0 }) ?? true {
                recentCheckedAt = now
                return DateInterval(start: UTCMonth.interval(current - 1).start, end: now)
            }
            monthsBack += 1
            // Ten years back without a known start, so the cycle still ends.
            let oldest = earliest.map(UTCMonth.index(of:)) ?? current - 120
            if current - Int64(monthsBack) < oldest { monthsBack = 2 }
            return UTCMonth.interval(current - Int64(monthsBack))
        }
    }

    public struct Answer: Codable, Sendable, Equatable {
        public var at: Date
        /// Periods that differ and are being repaired, and ones that differ and won't be: the Mac gave up after its
        /// repairs, or the iPhone can't vouch for the period (see `finished(_:with:)`).
        public var differences: Int
        public var notRepaired: Int
        /// Checks the Mac's report stopped listing before it confirmed them (it lists only the newest
        /// `VerifyReport.checksListed`): they may never have reached it, so the answer can't vouch for their months.
        public var unconfirmed: Int?

        public init(at: Date, differences: Int, notRepaired: Int, unconfirmed: Int? = nil) {
            self.at = at
            self.differences = differences
            self.notRepaired = notRepaired
            self.unconfirmed = unconfirmed
        }

        public var isMatch: Bool { differences == 0 && notRepaired == 0 && (unconfirmed ?? 0) == 0 }
    }

    public init() {}

    public private(set) var covered: Covered?

    public struct Covered: Codable, Sendable, Equatable {
        public var months: Int
        public var kinds: Int
        public var firstYear: Int
        public var lastYear: Int
    }

    /// How each UTC year last checked out, for the years drawn under Verify: `true` when every month checked in it
    /// matches, `false` when one differs or nothing vouches for it. A year not listed hasn't been checked. Kept across
    /// runs, so a check of the last 30 days leaves the older years as a check of everything found them. Optional, so
    /// a ledger saved before it decodes.
    public private(set) var checkedYears: [Int: Bool]?

    private mutating func noteYears(_ report: VerifyReport) {
        var years = checkedYears ?? [:]
        // Checks that went unconfirmed can't vouch for the years they covered.
        if let covered, covered.firstYear <= covered.lastYear {
            for year in covered.firstYear...covered.lastYear { years[year] = (unconfirmed ?? 0) == 0 }
        }
        // Nothing differs any more: what differed before has been repaired.
        if answer?.isMatch == true { for year in years.keys { years[year] = true } }
        for difference in report.differences { years[UTCMonth.year(UTCMonth.index(of: difference.start))] = false }
        // Months the Mac won't ask to repair are only counted, unless it names their years. Unnamed, one may be in
        // any year, so none is shown as matching.
        if report.notRepaired > 0 {
            if let named = report.unrepaired {
                for year in named { years[year] = false }
            } else {
                for year in years.keys { years[year] = false }
            }
        }
        checkedYears = years
    }

    /// A Verify run sent its checks. One that checked nothing (Health showed it no kind in full) leaves the last
    /// run's cover, as it leaves the last answer.
    public mutating func ran(_ result: SyncEngine.VerifyResult) {
        guard result.checks > 0, let months = result.months else { return }
        covered = Covered(months: result.checks, kinds: result.kinds,
                          firstYear: UTCMonth.year(months.lowerBound), lastYear: UTCMonth.year(months.upperBound))
    }

    public private(set) var answeredMissedHistory: Date?

    public private(set) var lastResend: Date?
    private var addedDevices: [String: Date]?
    /// By device ID: the latest request this iPhone answered by sending that device the batches kept for it
    /// (`sentKeptAgain`), and when it did. Apart from `answeredMissedHistory`, which is for every device: sending one
    /// device what it missed answers nothing another device asked.
    private var keptAnswers: [String: KeptAnswer]?

    private struct KeptAnswer: Codable, Sendable, Equatable {
        var request: Date
        var sent: Date
    }

    /// Whether `report` asks for the whole history again and this iPhone hasn't answered that request: the Mac
    /// repeats it in every report, and a relay can replay an old report, so each request is answered once.
    /// And at most once a day, whatever the reports say. A Mac asks at most once a day itself; this side of the limit
    /// keeps a paired device that has gone wrong, or been taken over, from making the iPhone read and send its whole
    /// history to every device at every sync. A request made within the day is answered when the day is up.
    public func owesEverything(to report: VerifyReport, now: Date = Date()) -> Bool {
        guard let missed = report.missedHistory, answeredMissedHistory.map({ missed > $0 }) ?? true else { return false }
        let kept = keptAnswers?[report.macID.uuidString]
        if let kept, missed <= kept.request { return false }
        if let added = addedDevices?[report.macID.uuidString], missed < added.addingTimeInterval(86_400) { return false }
        if let lastResend, now >= lastResend, now.timeIntervalSince(lastResend) < 86_400 { return false }
        // The same limit for the kept batches, by device: one that dates a new request in every report isn't sent
        // them at every sync.
        if let kept, now >= kept.sent, now.timeIntervalSince(kept.sent) < 86_400 { return false }
        return true
    }

    /// The iPhone started over at `now` for `report`'s request. Everything goes to every device again, so that answers
    /// whatever any of them asked before `now` too.
    public mutating func startedOver(for report: VerifyReport, at now: Date = Date()) {
        answeredMissedHistory = [answeredMissedHistory, report.missedHistory, now].compactMap { $0 }.max()
        lastResend = now
    }

    /// The iPhone answered `report`'s request at `now` by sending that device again the batches it had kept for it
    /// (`KeptBatches`). That answers this device only: another that asked before `now` still lacks what it missed, so
    /// nothing is noted for it, and the once-a-day limit this starts is this device's own.
    public mutating func sentKeptAgain(for report: VerifyReport, at now: Date = Date()) {
        guard let missed = report.missedHistory else { return }
        var answers = keptAnswers ?? [:]
        answers[report.macID.uuidString] = KeptAnswer(request: max(missed, now), sent: now)
        keptAnswers = answers
    }

    /// Records a newly paired device so initial relay-gap reports within its first 24 hours do not
    /// trigger a redundant full resend while initial sync or peer seeding is underway.
    public mutating func newDeviceAdded(_ id: UUID, at now: Date) {
        var added = (addedDevices ?? [:]).filter { now.timeIntervalSince($0.value) < 86_400 }
        added[id.uuidString] = now
        addedDevices = added
    }

    public var waitsForAnswer: Bool { !unanswered.isEmpty }

    /// A new stream (the iPhone started over) replaces the old one's checks: those no longer matter. A run's own checks
    /// start a new answer, so checks an earlier run never got confirmed stop counting against it; a repair's don't.
    public mutating func sent(checks: [UInt64], in stream: UUID, at date: Date = Date(), repair: Bool = false) {
        guard !checks.isEmpty else { return }
        if self.stream != stream {
            self.stream = stream
            unanswered = []
            unconfirmed = nil
        } else if !repair {
            unconfirmed = nil
        }
        unanswered = Array(Set(unanswered + checks)).sorted()
        awaiting = max(awaiting ?? date, date)
    }

    /// Takes a report from the Mac and returns the differences to repair now: at most `limit`, none dealt with before.
    /// It marks none of them: `finished(_:with:)` does, once a repair is queued, so one cut short is tried again.
    public mutating func take(_ report: VerifyReport, limit: Int = 4) -> [VerifyReport.Difference] {
        let device = report.macID.uuidString
        if let last = lastReports?[device], report.createdAt < last { return [] }
        lastReports = (lastReports ?? [:]).merging([device: report.createdAt]) { $1 }
        macHoldsSince = report.holdsSince
        if let stream, let listed = report.checked[stream.uuidString], let oldest = listed.min() {
            let answered = Set(listed)
            unanswered.removeAll { answered.contains($0) }
            // Retire checks older than a full report window so waiting does not stall forever, marking them unconfirmed.
            if listed.count >= VerifyReport.checksListed {
                let retired = unanswered.filter { $0 < oldest }.count
                unanswered.removeAll { $0 < oldest }
                if retired > 0 { unconfirmed = (unconfirmed ?? 0) + retired }
            }
        }
        let open = report.differences.filter { !repaired.contains(Self.key($0)) && !skipped.contains(Self.key($0)) }
        if unanswered.isEmpty {
            let skippedHere = report.differences.filter { skipped.contains(Self.key($0)) }.count
            answer = Answer(at: report.createdAt, differences: report.differences.count - skippedHere,
                            notRepaired: report.notRepaired + skippedHere, unconfirmed: unconfirmed)
            owed = open.map(Self.key)
            noteYears(report)
        }
        settle()
        return Array(open.prefix(limit))
    }

    /// A repair of `difference` returned `result`. Repaired when its manifests are in the outbox, which sends them in
    /// time even if this send failed. Skipped when the iPhone can't vouch for the period (`result.unreadable`): it
    /// stays a difference, shown as not repaired. Left for the next report when Health kept changing.
    public mutating func finished(_ difference: VerifyReport.Difference, with result: SyncEngine.VerifyResult) {
        let key = Self.key(difference)
        if result.manifests > 0 {
            repaired = Array((repaired + [key]).suffix(500))
        } else if !result.unreadable.isEmpty {
            skipped = Array((skipped + [key]).suffix(500))
            if owed.contains(key), var answer {
                answer.differences -= 1
                answer.notRepaired += 1
                self.answer = answer
            }
        } else {
            return
        }
        owed.removeAll { $0 == key }
        settle()
    }

    private mutating func settle() {
        if unanswered.isEmpty && owed.isEmpty { awaiting = nil }
    }

    private static func key(_ difference: VerifyReport.Difference) -> String {
        "\(difference.metric.rawValue) \(milliseconds(difference.start)) \(milliseconds(difference.end)) \(milliseconds(difference.checked))"
    }
}
