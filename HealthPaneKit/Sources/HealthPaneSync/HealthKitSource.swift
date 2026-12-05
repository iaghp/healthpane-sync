#if canImport(HealthKit)
import CoreLocation
import Foundation
import HealthKit
import HealthPaneSecurity

/// Types newer than the running iOS are skipped: their identifiers resolve to no type.
/// Only works on iPhone: the Mac has no Health store. Health data can only be read
/// while the phone is unlocked.
/// `HKHealthStore` is documented as safe to use from any thread, hence `@unchecked Sendable`.
public final class HealthKitSource: ChangeSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let pageSize: Int

    public init(store: HKHealthStore = HKHealthStore(), pageSize: Int = 2_000) {
        self.store = store
        self.pageSize = pageSize
    }

    // MARK: Authorization

    /// iOS shows the sheet only for types it hasn't asked about yet, so this is safe to call again
    /// after an update adds metrics. Medications aren't in it: see `requestMedicationAccess()`.
    public func requestAuthorization(for metrics: [HealthMetric] = HealthMetric.allCases) async throws {
        let types = Self.readTypes(for: metrics)
        guard !types.isEmpty else { return }
        try await store.requestAuthorization(toShare: [], read: types)
    }

    public func needsAuthorization(for metrics: [HealthMetric] = HealthMetric.allCases) async throws -> Bool {
        let types = Self.readTypes(for: metrics)
        guard !types.isEmpty else { return false }
        return try await store.statusForAuthorizationRequest(toShare: [], read: types) == .shouldRequest
    }

    /// Excludes deprecated types (not in `HealthMetric.Entry.catalogue`), medication doses (authorized
    /// per-object via `requestMedicationAccess()`), and any type requiring per-object authorization,
    /// since requesting unsupported types raises an Objective-C exception.
    static func readTypes(for metrics: [HealthMetric]) -> Set<HKObjectType> {
        Set(metrics.lazy
            .filter { [.quantity, .category, .workout, .workoutRoute].contains($0.kind) }
            .compactMap(\.sampleType)
            .filter { !$0.requiresPerObjectAuthorization() })
    }

    public var healthStore: HKHealthStore { store }

    public static var supportsMedications: Bool {
        if #available(iOS 26.0, macOS 26.0, *) { true } else { false }
    }

    /// Call only when the user asks: iOS shows this sheet every time. Does nothing before iOS 26.
    public func requestMedicationAccess() async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        try await store.requestPerObjectReadAuthorization(for: .userAnnotatedMedicationType(), predicate: nil)
    }

    // MARK: Reading changes

    /// Returns `.unchanged` when authorization is undetermined or denied so a single restricted type
    /// (such as medications) does not halt the rest of the sweep. Other errors such as a locked device
    /// (`errorDatabaseInaccessible`) or cancellation still propagate.
    /// A metric this version reads more of than it used to (workouts) is read again from the start once (`AnchorRevision`).
    public func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        do {
            return try await AnchorRevision.changes(for: metric, after: anchor) { anchor in
                try await readChanges(for: metric, after: anchor)
            }
        } catch let error as HKError where [.errorAuthorizationNotDetermined, .errorAuthorizationDenied].contains(error.code) {
            return .unchanged
        }
    }

    /// The anchor is this read's own, so `AnchorRevision` has nothing to do here. The medication list has no dates: it is read whole.
    public func changes(for metric: HealthMetric, overlapping period: DateInterval, after anchor: Data?) async throws -> SourceChanges {
        do {
            return try await readChanges(for: metric, after: anchor,
                                         matching: HKQuery.predicateForSamples(withStart: period.start, end: period.end, options: []))
        } catch let error as HKError where [.errorAuthorizationNotDetermined, .errorAuthorizationDenied].contains(error.code) {
            return .unchanged
        }
    }

    /// The type's first sample by start, one query: a type whose access is off shows none at all.
    public func earliestSample(of metric: HealthMetric) async throws -> Date? {
        guard let type = metric.sampleType else { return nil }
        do {
            return try await HKSampleQueryDescriptor(predicates: [.sample(type: type)], sortDescriptors: [SortDescriptor(\.startDate)],
                                                     limit: 1).result(for: store).first?.startDate
        } catch let error as HKError where [.errorAuthorizationNotDetermined, .errorAuthorizationDenied].contains(error.code) {
            return nil
        }
    }

    public func sourceNames(of metrics: [HealthMetric] = HealthMetric.allCases) async -> [String: String] {
        await withTaskGroup(of: [String: String].self) { group in
            for metric in metrics {
                guard let type = metric.sampleType else { continue }
                group.addTask {
                    await withCheckedContinuation { continuation in
                        self.store.execute(HKSourceQuery(sampleType: type, samplePredicate: nil) { _, sources, _ in
                            continuation.resume(returning: Dictionary((sources ?? []).map { ($0.bundleIdentifier, $0.name) },
                                                                      uniquingKeysWith: { first, _ in first }))
                        })
                    }
                }
            }
            return await group.reduce(into: [:]) { names, found in names.merge(found) { first, _ in first } }
        }
    }

    public func earliestReadable(_ metric: HealthMetric) async throws -> Date {
        var earliest = store.earliestPermittedSampleDate()
        if #available(iOS 27.0, macOS 27.0, *), let type = metric.sampleType,
           let limit = try await store.earliestAuthorizedSampleDate(for: [type])[type] {
            earliest = max(earliest, limit)
        }
        return earliest
    }

    private func readChanges(for metric: HealthMetric, after anchor: Data?, matching filter: NSPredicate? = nil) async throws -> SourceChanges {
        guard let entry = metric.entry else { return .unchanged }
        switch entry.kind {
        case .quantity:
            guard let type = metric.sampleType as? HKQuantityType else { return .unchanged }
            // Units come from the SDK header, so HealthKit can always convert to them. Percentages are
            // read as fractions and stored times 100; a unitless quantity (the UV index) is a count.
            let unit = entry.unit.isEmpty ? HKUnit.count() : HKUnit(from: entry.unit)
            let scale = entry.unit == "%" ? 100.0 : 1.0
            return try await read(.quantitySample(type: type, predicate: filter), after: anchor) { sample in
                HealthSample(sample, metric: metric, value: sample.quantity.doubleValue(for: unit) * scale)
            }
        case .category:
            guard let type = metric.sampleType as? HKCategoryType else { return .unchanged }
            return try await read(.categorySample(type: type, predicate: filter), after: anchor) { sample in
                HealthSample(sample, metric: metric, value: Double(sample.value))
            }
        case .workout:
            return try await read(.workout(filter), after: anchor) { HealthSample(workout: $0) }
        case .workoutRoute:
            return try await routes(after: anchor, matching: filter)
        case .medicationDose:
            guard #available(iOS 26.0, macOS 26.0, *) else { return .unchanged }
            return try await read(.sample(type: .medicationDoseEventType(), predicate: filter), after: anchor) { sample in
                try (sample as? HKMedicationDoseEvent).map(HealthSample.init(dose:))
            }
        case .medication:
            guard #available(iOS 26.0, macOS 26.0, *) else { return .unchanged }
            return try await medications(after: anchor)
        }
    }

    private func read<Sample: HKSample>(
        _ predicate: HKSamplePredicate<Sample>,
        after anchor: Data?,
        convert: (Sample) throws -> HealthSample?
    ) async throws -> SourceChanges {
        let anchor = try anchor.flatMap {
            try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0)
        }
        let query = HKAnchoredObjectQueryDescriptor(predicates: [predicate], anchor: anchor, limit: pageSize)
        let result = try await query.result(for: store)
        let count = result.addedSamples.count + result.deletedObjects.count
        // Nothing new: keep the old anchor, so a sweep where little changed writes nothing.
        guard count > 0 else { return .unchanged }
        return SourceChanges(
            upserts: try result.addedSamples.compactMap(convert),
            deletions: result.deletedObjects.map(\.uuid),
            anchor: try NSKeyedArchiver.archivedData(withRootObject: result.newAnchor, requiringSecureCoding: true),
            hasMore: count >= pageSize
        )
    }

    /// The medication list has no anchored query, so it is read whole and compared with what was sent last.
    /// The anchor is a fingerprint per medication (its sample ID and a SHA-256 of its fields), so the
    /// phone's sync state never holds medication names. Changed or new medications are sent again;
    /// ones no longer on the list are sent as deletions.
    @available(iOS 26.0, macOS 26.0, *)
    private func medications(after anchor: Data?) async throws -> SourceChanges {
        let sent = try anchor.map { try JSONDecoder().decode([UUID: Data].self, from: $0) } ?? [:]
        let medications = try await HKUserAnnotatedMedicationQueryDescriptor().result(for: store).map(Medication.init)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var current: [UUID: Data] = [:]
        for medication in medications {
            current[medication.sampleID] = SealedEnvelope.digest(of: try encoder.encode(medication))
        }
        guard current != sent else { return .unchanged }

        let now = Date()
        return SourceChanges(
            upserts: medications.filter { current[$0.sampleID] != sent[$0.sampleID] }.map {
                HealthSample(id: $0.sampleID, metric: .medication, start: now, end: now, value: 0, medication: $0)
            },
            deletions: sent.keys.filter { current[$0] == nil }.sorted { $0.uuidString < $1.uuidString },
            anchor: try JSONEncoder().encode(current),
            hasMore: false
        )
    }

    // MARK: Workout routes

    /// Routes are read a few at a time: each holds about one location a second, thousands per workout.
    private static let routesPerPage = 4

    /// A route is often saved a little after its workout, so it is read on its own rather than with the workout.
    private func routes(after anchor: Data?, matching filter: NSPredicate?) async throws -> SourceChanges {
        let anchor = try anchor.flatMap {
            try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0)
        }
        let query = HKAnchoredObjectQueryDescriptor(predicates: [.workoutRoute(filter)], anchor: anchor, limit: Self.routesPerPage)
        let result = try await query.result(for: store)
        let count = result.addedSamples.count + result.deletedObjects.count
        guard count > 0 else { return .unchanged }
        var upserts: [HealthSample] = []
        for route in result.addedSamples {
            var points: [RoutePoint] = []
            for try await location in HKWorkoutRouteQueryDescriptor(route).results(for: store) {
                points.append(RoutePoint(location))
            }
            upserts += WorkoutRoute.samples(route: route.uuid, workout: try await workoutID(of: route),
                                            start: route.startDate, end: route.endDate, points: points,
                                            source: route.sourceRevision.source.bundleIdentifier)
        }
        return SourceChanges(
            upserts: upserts,
            deletions: result.deletedObjects.flatMap { WorkoutRoute.partIDs(of: $0.uuid) },
            anchor: try NSKeyedArchiver.archivedData(withRootObject: result.newAnchor, requiringSecureCoding: true),
            hasMore: count >= Self.routesPerPage
        )
    }

    /// The workout a route belongs to. HealthKit links them but only answers the other way round (a workout's
    /// routes), so each workout that overlaps the route in time is asked; if none is linked, the one it overlaps most.
    private func workoutID(of route: HKWorkoutRoute) async throws -> UUID? {
        let overlapping = HKQuery.predicateForSamples(withStart: route.startDate, end: route.endDate)
        let workouts = try await HKSampleQueryDescriptor(predicates: [.workout(overlapping)], sortDescriptors: [])
            .result(for: store)
        for workout in workouts {
            let linked = NSCompoundPredicate(andPredicateWithSubpredicates: [
                HKQuery.predicateForObjects(from: workout), HKQuery.predicateForObject(with: route.uuid),
            ])
            let found = try await HKSampleQueryDescriptor(predicates: [.workoutRoute(linked)], sortDescriptors: [], limit: 1)
                .result(for: store)
            if !found.isEmpty { return workout.uuid }
        }
        func overlap(_ workout: HKWorkout) -> TimeInterval {
            min(workout.endDate, route.endDate).timeIntervalSince(max(workout.startDate, route.startDate))
        }
        return workouts.max { overlap($0) < overlap($1) }?.uuid
    }

    // MARK: Background delivery

    /// `changed` says which metrics changed, so a wake can read just those; `nil` means unknown, so read
    /// them all. A change to medication doses also lists `.medication`, since the list has no observer of its own.
    /// `onChange` gets a `done` closure and must call it when its sync has finished: iOS waits for it
    /// before suspending the app again, and stops waking an app that never calls it.
    /// Background delivery is asked for at once or at most hourly, by `HealthMetric.wakesImmediately`;
    /// iOS holds some types, such as step count, to hourly anyway (`HKHealthStore.h`).
    /// Medication doses get an observer of their own, and a refusal for them isn't thrown: they are
    /// shared per medication, so someone who never shared one may be refused, and that mustn't stop
    /// the observer, or the background updates, of every other type.
    public func observeChanges(
        of metrics: [HealthMetric] = HealthMetric.allCases,
        onChange: @escaping @Sendable (_ changed: Set<HealthMetric>?, _ done: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        var metricsByType: [HKSampleType: HealthMetric] = [:]
        for metric in metrics {
            if let type = metric.sampleType { metricsByType[type] = metric }
        }
        guard !metricsByType.isEmpty else { return }
        let lookup = metricsByType
        let watchesMedications = metrics.contains(.medication)
        let groups = Dictionary(grouping: metricsByType.keys) { lookup[$0] == .medicationDoseEvent }
        for types in groups.values {
            let descriptors = types.map { HKQueryDescriptor(sampleType: $0, predicate: nil) }
            store.execute(HKObserverQuery(queryDescriptors: descriptors) { _, types, completion, error in
                let done = ObserverCompletion(completion)
                guard error == nil else { return done.call() }
                var changed = types.map { Set($0.compactMap { lookup[$0] }) }
                if watchesMedications, changed?.contains(.medicationDoseEvent) == true { changed?.insert(.medication) }
                onChange(changed?.isEmpty == false ? changed : nil) { done.call() }
            })
        }

        var refused: (any Error)?
        for (type, metric) in metricsByType {
            do {
                try await store.enableBackgroundDelivery(for: type, frequency: metric.wakesImmediately ? .immediate : .hourly)
            } catch where metric != .medicationDoseEvent {
                refused = refused ?? error
            } catch {}
        }
        if let refused { throw refused }
    }
}

