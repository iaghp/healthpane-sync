import Foundation
import HealthPaneSync

public enum Period: Sendable, CaseIterable {
    case hour, day, week, month, year

    var component: Calendar.Component {
        switch self {
        case .hour: .hour
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
    }

    /// Hourly buckets are measured from each local midnight so hourly bars always sum to the daily total,
    /// including across daylight-saving transitions where a day has a non-24-hour duration.
    public func intervals(covering interval: DateInterval, calendar: Calendar = .current) -> [DateInterval] {
        if self == .hour {
            return Period.day.intervals(covering: interval, calendar: calendar).flatMap { day in
                stride(from: 0, to: day.duration, by: 3600).map {
                    DateInterval(start: day.start + $0, end: min(day.start + $0 + 3600, day.end))
                }
            }.filter { $0.end > interval.start && $0.start < interval.end }
        }
        var intervals: [DateInterval] = []
        var current = calendar.dateInterval(of: component, for: interval.start)
        while let period = current, period.start < interval.end {
            intervals.append(period)
            current = calendar.dateInterval(of: component, for: period.end)
        }
        return intervals
    }
}

public struct Rollup: Sendable, Equatable {
    public var interval: DateInterval
    /// How many samples went into `value`. For sleep, how many nights.
    public var count: Int
    /// Depends on the metric's `aggregation`; for sleep, the average time asleep per night, in seconds. `nil` without data.
    /// For activity, sources that measured the same thing count once (see `sourcesOverlap`), unless one source was asked
    /// for alone. Category samples whose value says it didn't happen (a symptom marked not present, an hour not stood)
    /// aren't counted.
    public var value: Double?
    /// The lowest and highest sample (for sleep, the shortest and longest night).
    /// `nil` for totals and for periods without data.
    public var minimum: Double?
    public var maximum: Double?
}

public enum SleepStage: Int, Sendable, CaseIterable {
    case inBed = 0, asleepUnspecified = 1, awake = 2, core = 3, deep = 4, rem = 5

    public var isAsleep: Bool {
        switch self {
        case .asleepUnspecified, .core, .deep, .rem: true
        case .inBed, .awake: false
        }
    }
}

/// Nights are attributed to their wake-up day (sleep starting from 6 PM the previous evening to 6 PM
/// that day). Sources are combined according to `SourceChoice` using Apple Health's precedence rules
/// so overlapping segments are never double-counted.
public struct SleepRollup: Sendable, Equatable {
    public var interval: DateInterval
    public var nights: Int
    /// Time in each stage, in seconds, added up over those nights.
    public var durations: [SleepStage: TimeInterval]
    /// Of those nights, the ones with time in bed recorded: the Watch doesn't record it, so an average of time in bed
    /// over every night would be too low.
    public var nightsInBed = 0

    public var asleep: TimeInterval {
        durations.filter(\.key.isAsleep).values.reduce(0, +)
    }

    public var averageAsleepPerNight: TimeInterval? {
        nights > 0 ? asleep / Double(nights) : nil
    }
}

public enum SourceChoice: Sendable, Hashable {
    /// Combines all sources. Cumulative activity metrics deduplicate overlapping sources per hour
    /// (`sourcesOverlap`); other cumulative metrics sum all entries; averages include all readings
    /// without unit/method conversion (for example, SDNN and RMSSD HRV readings are averaged together).
    ///
    /// Sleep uses Apple Health's default source priority: manual entries, Apple devices, then third-party
    /// apps (preferring staged sleep, then longer asleep duration). Higher-ranked sources take precedence
    /// at each instant so lower-ranked sources only fill gaps; time in bed is the union across all sources.
    case combined
    case only(String)
}

public struct SampleSource: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    /// From the start of its first sample of that metric to the end of its last.
    public var recorded: ClosedRange<Date>?

    public init(id: String, name: String, recorded: ClosedRange<Date>? = nil) {
        self.id = id
        self.name = name
        self.recorded = recorded
    }

