/// The raw value is its wire name and never changes once shipped. A metric can also be one this version doesn't
/// know, sent by a newer iPhone: it then answers with plain fallbacks (its raw value as its title, no unit,
/// averaged readings).
public struct HealthMetric: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let allCases: [HealthMetric] = Entry.catalogue.map(\.metric)

    public var isKnown: Bool { entry != nil }

    public var title: String { entry?.title ?? rawValue }

    public var kind: Kind { entry?.kind ?? .quantity }

    /// A HealthKit unit string. Percentages are stored from 0 to 100. Empty when there is none.
    public var unit: String { entry?.unit ?? "" }

    public var aggregation: Aggregation { entry?.aggregation ?? .average }

    public var category: HealthCategory { entry?.category ?? .other }

    /// Measurements (quantity types) are what sensors record all day: energy, heart rate, steps, sound levels,
    /// a glucose monitor. Waking on each new sample would cost battery for data nobody is looking at yet, so
    /// they wait up to an hour, except body measurements and nutrition, which people log by hand and expect to
    /// see. Events, symptoms, sleep, workouts and medications are rare, and wake at once. Opening HealthPane on
    /// the Mac can wake the iPhone (docs/wake.md), and opening it on the iPhone syncs, so what someone looks at is fresh.
    public var wakesImmediately: Bool {
        kind != .quantity || [.bodyMeasurements, .nutrition].contains(category)
    }

    public enum Kind: String, Sendable {
        case quantity
        case category
        case workout
        case workoutRoute
        case medicationDose
        case medication
    }

    package var entry: Entry? { Self.entries[self] }

    private static let entries = Dictionary(uniqueKeysWithValues: Entry.catalogue.map { ($0.metric, $0) })

    package struct Entry: Sendable {
        package let metric: HealthMetric
        /// HealthKit's identifier for the type. Kept rather than derived: names such as `vo2Max` don't round-trip.
        package let healthKitIdentifier: String
        package let kind: Kind
        package let unit: String
        package let aggregation: Aggregation
        package let category: HealthCategory
        package let title: String
        package let introduced: String
        /// For category types with a value that records the thing didn't happen (a symptom marked
        /// "not present", an hour not stood), that value. Durations and counts leave those samples out.
        package let absentValue: Double?

        init(_ metric: HealthMetric, _ healthKitIdentifier: String, _ kind: Kind, unit: String, _ aggregation: Aggregation,
             _ category: HealthCategory, _ title: String, iOS introduced: String, absentValue: Double? = nil) {
            self.metric = metric
            self.healthKitIdentifier = healthKitIdentifier
            self.kind = kind
            self.unit = unit
            self.aggregation = aggregation
            self.category = category
            self.title = title
            self.introduced = introduced
            self.absentValue = absentValue
        }
    }
}

public enum Aggregation: Sendable {
    case sum
    case average
    case duration
    case occurrences
    case sleep
    case workout
}

public enum HealthCategory: String, CaseIterable, Sendable {
    case activity, bodyMeasurements, cycleTracking, hearing, heart, medications, mentalWellbeing, mobility,
         nutrition, respiratory, sleep, symptoms, vitals, other

    public var title: String {
        switch self {
        case .activity: "Activity"
        case .bodyMeasurements: "Body Measurements"
        case .cycleTracking: "Cycle Tracking"
        case .hearing: "Hearing"
        case .heart: "Heart"
        case .medications: "Medications"
        case .mentalWellbeing: "Mental Wellbeing"
        case .mobility: "Mobility"
        case .nutrition: "Nutrition"
        case .respiratory: "Respiratory"
        case .sleep: "Sleep"
        case .symptoms: "Symptoms"
        case .vitals: "Vitals"
        case .other: "Other Data"
        }
    }
}

public struct CategoryShare: Equatable, Sendable {
    public let category: HealthCategory
    public let samples: Int
    public let share: Double
}

extension HealthCategory {
    public static func shares(of samples: [HealthMetric: Int]) -> [CategoryShare] {
        var byCategory: [HealthCategory: Int] = [:]
        for (metric, count) in samples where count > 0 { byCategory[metric.category, default: 0] += count }
        let total = byCategory.values.reduce(0, +)
        guard total > 0 else { return [] }
        return byCategory
            .map { CategoryShare(category: $0.key, samples: $0.value, share: Double($0.value) / Double(total)) }
            // Ties in a fixed order, so the bar doesn't reshuffle between redraws.
            .sorted { $0.samples != $1.samples ? $0.samples > $1.samples : $0.category.rawValue < $1.category.rawValue }
    }
}