extension SourceChanges {
    static let unchanged = SourceChanges(upserts: [], deletions: [], anchor: nil, hasMore: false)
}

/// HealthKit's observer completion handler, which may be called from any thread.
private struct ObserverCompletion: @unchecked Sendable {
    let call: () -> Void

    init(_ call: @escaping () -> Void) {
        self.call = call
    }
}

extension HealthMetric {
    var sampleType: HKSampleType? {
        guard let entry else { return nil }
        switch entry.kind {
        case .quantity:
            return HKObjectType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: entry.healthKitIdentifier))
        case .category:
            return HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier(rawValue: entry.healthKitIdentifier))
        case .workout:
            return .workoutType()
        case .workoutRoute:
            return HKSeriesType.workoutRoute()
        case .medicationDose:
            guard #available(iOS 26.0, macOS 26.0, *) else { return nil }
            return .medicationDoseEventType()
        case .medication:
            return nil
        }
    }
}

extension HealthSample {
    init(_ sample: HKSample, metric: HealthMetric, value: Double) {
        self.init(
            id: sample.uuid,
            metric: metric,
            start: sample.startDate,
            end: sample.endDate,
            value: value,
            source: sample.sourceRevision.source.bundleIdentifier
        )
    }

    init(workout: HKWorkout) {
        self.init(workout, metric: .workout, value: workout.duration / 60)
        // A workout records distance under the type that fits its activity.
        let distance = Self.distanceTypes.lazy
            .compactMap { workout.statistics(for: HKQuantityType($0))?.sumQuantity() }
            .first
        let heartRate = workout.statistics(for: HKQuantityType(.heartRate))
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        let metadata = workout.metadata ?? [:]
        /// A metadata quantity in `unit`. An app can store any quantity under a key, and converting one to a unit
        /// it doesn't fit raises an exception that would end the app, so those read as missing.
        func quantity(_ key: String, _ unit: HKUnit) -> Double? {
            (metadata[key] as? HKQuantity).flatMap { $0.is(compatibleWith: unit) ? $0.doubleValue(for: unit) : nil }
        }
        let swimming = (metadata[HKMetadataKeySwimmingLocationType] as? NSNumber)
            .flatMap { HKWorkoutSwimmingLocationType(rawValue: $0.intValue) }
        self.workout = Workout(
            activityType: workout.workoutActivityType.rawValue,
            energy: workout.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: .kilocalorie()),
            distance: distance?.doubleValue(for: .meter()),
            indoor: metadata[HKMetadataKeyIndoorWorkout] as? Bool,
            elevationAscended: quantity(HKMetadataKeyElevationAscended, .meter()),
            temperature: quantity(HKMetadataKeyWeatherTemperature, .degreeCelsius()),
            humidity: quantity(HKMetadataKeyWeatherHumidity, .percent()).map(Workout.humidityPercent(fromHealthKit:)),
            averageHeartRate: heartRate?.averageQuantity()?.doubleValue(for: perMinute),
            maximumHeartRate: heartRate?.maximumQuantity()?.doubleValue(for: perMinute),
            swimmingLocation: swimming.map { $0 == .pool ? "pool" : $0 == .openWater ? "openWater" : "unknown" },
            lapLength: quantity(HKMetadataKeyLapLength, .meter()),
            strokeCount: workout.statistics(for: HKQuantityType(.swimmingStrokeCount))?.sumQuantity()?.doubleValue(for: .count()),
            events: workout.workoutEvents.flatMap { $0.isEmpty ? nil : $0.map(WorkoutEvent.init) }
        )
    }

    private static var distanceTypes: [HKQuantityTypeIdentifier] {
        var types: [HKQuantityTypeIdentifier] = [
            .distanceWalkingRunning, .distanceCycling, .distanceSwimming,
            .distanceWheelchair, .distanceDownhillSnowSports,
        ]
        // Paddling, rowing, skating and cross-country skiing record a distance of their own since iOS 18.
        if #available(iOS 18.0, macOS 15.0, *) {
            types += [.distancePaddleSports, .distanceRowing, .distanceSkatingSports, .distanceCrossCountrySkiing]
        }
        return types
    }

    @available(iOS 26.0, macOS 26.0, *)
    init(dose: HKMedicationDoseEvent) throws {
        self.init(dose, metric: .medicationDoseEvent, value: dose.doseQuantity ?? 0)
        medicationDose = MedicationDose(
            medication: try dose.medicationConceptIdentifier.text,
            status: dose.logStatus.text,
            quantity: dose.doseQuantity,
            unit: dose.unit.unitString,
            scheduledDate: dose.scheduledDate
        )
    }
}