    /// Health's default ranking: entered by hand first, then Apple's own devices, then everything else.
    var tier: Int {
        if id == "com.apple.Health" { return 0 }
        return id.hasPrefix("com.apple.health.") ? 1 : 2
    }

    /// Apple hardware sources share the `com.apple.health.` prefix; `watch` distinguishes an Apple Watch
    /// (identified via Watch-only metrics such as HRV or sleep stages) from other Apple devices. Third-party
    /// apps use the last non-generic identifier segment (for example, `com.whoop.iphone` -> "Whoop").
    public static func name(for id: String, watch: Bool) -> String {
        if id == "com.apple.Health" { return "Entered in Health" }
        if id == "com.apple.mobiletimer" { return "Clock (Bedtime)" }
        if id.hasPrefix("com.apple.health.") { return watch ? "Apple Watch" : "Apple device" }
        let parts = id.split(separator: ".").map(String.init)
        let generic: Set = ["iphone", "ios", "app", "mobile", "ipad", "watchkitapp", "health"]
        guard let part = parts.last(where: { !generic.contains($0.lowercased()) }) ?? parts.last else { return "Unknown source" }
        return part.prefix(1).uppercased() + part.dropFirst()
    }
}

extension HealthMetric {
    public var isCumulative: Bool {
        switch aggregation {
        case .sum, .duration, .occurrences, .workout: true
        case .average, .sleep: false
        }
    }

    /// Whether multiple sources commonly record the same underlying activity and must be deduplicated
    /// rather than summed (such as iPhone and Apple Watch counting the same steps or distance).
    /// Non-activity cumulative metrics (water, caffeine, symptoms, doses, mindfulness) represent distinct
    /// logged entries and are summed across sources.
    public var sourcesOverlap: Bool { category == .activity }
}

extension HealthDatabase {
    /// Sleep by the hour is always empty, since a night belongs to a whole day. `source` says whose samples count:
    public func rollups(of metric: HealthMetric, by period: Period, in interval: DateInterval,
                        source: SourceChoice = .combined, calendar: Calendar = .current) throws -> [Rollup] {
        let periods = period.intervals(covering: interval, calendar: calendar)
        if metric.aggregation == .sleep {
            return try nights(in: periods, by: period, source: source, calendar: calendar).map(\.rollup)
        }
        if metric.isCumulative {
            return try totals(of: metric, in: periods, by: period, source: source, calendar: calendar)
        }
        let statement = try connection.statement("""
            SELECT COUNT(*), AVG(value), MIN(value), MAX(value) FROM samples
            WHERE metric = ?1 AND start >= ?2 AND start < ?3 AND (?4 IS NULL OR source = ?4)
            """)
        return try periods.map { period in
            var rollup = Rollup(interval: period, count: 0)
            try statement.forEachRow(key(metric), .date(period.start), .date(period.end), key(source)) { row in
                rollup.count = row.int(0)
                if rollup.count > 0 {
                    rollup.value = row.double(1)
                    rollup.minimum = row.double(2)
                    rollup.maximum = row.double(3)
                }
            }
            return rollup
        }
    }

    /// For sleep, last night.
    public func today(_ metric: HealthMetric, now: Date = .now, calendar: Calendar = .current) throws -> Rollup {
        let today = calendar.dateInterval(of: .day, for: now)!
        return try rollups(of: metric, by: .day, in: today, calendar: calendar)[0]
    }

    /// By the hour it is always empty, since a night belongs to a whole day.
    public func sleep(by period: Period, in interval: DateInterval, source: SourceChoice = .combined,
                      calendar: Calendar = .current) throws -> [SleepRollup] {
        try nights(in: period.intervals(covering: interval, calendar: calendar), by: period, source: source,
                   calendar: calendar).map(\.sleep)
    }

