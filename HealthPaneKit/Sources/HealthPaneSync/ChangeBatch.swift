import Foundation
import HealthPaneSecurity

public struct HealthSample: Codable, Sendable, Equatable {
    /// The source of a demo's made-up samples (`-demoHealthData`). They never belong in a real dataset.
    public static let demoSource = "example.HealthPane.demo"

    /// Whether `source` marks a demo's sample. Told by its ending, so a demo source under any prefix is refused,
    /// as the ones earlier builds wrote are.
    public static func isDemo(source: String?) -> Bool { source?.hasSuffix(".HealthPane.demo") ?? false }

    /// The sample's HealthKit UUID. Stable across syncs, so it doubles as the record key.
    /// Medications, which aren't HealthKit samples, get one made from their concept (`Medication.sampleID`).
    public var id: UUID
    public var metric: HealthMetric
    public var start: Date
    public var end: Date
    /// For quantities, the value in `metric.unit`. For category types, HealthKit's category value
    /// (time-based ones are measured by `start` and `end`). For workouts, the duration in minutes;
    /// for doses, the quantity taken (0 when none was recorded); for medications, 0.
    public var value: Double
    public var source: String?
    public var workout: Workout?
    public var medicationDose: MedicationDose?
    public var medication: Medication?
    public var route: WorkoutRoute?

    public init(id: UUID, metric: HealthMetric, start: Date, end: Date, value: Double, source: String? = nil,
                workout: Workout? = nil, medicationDose: MedicationDose? = nil, medication: Medication? = nil,
                route: WorkoutRoute? = nil) {
        self.id = id
        self.metric = metric
        self.start = start
        self.end = end
        self.value = value
        self.source = source
        self.workout = workout
        self.medicationDose = medicationDose
        self.medication = medication
        self.route = route
    }
}

/// Everything but the activity type is optional: a workout records only some of it, and workouts stored
/// before format version 3 have only the type, energy and distance.
public struct Workout: Codable, Sendable, Equatable {
    public var activityType: UInt
    public var energy: Double?
    public var distance: Double?
    public var indoor: Bool?
    public var elevationAscended: Double?
    public var temperature: Double?
    public var humidity: Double?

    /// Relative humidity in the range 0 to 100, normalizing legacy values stored at 100x scale.
    public var relativeHumidity: Double? {
        humidity.map { $0 > 100 ? $0 / 100 : $0 }
    }

    /// HealthKit's humidity, as `doubleValue(for: .percent())` gives it, from 0 to 100. Apple Watch stores whole
    /// percent in the percent unit (60 for 60%), so it is taken as it is; a value of 1 or less is taken for a
    /// fraction, as another app may write one, though 1% humidity is then read as 100%.
    public static func humidityPercent(fromHealthKit value: Double) -> Double {
        value <= 1 ? value * 100 : value
    }
    public var averageHeartRate: Double?
    public var maximumHeartRate: Double?
    public var swimmingLocation: String?
    public var lapLength: Double?
    public var strokeCount: Double?
    public var events: [WorkoutEvent]?

    public init(activityType: UInt, energy: Double? = nil, distance: Double? = nil, indoor: Bool? = nil,
                elevationAscended: Double? = nil, temperature: Double? = nil, humidity: Double? = nil,
                averageHeartRate: Double? = nil, maximumHeartRate: Double? = nil, swimmingLocation: String? = nil,
                lapLength: Double? = nil, strokeCount: Double? = nil, events: [WorkoutEvent]? = nil) {
        self.activityType = activityType
        self.energy = energy
        self.distance = distance
        self.indoor = indoor
        self.elevationAscended = elevationAscended
        self.temperature = temperature
        self.humidity = humidity
        self.averageHeartRate = averageHeartRate
        self.maximumHeartRate = maximumHeartRate
        self.swimmingLocation = swimmingLocation
        self.lapLength = lapLength
        self.strokeCount = strokeCount
        self.events = events
    }
}

public struct WorkoutEvent: Codable, Sendable, Equatable {
    public var type: String
    public var start: Date
    public var end: Date
    public var strokeStyle: String?

    public init(type: String, start: Date, end: Date, strokeStyle: String? = nil) {
        self.type = type
        self.start = start
        self.end = end
        self.strokeStyle = strokeStyle
    }
}

public struct MedicationDose: Codable, Sendable, Equatable {
    public var medication: String
    public var status: String
    public var quantity: Double?
    public var unit: String?
    public var scheduledDate: Date?

    public init(medication: String, status: String, quantity: Double? = nil, unit: String? = nil, scheduledDate: Date? = nil) {
        self.medication = medication
        self.status = status
        self.quantity = quantity
        self.unit = unit
        self.scheduledDate = scheduledDate
    }
}

/// Medications are synced as `.medication` samples keyed by deterministic `sampleID` so updates
/// replace in place. Archiving resends with `isArchived` set; removing or revoking access sends a deletion.
public struct Medication: Codable, Sendable, Equatable {
    public var conceptIdentifier: String
    public var name: String
    public var nickname: String?
    public var form: String
    public var isArchived: Bool
    public var hasSchedule: Bool

    public init(conceptIdentifier: String, name: String, nickname: String? = nil, form: String,
                isArchived: Bool, hasSchedule: Bool) {
        self.conceptIdentifier = conceptIdentifier
        self.name = name
        self.nickname = nickname
        self.form = form
        self.isArchived = isArchived
        self.hasSchedule = hasSchedule
    }