extension WorkoutEvent {
    init(_ event: HKWorkoutEvent) {
        let stroke = (event.metadata?[HKMetadataKeySwimmingStrokeStyle] as? NSNumber)
            .flatMap { HKSwimmingStrokeStyle(rawValue: $0.intValue) }
        self.init(type: event.type.text, start: event.dateInterval.start, end: event.dateInterval.end,
                  strokeStyle: stroke.map(\.text))
    }
}

extension HKWorkoutEventType {
    /// A stable name for the wire, independent of HealthKit's raw values.
    var text: String {
        switch self {
        case .pause: "pause"
        case .resume: "resume"
        case .lap: "lap"
        case .marker: "marker"
        case .motionPaused: "motionPaused"
        case .motionResumed: "motionResumed"
        case .segment: "segment"
        case .pauseOrResumeRequest: "pauseOrResumeRequest"
        @unknown default: "unknown"
        }
    }
}

extension HKSwimmingStrokeStyle {
    var text: String {
        switch self {
        case .freestyle: "freestyle"
        case .backstroke: "backstroke"
        case .breaststroke: "breaststroke"
        case .butterfly: "butterfly"
        case .mixed: "mixed"
        case .kickboard: "kickboard"
        default: "unknown"
        }
    }
}

extension RoutePoint {
    /// A negative accuracy or speed is CoreLocation's way of saying it isn't known.
    init(_ location: CLLocation) {
        self.init(time: location.timestamp, latitude: location.coordinate.latitude,
                  longitude: location.coordinate.longitude,
                  altitude: location.verticalAccuracy >= 0 ? location.altitude : nil,
                  horizontalAccuracy: max(location.horizontalAccuracy, 0),
                  speed: location.speed >= 0 ? location.speed : nil)
    }
}