    /// Adding up the segments per stage gives exactly that night's `SleepRollup.durations`, apart from
    /// `.inBed`. So a night whose source only recorded time in bed has no segments, though it
    /// still counts as a night there.
    public func sleepSegments(wakingOn day: Date, source: SourceChoice = .combined,
                              calendar: Calendar = .current) throws -> [SleepSegment] {
        let wakeUpDay = calendar.dateInterval(of: .day, for: day)!
        let sources = try sleepSamples(wakingFrom: wakeUpDay.start, to: wakeUpDay.end, calendar: calendar)
        return sources[wakeUpDay.start].flatMap { ranked($0, source) }.map(segments(of:)) ?? []
    }

    /// Duplicate display names (such as multiple Apple Watches over time) are numbered starting from the
    /// most recently used ("Apple Watch", "Apple Watch 2"). Sources with no displayable values (such as
    /// sleep sources recording only `.inBed` or metrics recording only absent values) are omitted here,
    /// though their samples still contribute to `.combined`.
    public func sources(of metric: HealthMetric) throws -> [SampleSource] {
        // Identify Apple Watch sources via metrics only Apple Watch records (HRV and sleep stages).
        var watches: Set<String> = []
        let stages = [SleepStage.core, .deep, .rem].map { "\($0.rawValue)" }.joined(separator: ", ")
        for (metric, values) in [(HealthMetric.heartRateVariabilitySDNN, ""), (.sleepAnalysis, "AND value IN (\(stages))")] {
            try connection.statement("SELECT DISTINCT source FROM samples WHERE metric = ? AND source IS NOT NULL \(values)")
                .forEachRow(key(metric)) { row in
                    if let id = name(in: row, at: 0) { watches.insert(id) }
                }
        }

        let nothing = metric.aggregation == .sleep ? Double(SleepStage.inBed.rawValue) : metric.entry?.absentValue
        var sources: [SampleSource] = []
        try connection.statement("""
            SELECT source, MIN(start), MAX(end) FROM samples
            WHERE metric = ?1 AND source IS NOT NULL GROUP BY source HAVING ?2 IS NULL OR MAX(value != ?2) = 1
            """).forEachRow(key(metric), nothing.map(SQLValue.double) ?? .null) { row in
            guard let id = name(in: row, at: 0) else { return }
            sources.append(SampleSource(id: id, name: SampleSource.name(for: id, watch: watches.contains(id)),
                                        recorded: row.date(1)...max(row.date(1), row.date(2))))
        }
        sources.sort { a, b in
            let x = (a.tier, a.name), y = (b.tier, b.name)
            return x != y ? x < y : (a.recorded?.upperBound ?? .distantPast, a.id) > (b.recorded?.upperBound ?? .distantPast, b.id)
        }
        var seen: [String: Int] = [:]
        for index in sources.indices {
            seen[sources[index].name, default: 0] += 1
            if let count = seen[sources[index].name], count > 1 { sources[index].name += " \(count)" }
        }
        return sources
    }

