import Foundation
import HealthPaneSecurity

/// A route has about one location a second, so it travels compactly: one array per field, each value
/// rounded (coordinates to about a meter) and written as the difference from the one before. See
/// `docs/sync-format.md`. The rounding happens when encoding, so a decoded route holds the rounded values.
/// A route longer than `pointsPerPart` is sent as several samples, so no single sample can outgrow an
/// envelope: part 0 has the route's own HealthKit UUID, later parts IDs made from it (`partID(of:part:)`).
public struct WorkoutRoute: Sendable, Equatable {
    public var workout: UUID?
    public var part: Int
    public var points: [RoutePoint]

    public init(workout: UUID?, part: Int = 0, points: [RoutePoint]) {
        self.workout = workout
        self.part = part
        self.points = points
    }

    /// Most locations in one part: about 5½ hours at one a second, roughly 300 KB, so a part always fits an envelope.
    public static let pointsPerPart = 20_000
    /// Maximum parts per route (~88 hours at 1 Hz). Deleted routes emit tombstones for all possible
    /// part IDs up to this fixed ceiling; longer routes are truncated at `maximumParts`.
    public static let maximumParts = 16

    /// The sample ID of part `part` of the route with HealthKit UUID `route`: the route's own for part 0, and for
    /// the others a version 8, name-based UUID made from SHA-256, the same every time.
    public static func partID(of route: UUID, part: Int) -> UUID {
        guard part > 0 else { return route }
        var bytes = [UInt8](SealedEnvelope.digest(of: Data("HealthPane route \(route.uuidString) \(part)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x80 // version 8
        bytes[8] = bytes[8] & 0x3F | 0x80 // RFC 9562 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Every sample ID a route can have, for sending its deletion.
    public static func partIDs(of route: UUID) -> [UUID] {
        (0..<maximumParts).map { partID(of: route, part: $0) }
    }

    public static func samples(route: UUID, workout: UUID?, start: Date, end: Date, points: [RoutePoint],
                               source: String?) -> [HealthSample] {
        let parts = stride(from: 0, to: max(points.count, 1), by: pointsPerPart).prefix(maximumParts).enumerated()
        return parts.map { part, first in
            let slice = Array(points[first..<min(first + pointsPerPart, points.count)])
            return HealthSample(id: partID(of: route, part: part), metric: .workoutRoute,
                                start: slice.first?.time ?? start, end: slice.last?.time ?? end,
                                value: Double(slice.count), source: source,
                                route: WorkoutRoute(workout: workout, part: part, points: slice))
        }
    }
}

public struct RoutePoint: Sendable, Equatable {
    public var time: Date
    /// Degrees, WGS 84. Sent to 0.00001° (about 1.1 m).
    public var latitude: Double
    public var longitude: Double
    /// Meters above sea level, to 0.1 m. `nil` when unavailable.
    public var altitude: Double?
    /// Horizontal uncertainty radius, in whole meters.
    public var horizontalAccuracy: Double
    /// Speed in meters per second, to 0.1 m/s. `nil` when unavailable.
    public var speed: Double?

    public init(time: Date, latitude: Double, longitude: Double, altitude: Double? = nil,
                horizontalAccuracy: Double, speed: Double? = nil) {
        self.time = time
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
    }
}

extension WorkoutRoute: Codable {
    private enum CodingKeys: String, CodingKey {
        case workout, part, start, time, latitude, longitude, altitude, accuracy, speed
    }

    /// Each field's scale: the stored integer is the value times this. Time is whole seconds from `start`.
    private static let degrees = 100_000.0, decimetres = 10.0

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(workout, forKey: .workout)
        try container.encode(part, forKey: .part)
        let start = points.first?.time ?? Date(timeIntervalSince1970: 0)
        try container.encode(start, forKey: .start)
        try container.encode(Self.deltas(points.map { $0.time.timeIntervalSince(start) }, scale: 1), forKey: .time)
        try container.encode(Self.deltas(points.map(\.latitude), scale: Self.degrees), forKey: .latitude)
        try container.encode(Self.deltas(points.map(\.longitude), scale: Self.degrees), forKey: .longitude)
        try container.encode(Self.deltas(points.map(\.altitude), scale: Self.decimetres), forKey: .altitude)
        try container.encode(Self.deltas(points.map(\.horizontalAccuracy), scale: 1), forKey: .accuracy)
        try container.encode(Self.deltas(points.map(\.speed), scale: Self.decimetres), forKey: .speed)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workout = try container.decodeIfPresent(UUID.self, forKey: .workout)
        part = try container.decode(Int.self, forKey: .part)
        let start = try container.decode(Date.self, forKey: .start)
        func values(_ key: CodingKeys, scale: Double) throws -> [Double?] {
            Self.sums(try container.decode([Int?].self, forKey: key), scale: scale)
        }
        let time = try values(.time, scale: 1), latitude = try values(.latitude, scale: Self.degrees)
        let longitude = try values(.longitude, scale: Self.degrees), altitude = try values(.altitude, scale: Self.decimetres)
        let accuracy = try values(.accuracy, scale: 1), speed = try values(.speed, scale: Self.decimetres)
        guard [latitude, longitude, altitude, accuracy, speed].allSatisfy({ $0.count == time.count }) else {
            throw DecodingError.dataCorruptedError(forKey: .time, in: container, debugDescription: "route arrays differ in length")
        }
        points = time.indices.map { index in
            RoutePoint(time: start.addingTimeInterval(time[index] ?? 0), latitude: latitude[index] ?? 0,
                       longitude: longitude[index] ?? 0, altitude: altitude[index],
                       horizontalAccuracy: accuracy[index] ?? 0, speed: speed[index])
        }
    }

    /// Each value times `scale`, rounded, minus the previous known one. `nil` stays `nil` and doesn't
    /// move the baseline, so a gap costs four bytes and the next value is still a small difference.
    static func deltas(_ values: [Double?], scale: Double) -> [Int?] {
        var previous = 0
        return values.map { value in
            guard let value else { return nil }
            let scaled = Int((value * scale).rounded())
            defer { previous = scaled }
            return scaled - previous
        }
    }

    static func sums(_ deltas: [Int?], scale: Double) -> [Double?] {
        var total = 0
        return deltas.map { delta in
            guard let delta else { return nil }
            total += delta
            return Double(total) / scale
        }
    }
}