    /// The ID of this medication's sample: the same for the same concept every time, and unlike any
    /// HealthKit UUID (it is a version 8, name-based UUID made from SHA-256).
    public var sampleID: UUID {
        var bytes = [UInt8](SealedEnvelope.digest(of: Data("HealthPane medication \(conceptIdentifier)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x80 // version 8
        bytes[8] = bytes[8] & 0x3F | 0x80 // RFC 9562 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// Applying a batch twice gives the same result as applying it once:
/// upserts replace any sample with the same `id`, and deleting a missing sample does nothing.
/// Receivers order batches by `createdAt`, then `streamID`, then `sequence` (see `Replica.Version`).
public struct ChangeBatch: Codable, Sendable, Equatable, Identifiable {
    /// - v2: normalizes category values (`appleStandHour`, `mindfulSession`) to raw HealthKit enum values
    ///   (v1 batches are converted on decode).
    /// - v3: adds extended workout metadata (weather, elevation, heart rate, swimming, events) and routes;
    ///   versioned so older Macs hold batches instead of silently dropping new fields.
    /// - v4: used only for batches carrying a `roster` so older Macs hold key rotations instead of skipping them.
    public static let currentVersion = 4
    static let ordinaryVersion = 3

    /// The batch's format version: 4 with a roster, 3 without. A decoded batch has been converted to the current
    /// format, so it says the same, whatever version was on the wire.
    public var version: Int
    public var id: UUID
    public var streamID: UUID
    /// Position within the stream. Strictly increasing, may skip numbers, never reused.
    public var sequence: UInt64
    public var deviceID: String
    public var createdAt: Date
    public var upserts: [HealthSample]
    public var deletions: [UUID]
    /// Samples in the payload whose metric is unknown to this version's catalog. Omitted from `upserts`;
    /// receivers keep the raw envelope so those samples can be applied after an upgrade.
    public var unsupportedSampleCount = 0
    /// Verify: iPhone period summaries for the Mac to compare against its store (docs/verify.md).
    /// Omitted from JSON when `nil`; older Macs safely ignore unknown keys.
    public var summaries: [PeriodSummary]?
    /// Repair listing containing every Health sample ID for a metric in a range, used by the Mac to
    /// identify Mac-only extras without automatically deleting them.
    /// Serialized under `"listing"` so older receivers that treated `"manifest"` as destructive deletions
    /// safely ignore it. Incoming `"manifest"` payloads are still decoded as non-destructive listings.
    public var manifest: PeriodManifest?
    public var roster: Roster? {
        didSet { version = roster == nil ? Self.ordinaryVersion : Self.currentVersion }
    }

    public init(
        id: UUID = UUID(),
        streamID: UUID,
        sequence: UInt64,
        deviceID: String,
        createdAt: Date,
        upserts: [HealthSample],
        deletions: [UUID]
    ) {
        self.version = Self.ordinaryVersion
        self.id = id
        self.streamID = streamID
        self.sequence = sequence
        self.deviceID = deviceID
        self.createdAt = createdAt
        self.upserts = upserts
        self.deletions = deletions
    }

    public var isEmpty: Bool { upserts.isEmpty && deletions.isEmpty }

    enum CodingKeys: String, CodingKey {
        case version, id, streamID, sequence, deviceID, createdAt, upserts, deletions, summaries, roster
        case manifest = "listing"
    }

    /// Legacy coding key accepted on decode for backward compatibility, never written.
    private enum EarlierKeys: String, CodingKey { case manifest }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        id = try container.decode(UUID.self, forKey: .id)
        streamID = try container.decode(UUID.self, forKey: .streamID)
        sequence = try container.decode(UInt64.self, forKey: .sequence)
        deviceID = try container.decode(String.self, forKey: .deviceID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        deletions = try container.decode([UUID].self, forKey: .deletions)
        summaries = try container.decodeIfPresent([PeriodSummary].self, forKey: .summaries)
        roster = try container.decodeIfPresent(Roster.self, forKey: .roster)
        manifest = try container.decodeIfPresent(PeriodManifest.self, forKey: .manifest)
            ?? decoder.container(keyedBy: EarlierKeys.self).decodeIfPresent(PeriodManifest.self, forKey: .manifest)
        let entries = try container.decode([UpsertEntry].self, forKey: .upserts)
        upserts = entries.compactMap(\.sample)
        unsupportedSampleCount = entries.count - upserts.count
        if version < 2 {
            for index in upserts.indices {
                switch upserts[index].metric {
                case .appleStandHour: upserts[index].value = 1 - upserts[index].value // to HealthKit's 0 stood, 1 idle
                case .mindfulSession: upserts[index].value = 0 // its time is its start and end
                default: break
                }
            }
        }
        // The samples now mean what the current version says, so the batch is one: encoding it
        // again must not have the next reader convert them a second time.
        version = roster == nil ? Self.ordinaryVersion : Self.currentVersion
    }

    /// One entry of `upserts`: a sample, or `nil` when its metric is unknown to this version.
    /// Any other problem with the entry is still a decoding error.
    private struct UpsertEntry: Decodable {
        var sample: HealthSample?

        private enum Keys: String, CodingKey { case metric }

        init(from decoder: any Decoder) throws {
            let metric = try decoder.container(keyedBy: Keys.self).decode(String.self, forKey: .metric)
            sample = HealthMetric(rawValue: metric).isKnown ? try HealthSample(from: decoder) : nil
        }
    }
}