    /// For overlapping activity metrics (`sourcesOverlap`), takes the maximum per-source hourly total so
    /// Watch and iPhone readings are not double-counted; other cumulative metrics sum across all sources.
    /// Hours are anchored to local midnight so hourly, daily, and multi-day totals remain consistent.
    private func totals(of metric: HealthMetric, in periods: [DateInterval], by period: Period,
                        source: SourceChoice, calendar: Calendar) throws -> [Rollup] {
        let measure = switch metric.aggregation {
        case .duration: "(end - start) / 60"
        case .occurrences: "1"
        case .sum, .workout, .average, .sleep: "value"
        }
        // Innermost: each source's total per hour of the day. Then per hour the highest of those (when
        // sources overlap) or all of them added up, then the sum of the hours.
        let perHour = metric.sourcesOverlap ? "MAX" : "SUM"
        let statement = try connection.statement("""
            SELECT SUM(hourly), SUM(count) FROM (
                SELECT \(perHour)(total) AS hourly, SUM(count) AS count FROM (
                    SELECT CAST((start - ?1) / 3600 AS INTEGER) AS hour, SUM(\(measure)) AS total, COUNT(*) AS count
                    FROM samples WHERE metric = ?2 AND start >= ?1 AND start < ?3 AND (?4 IS NULL OR value != ?4)
                        AND (?5 IS NULL OR source = ?5)
                    GROUP BY hour, source
                ) GROUP BY hour
            )
            """)
        let absent = metric.entry?.absentValue.map(SQLValue.double) ?? .null
        return try periods.map { interval in
            var rollup = Rollup(interval: interval, count: 0)
            // An hourly bar starts a whole number of hours after its midnight, so counting from its
            // own start gives it the same single hour, and the same best source, as its day's total.
            let days = period == .hour ? [interval] : Period.day.intervals(covering: interval, calendar: calendar)
            for day in days {
                try statement.forEachRow(.date(day.start), key(metric), .date(day.end), absent, key(source)) { row in
                    if !row.isNull(0) {
                        rollup.value = (rollup.value ?? 0) + row.double(0)
                        rollup.count += row.int(1)
                    }
                }
            }
            return rollup
        }
    }

    /// Sleep per period, from `source`. A night counts only when that source recorded it. Hourly periods stay
    /// empty: a night is filed under the midnight that starts its wake-up day, which would land it in the first hour.
    private func nights(in periods: [DateInterval], by period: Period, source: SourceChoice,
                        calendar: Calendar) throws -> [NightGroup] {
        var groups = periods.map { NightGroup(interval: $0) }
        guard period != .hour, let first = periods.first, let last = periods.last else { return groups }

        let nights = try sleepSamples(wakingFrom: first.start, to: last.end, calendar: calendar)
        var index = 0
        for (night, sources) in nights.sorted(by: { $0.key < $1.key }) {
            while index < groups.count, night >= groups[index].interval.end { index += 1 }
            guard index < groups.count else { break }
            guard let night = ranked(sources, source) else { continue }
            groups[index].add(durations(of: night))
        }
        return groups
    }

    private func sleepSamples(wakingFrom start: Date, to end: Date,
                              calendar: Calendar) throws -> [Date: [String: [SleepSegment]]] {
        /// 6 pm local time on the day before `day`, where that day's sleep begins.
        func evening(before day: Date) -> Date {
            let previous = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: day))!
            return calendar.date(bySettingHour: 18, minute: 0, second: 0, of: previous)!
        }

        var nights: [Date: [String: [SleepSegment]]] = [:]
        try connection.statement("""
            SELECT start, end, value, source FROM samples
            WHERE metric = ? AND start >= ? AND start < ?
            """).forEachRow(key(.sleepAnalysis),
                            .date(evening(before: start)),
                            .date(evening(before: end))) { row in
            guard let stage = SleepStage(rawValue: Int(row.double(2))) else { return }
            let start = row.date(0)
            let day = calendar.startOfDay(for: start)
            let night = calendar.component(.hour, from: start) >= 18 ? calendar.date(byAdding: .day, value: 1, to: day)! : day
            nights[night, default: [:]][name(in: row, at: 3) ?? "", default: []].append(SleepSegment(start: start, end: row.date(1), stage: stage))
        }
        return nights
    }
}

public struct SleepSegment: Sendable, Equatable {
    public var start: Date
    public var end: Date
    public var stage: SleepStage
}