@available(iOS 26.0, macOS 26.0, *)
extension Medication {
    init(_ medication: HKUserAnnotatedMedication) throws {
        let concept = medication.medication
        self.init(
            conceptIdentifier: try concept.identifier.text,
            name: concept.displayText,
            nickname: medication.nickname,
            form: concept.generalForm.rawValue,
            isArchived: medication.isArchived,
            hasSchedule: medication.hasSchedule
        )
    }
}

@available(iOS 26.0, macOS 26.0, *)
extension HKHealthConceptIdentifier {
    /// HealthKit does not expose a raw string identifier, only `NSSecureCoding`, so this hashes the
    /// keyed archive with SHA-256 to link doses and medications consistently.
    var text: String {
        get throws {
            let archive = try NSKeyedArchiver.archivedData(withRootObject: self, requiringSecureCoding: true)
            return SealedEnvelope.digest(of: archive).map { String(format: "%02x", $0) }.joined()
        }
    }
}

@available(iOS 26.0, macOS 26.0, *)
extension HKMedicationDoseEvent.LogStatus {
    var text: String {
        switch self {
        case .notInteracted: "notInteracted"
        case .notificationNotSent: "notificationNotSent"
        case .snoozed: "snoozed"
        case .taken: "taken"
        case .skipped: "skipped"
        case .notLogged: "notLogged"
        @unknown default: "unknown"
        }
    }
}
#endif
