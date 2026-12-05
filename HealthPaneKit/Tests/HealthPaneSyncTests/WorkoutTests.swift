import Foundation
import HealthPaneSecurity
import Testing
@testable import HealthPaneSync

/// A route of `count` points a second apart, going north-east at running pace, with values already at the
/// precision the wire keeps, so a round trip gives back exactly the same.
private func route(_ count: Int, from start: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> [RoutePoint] {
    // Each value on its own line, with its type: as one expression, Swift 6.1 (the Linux build) gives up type-checking it.
    (0..<count).map { (index: Int) -> RoutePoint in
        let latitude: Double = Double(4_885_341 + 2 * index) / 100_000
        let longitude: Double = Double(234_880 + index % 7) / 100_000
        let altitude: Double? = index % 50 == 0 ? nil : Double(354 + index % 20) / 10
        let speed: Double? = index % 90 == 0 ? nil : Double(31 + index % 5) / 10
        return RoutePoint(time: start.addingTimeInterval(Double(index)), latitude: latitude, longitude: longitude,
                          altitude: altitude, horizontalAccuracy: Double(3 + index % 4), speed: speed)
    }
}

private func batch(_ upserts: [HealthSample], deletions: [UUID] = []) -> ChangeBatch {
    ChangeBatch(streamID: UUID(), sequence: 1, deviceID: "iphone", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                upserts: upserts, deletions: deletions)
}

/// What a sealed batch costs on the wire.
private func sealedSize(_ batch: ChangeBatch) throws -> Int {
    let signer = SoftwareSigner(deviceID: UUID())
    return try EnvelopeSealer(datasetID: UUID(), key: .generate(version: 1), signer: signer).seal(batch).encoded.count
}

@Suite struct WorkoutRouteTests {
    @Test func roundTripsARouteThroughABatch() throws {
        let workout = UUID()
        let samples = WorkoutRoute.samples(route: UUID(), workout: workout, start: .now, end: .now, points: route(600),
                                           source: "com.apple.health")
        let decoded = try BatchCodec.decode(BatchCodec.encode(batch(samples)))
        #expect(decoded.upserts == samples)
        #expect(decoded.upserts.first?.route?.workout == workout)
    }

    @Test func roundsToAboutAMetreAndATenth() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000.25)
        let precise = RoutePoint(time: start.addingTimeInterval(1.4), latitude: 48.853414, longitude: 2.348806,
                                 altitude: 35.44, horizontalAccuracy: 4.6, speed: 3.14)
        let first = RoutePoint(time: start, latitude: 48.85341, longitude: 2.34880, horizontalAccuracy: 3)
        let data = try JSONEncoder().encode(WorkoutRoute(workout: nil, points: [first, precise]))
        let point = try JSONDecoder().decode(WorkoutRoute.self, from: data).points[1]
        #expect(point.time == start.addingTimeInterval(1))
        #expect(abs(point.latitude - 48.85341) < 1e-9 && abs(point.longitude - 2.34881) < 1e-9)
        #expect(point.altitude == 35.4 && point.horizontalAccuracy == 5 && point.speed == 3.1)
    }

    /// The point of the compact encoding: well under 20 bytes a location, sealed.
    @Test func costsFewBytesPerPoint() throws {
        let points = 3_600
        let samples = WorkoutRoute.samples(route: UUID(), workout: UUID(), start: .now, end: .now, points: route(points), source: nil)
        let bytes = try sealedSize(batch(samples)) - sealedSize(batch([]))
        #expect(Double(bytes) / Double(points) < 20)
    }

    /// The engine can only halve a page down to one sample, so one sample must always fit an envelope.
    @Test func splitsALongRouteIntoPartsThatEachFitAnEnvelope() throws {
        let id = UUID()
        let tenHours = route(36_000)
        let samples = WorkoutRoute.samples(route: id, workout: UUID(), start: .now, end: .now, points: tenHours, source: nil)

        #expect(samples.count == 2)
        #expect(samples.map(\.id) == [id, WorkoutRoute.partID(of: id, part: 1)])
        #expect(samples.flatMap { $0.route?.points ?? [] } == tenHours)
        #expect(samples[1].start == tenHours[WorkoutRoute.pointsPerPart].time && samples[1].value == 16_000)
        for sample in samples { #expect(try sealedSize(batch([sample])) < SealedEnvelope.maxByteCount / 2) }
    }

    @Test func aDeletedRouteDeletesEveryPartItCanHave() {
        let id = UUID()
        let ids = WorkoutRoute.partIDs(of: id)
        #expect(ids.count == WorkoutRoute.maximumParts && ids.first == id && Set(ids).count == ids.count)
        #expect(WorkoutRoute.partIDs(of: id) == ids, "the same every time")
    }

    @Test func anEmptyRouteIsStillOneSample() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let samples = WorkoutRoute.samples(route: UUID(), workout: nil, start: start, end: start + 60, points: [], source: nil)
        #expect(samples.count == 1 && samples[0].start == start && samples[0].value == 0)
    }
}