/// For `.combined`, Health's default order (see `SourceChoice.combined`), then within it a source that recorded
/// sleep stages, then the most time asleep, then the most time in bed. An exact tie goes to the source whose name sorts last, so
/// every query ranks them the same way.
private func ranked(_ sources: [String: [SleepSegment]], _ choice: SourceChoice) -> [[SleepSegment]]? {
    switch choice {
    case .only(let id):
        // Samples without a source are filed under an empty name here, and can't be picked alone.
        return id.isEmpty ? nil : sources[id].map { [$0] }
    case .combined:
        let ranked = sources.map { source, samples in
            let durations = durations(of: [samples])
            let staged = samples.contains { [.core, .deep, .rem].contains($0.stage) }
            return (tier: SampleSource(id: source, name: "").tier, unstaged: staged ? 0 : 1, asleep: asleep(durations),
                    inBed: durations[.inBed] ?? 0, source: source, samples: samples)
        }
        return ranked.sorted { a, b in
            let x = (a.tier, a.unstaged, -a.asleep, -a.inBed), y = (b.tier, b.unstaged, -b.asleep, -b.inBed)
            return x != y ? x < y : a.source > b.source
        }.map(\.samples)
    }
}

/// When one source's samples overlap, which stage a moment counts as. Earlier wins:
/// awake beats any sleep stage, and a detailed stage beats plain "asleep".
private let stagePrecedence: [SleepStage] = [.awake, .deep, .rem, .core, .asleepUnspecified]

/// Time in bed is the union of every source's in-bed samples, since it naturally overlaps the sleep stages.
/// Every other moment counts for a single stage: the time in `segments(of:)`.
private func durations(of sources: [[SleepSegment]]) -> [SleepStage: TimeInterval] {
    var result: [SleepStage: TimeInterval] = [:]
    let inBed = sources.joined().filter { $0.stage == .inBed }
    if !inBed.isEmpty {
        result[.inBed] = coveredTime(by: inBed)
    }
    for segment in segments(of: sources) {
        result[segment.stage, default: 0] += segment.end.timeIntervalSince(segment.start)
    }
    return result
}

private func segments(of sources: [[SleepSegment]]) -> [SleepSegment] {
    let sources = sources.map { $0.filter { $0.stage != .inBed } }
    var segments: [SleepSegment] = []
    // Between each pair of neighboring sample edges, the stage is constant: assign that slice to the
    // highest-ranked source present and its highest-precedence stage, then merge adjacent identical stages.
    let edges = Set(sources.joined().flatMap { [$0.start, $0.end] }).sorted()
    for (from, to) in zip(edges, edges.dropFirst()) {
        let covering = sources.lazy.map { $0.filter { $0.start <= from && $0.end >= to }.map(\.stage) }.first { !$0.isEmpty } ?? []
        guard let stage = stagePrecedence.first(where: covering.contains) else { continue }
        if let last = segments.last, last.stage == stage, last.end == from {
            segments[segments.count - 1].end = to
        } else {
            segments.append(SleepSegment(start: from, end: to, stage: stage))
        }
    }
    return segments
}

private func coveredTime(by intervals: [SleepSegment]) -> TimeInterval {
    var total: TimeInterval = 0
    var coveredUntil = Date.distantPast
    for interval in intervals.sorted(by: { $0.start < $1.start }) where interval.end > coveredUntil {
        total += interval.end.timeIntervalSince(max(interval.start, coveredUntil))
        coveredUntil = interval.end
    }
    return total
}

private func asleep(_ durations: [SleepStage: TimeInterval]) -> TimeInterval {
    durations.filter(\.key.isAsleep).values.reduce(0, +)
}

private struct NightGroup {
    var interval: DateInterval
    var sleep: SleepRollup
    var shortest: TimeInterval?
    var longest: TimeInterval?

    init(interval: DateInterval) {
        self.interval = interval
        sleep = SleepRollup(interval: interval, nights: 0, durations: [:])
    }

    mutating func add(_ night: [SleepStage: TimeInterval]) {
        sleep.nights += 1
        if (night[.inBed] ?? 0) > 0 { sleep.nightsInBed += 1 }
        sleep.durations.merge(night, uniquingKeysWith: +)
        let asleep = asleep(night)
        shortest = min(shortest ?? asleep, asleep)
        longest = max(longest ?? asleep, asleep)
    }

    var rollup: Rollup {
        Rollup(interval: interval, count: sleep.nights, value: sleep.averageAsleepPerNight,
               minimum: shortest, maximum: longest)
    }
}