@Suite struct WorkoutDetailsTests {
    @Test func roundTripsEveryDetail() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var swim = HealthSample(id: UUID(), metric: .workout, start: start, end: start + 1_800, value: 30)
        swim.workout = Workout(activityType: 46, energy: 310, distance: 1_500, indoor: true, elevationAscended: 0,
                               temperature: 21.5, humidity: 64, averageHeartRate: 131, maximumHeartRate: 158,
                               swimmingLocation: "pool", lapLength: 25, strokeCount: 820,
                               events: [WorkoutEvent(type: "lap", start: start, end: start + 31, strokeStyle: "freestyle"),
                                        WorkoutEvent(type: "pause", start: start + 600, end: start + 600)])
        #expect(try BatchCodec.decode(BatchCodec.encode(batch([swim]))).upserts == [swim])
    }

    /// Apple Watch's humidity is whole percent; older iPhone builds sent it 100 times too much.
    @Test func readsHumidityAsZeroTo100() {
        #expect(Workout.humidityPercent(fromHealthKit: 60) == 60)
        #expect(Workout.humidityPercent(fromHealthKit: 0.6) == 60, "a fraction from another app")
        #expect(Workout(activityType: 37, humidity: 6_000).relativeHumidity == 60)
        #expect(Workout(activityType: 37, humidity: 64).relativeHumidity == 64)
        #expect(Workout(activityType: 37).relativeHumidity == nil)
    }

    /// Version 2 meant the same as version 3, with fewer workout details: it decodes unchanged.
    @Test func decodesAVersion2BatchAsItIs() throws {
        let version2 = Data("""
            {"version": 2, "id": "6F1C2D1E-0B7A-4E7B-9C2F-3D7C1B2A9E10", "streamID": "A0B1C2D3-E4F5-4A6B-8C7D-9E0F1A2B3C4D",
             "sequence": 42, "deviceID": "7A41C0DE-5B6A-4C3D-9E8F-1A2B3C4D5E6F", "createdAt": 1793650000123,
             "upserts": [{"id": "1E9F3B7C-2A55-4C1D-8E3B-5A6F7C8D9E01", "metric": "workout", "start": 0, "end": 60000,
                          "value": 1, "workout": {"activityType": 37, "energy": 12, "distance": 180}},
                         {"id": "2E9F3B7C-2A55-4C1D-8E3B-5A6F7C8D9E01", "metric": "appleStandHour", "start": 0, "end": 0, "value": 1}],
             "deletions": []}
            """.utf8)
        let decoded = try BatchCodec.decode(version2)
        #expect(decoded.version == 3)
        #expect(decoded.upserts[0].workout == Workout(activityType: 37, energy: 12, distance: 180))
        #expect(decoded.upserts[1].value == 1)
    }

    /// A Mac that only reads version 2 must hold these batches, not store workouts without their new details.
    @Test func writesVersion3() throws {
        let json = try #require(JSONSerialization.jsonObject(with: BatchCodec.encode(batch([]))) as? [String: Any])
        #expect(json["version"] as? Int == 3)
    }

    @Test func workoutRoutesAreReadLikeOtherTypes() {
        #expect(HealthMetric.allCases.contains(.workoutRoute))
        #expect(HealthMetric.workoutRoute.kind == .workoutRoute && HealthMetric.workoutRoute.wakesImmediately)
    }
}

/// A source that hands out the whole history from no anchor, then nothing, and says which anchors it was given.
private actor HistorySource: ChangeSource {
    private(set) var anchorsSeen: [Data?] = []
    let revised: Bool

    init(revised: Bool) { self.revised = revised }

    func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        guard revised else { return read(anchor) }
        return try await AnchorRevision.changes(for: metric, after: anchor) { self.read($0) }
    }

    private func read(_ anchor: Data?) -> SourceChanges {
        anchorsSeen.append(anchor)
        guard anchor == nil else { return SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var run = HealthSample(id: UUID(uuidString: "1E9F3B7C-2A55-4C1D-8E3B-5A6F7C8D9E01")!, metric: .workout,
                               start: start, end: start + 1_800, value: 30)
        run.workout = Workout(activityType: 37)
        return SourceChanges(upserts: [run], deletions: [], anchor: Data("bplist-healthkit-anchor".utf8), hasMore: false)
    }
}

@Suite struct AnchorRevisionTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func engine(_ source: any ChangeSource, metric: HealthMetric) throws -> SyncEngine {
        let signer = SoftwareSigner(deviceID: UUID())
        return try SyncEngine(
            source: source, outbox: Outbox(directory: directory.appendingPathComponent("outbox")),
            state: SyncState(file: directory.appendingPathComponent("state.json")), transport: InMemoryTransport(),
            sealer: EnvelopeSealer(datasetID: UUID(), key: .generate(version: 1), signer: signer), metrics: [metric])
    }

    /// An iPhone that synced workouts before they had details reads them all again once after updating, then
    /// carries on from the new anchor like any other metric.
    @Test func readsWorkoutsAgainOnceAfterTheUpdate() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let before = HistorySource(revised: false)
        try await engine(before, metric: .workout).sync()

        let after = HistorySource(revised: true)
        let updated = try engine(after, metric: .workout)
        let reread = try await updated.sync()
        try await updated.sync()

        #expect(reread.sent == 1, "the workouts went again, with their details")
        #expect(await after.anchorsSeen == [nil, Data("bplist-healthkit-anchor".utf8)])
    }

    /// Metrics that weren't revised keep their anchors as they are, so the update rereads nothing else.
    @Test func leavesOtherMetricsAlone() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await engine(HistorySource(revised: false), metric: .heartRate).sync()

        let after = HistorySource(revised: true)
        let reread = try await engine(after, metric: .heartRate).sync()

        #expect(reread.sent == 0)
        #expect(await after.anchorsSeen == [Data("bplist-healthkit-anchor".utf8)])
    }
}
