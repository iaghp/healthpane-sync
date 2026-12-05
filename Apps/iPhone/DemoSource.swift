import Foundation
import HealthPaneSecurity
import HealthPaneSync

/// Made-up Health data for `-demoHealthData`. Every sample's ID and value come from its metric and time, so a reread
/// or "Send everything again" replaces samples on the Mac instead of doubling them.
struct DemoSource: ChangeSource {
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-demoHealthData") }

    private static let pageSize = 2_000
    private static let calendar = Calendar(identifier: .gregorian)

    func changes(for metric: HealthMetric, after anchor: Data?) async throws -> SourceChanges {
        let offset = anchor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        // Health never holds samples from the future: later hours of today appear as the day goes on.
        let now = Date()
        let all = Self.samples(for: metric).filter { $0.start <= now }
        guard offset < all.count else { return SourceChanges(upserts: [], deletions: [], anchor: anchor, hasMore: false) }
        // A real read takes a moment; this keeps the progress readable in a demo.
        try await Task.sleep(for: .milliseconds(100))
        let end = min(offset + Self.pageSize, all.count)
        return SourceChanges(upserts: Array(all[offset..<end]), deletions: [], anchor: Data(String(end).utf8),
                             hasMore: end < all.count)
    }

    private static func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private static func days(from first: Date, to last: Date, every step: Int = 1) -> [Date] {
        stride(from: 0, through: calendar.dateComponents([.day], from: first, to: last).day ?? 0, by: step)
            .map { calendar.date(byAdding: .day, value: $0, to: first)! }
    }

    private static func samples(for metric: HealthMetric) -> [HealthSample] {
        let today = calendar.startOfDay(for: Date())
        let recent = calendar.date(byAdding: .day, value: -60, to: today)!
        let seed = metric.rawValue.utf8.reduce(UInt64(5381)) { $0 &* 33 &+ UInt64($1) }

        func sample(_ start: Date, minutes: Double, _ value: (inout SeededGenerator) -> Double) -> HealthSample {
            var generator = SeededGenerator(seed: seed ^ UInt64(bitPattern: Int64(start.timeIntervalSince1970)))
            let id = withUnsafeBytes(of: (generator.next(), generator.next())) { UUID(uuid: $0.load(as: uuid_t.self)) }
            return HealthSample(id: id, metric: metric, start: start, end: start.addingTimeInterval(minutes * 60),
                                value: value(&generator), source: HealthSample.demoSource)
        }
        func random(_ range: ClosedRange<Double>, _ generator: inout SeededGenerator) -> Double {
            Double.random(in: range, using: &generator).rounded()
        }
        func totals(since first: Date, perHour: ClosedRange<Double>) -> [HealthSample] {
            days(from: first, to: recent.addingTimeInterval(-86_400)).map { day in
                sample(day.addingTimeInterval(7 * 3600), minutes: 14 * 60) { random(perHour, &$0) * 14 }
            } + days(from: recent, to: today).flatMap { day in
                (0..<24).map { hour in
                    sample(day.addingTimeInterval(Double(hour) * 3600), minutes: 60) { random(perHour, &$0) }
                }
            }
        }
        func readings(since first: Date, every step: Int = 1, _ range: ClosedRange<Double>, digits: Double = 1) -> [HealthSample] {
            days(from: first, to: today, every: step).map { day in
                sample(day.addingTimeInterval(9 * 3600), minutes: 0) { (Double.random(in: range, using: &$0) * digits).rounded() / digits }
            }
        }

        let iPhone = day(2014, 3, 12)
        let watch = day(2016, 5, 2)
        switch metric {
        case .stepCount: return totals(since: iPhone, perHour: 0...1200)
        case .distanceWalkingRunning: return totals(since: iPhone, perHour: 0...900)
        case .flightsClimbed: return totals(since: iPhone, perHour: 0...3)
        case .activeEnergyBurned: return totals(since: watch, perHour: 5...60)
        case .basalEnergyBurned: return totals(since: watch, perHour: 60...75)
        case .appleExerciseTime: return totals(since: watch, perHour: 0...6)
        case .appleStandTime: return totals(since: watch, perHour: 0...8)
        case .appleStandHour:
            // One sample per waking hour for the last 60 days, with HealthKit's values: 0 stood, 1 idle.
            return days(from: recent, to: today).flatMap { day in
                (7..<23).map { hour in
                    sample(day.addingTimeInterval(Double(hour) * 3600), minutes: 60) { random(0...1, &$0) }
                }
            }
        case .heartRate:
            return readings(since: watch, 58...95) + days(from: recent, to: today).flatMap { day in
                (0..<24).map { hour in
                    sample(day.addingTimeInterval(Double(hour) * 3600 + 1800), minutes: 0) { random(55...110, &$0) }
                }
            }
        case .restingHeartRate: return readings(since: watch, 52...60)
        case .walkingHeartRateAverage: return readings(since: watch, 90...105)
        case .heartRateVariabilitySDNN: return readings(since: watch, 35...70)
        case .respiratoryRate: return readings(since: watch, 13...16)
        case .oxygenSaturation: return readings(since: watch, 95...99)
        case .vo2Max: return readings(since: day(2018, 2, 1), every: 7, 39...45, digits: 10)
        case .bodyMass: return readings(since: iPhone, every: 7, 70...76, digits: 10)
        case .bodyFatPercentage: return readings(since: day(2015, 1, 5), every: 30, 16...21, digits: 10)
        case .mindfulSession:
            return days(from: day(2017, 1, 3), to: today, every: 3).map { day in
                // The session's time is its start and end; its value is HealthKit's "not applicable", 0.
                sample(day.addingTimeInterval(7 * 3600), minutes: 10) { _ in 0 }
            }
        case .workout:
            return days(from: day(2015, 6, 1), to: today, every: 2).enumerated().map { index, day in
                let (type, minutes, energy, distance): (UInt, Double, Double, Double) = switch index % 3 {
                case 0: (37, 32, 340, 5_200)
                case 1: (52, 45, 190, 3_600)
                default: (13, 60, 480, 21_000)
                }
                var workout = sample(day.addingTimeInterval(19 * 3600), minutes: minutes) { _ in minutes }
                workout.workout = Workout(activityType: type, energy: energy, distance: distance, indoor: false,
                                          temperature: 14, humidity: 60, averageHeartRate: 138, maximumHeartRate: 161)
                return workout
            }
        case .workoutRoute:
            // The last 60 days' workouts, each a loop a location a second, as a watch records it, so a demo sync
            // carries routes through the same encoding and envelopes as real ones.
            return samples(for: .workout).filter { $0.start >= recent }.flatMap { workout -> [HealthSample] in
                let seconds = Int(workout.end.timeIntervalSince(workout.start))
                let radius = (workout.workout?.distance ?? 5_000) / Double(seconds) * 900 / .pi
                let points = (0..<seconds).map { second in
                    let angle = Double(second) / 900 * 2 * .pi
                    return RoutePoint(time: workout.start.addingTimeInterval(Double(second)),
                                      latitude: 48.8625 + radius * sin(angle) / 111_320,
                                      longitude: 2.2495 + radius * cos(angle) / (111_320 * cos(48.8625 * .pi / 180)),
                                      altitude: 38 + 6 * sin(angle * 2), horizontalAccuracy: 5, speed: 3)
                }
                // The route's UUID is made from its workout's, so a reread replaces it.
                let route = UUID(uuid: withUnsafeBytes(of: workout.id.uuid) { bytes in
                    var copy = Array(bytes)
                    copy[0] ^= 0xFF
                    return (copy[0], copy[1], copy[2], copy[3], copy[4], copy[5], copy[6], copy[7], copy[8], copy[9], copy[10],
                            copy[11], copy[12], copy[13], copy[14], copy[15])
                })
                return WorkoutRoute.samples(route: route, workout: workout.id, start: workout.start, end: workout.end,
                                            points: points, source: workout.source)
            }
        case .bodyTemperature: return readings(since: watch, 36.3...37.0, digits: 10)
        case .bloodPressureSystolic: return readings(since: day(2019, 4, 1), every: 3, 112...128)
        case .bloodPressureDiastolic: return readings(since: day(2019, 4, 1), every: 3, 72...84)
        case .bloodGlucose: return readings(since: day(2020, 9, 1), 85...130)
        case .dietaryEnergyConsumed: return readings(since: day(2019, 1, 7), 1800...2600)
        case .dietaryProtein: return readings(since: day(2019, 1, 7), 50...110)
        case .dietaryWater: return readings(since: day(2019, 1, 7), 1500...2500)
        // Grams, as the catalogue stores it: 100 to 300 mg a day.
        case .dietaryCaffeine: return readings(since: day(2019, 1, 7), 0.1...0.3, digits: 1000)
        case .environmentalAudioExposure: return readings(since: day(2019, 10, 1), 50...75)
        case .walkingSpeed: return readings(since: day(2020, 9, 20), 1.1...1.4, digits: 100)
        case .headache:
            // HealthKit's severity: 2 mild to 4 severe (1 is "not present").
            return days(from: day(2020, 1, 4), to: today, every: 9).map { day in
                sample(day.addingTimeInterval(14 * 3600), minutes: 120) { random(2...4, &$0) }
            }
        case .medication:
            return Self.medications.map { medication in
                var sample = HealthSample(id: medication.sampleID, metric: .medication, start: recent, end: recent,
                                          value: 0, source: HealthSample.demoSource)
                sample.medication = medication
                return sample
            }
        case .medicationDoseEvent:
            return days(from: recent, to: today).map { day in
                var dose = sample(day.addingTimeInterval(8 * 3600), minutes: 0) { random(0...9, &$0) > 0 ? 1 : 0 }
                dose.medicationDose = MedicationDose(medication: Self.medications[0].conceptIdentifier,
                                                     status: dose.value == 1 ? "taken" : "skipped", quantity: dose.value, unit: "count")
                return dose
            }
        case .sleepAnalysis:
            // Older nights are a single "asleep" sample, as before watchOS 9; the last 60 have stages.
            let stagesSince = recent
            return days(from: watch, to: calendar.date(byAdding: .day, value: -1, to: today)!).flatMap { day in
                let bedtime = day.addingTimeInterval(23 * 3600)
                guard day >= stagesSince else { return [sample(bedtime, minutes: 450) { _ in 1 }] }
                var start = bedtime
                return [(3.0, 90.0), (4.0, 60.0), (3.0, 120.0), (5.0, 90.0)].map { stage, minutes in
                    defer { start = start.addingTimeInterval(minutes * 60) }
                    return sample(start, minutes: minutes) { _ in stage }
                }
            }
        default:
            return []
        }
    }

    private static let medications = [
        Medication(conceptIdentifier: "demo.vitamin-d", name: "Vitamin D3 1000 IU", form: "capsule", isArchived: false, hasSchedule: true),
        Medication(conceptIdentifier: "demo.ibuprofen", name: "Ibuprofen 200 mg", form: "tablet", isArchived: false, hasSchedule: false),
    ]
}

/// A pretend Mac for any demo run: accepts every envelope after a short wait, like a Mac on the same Wi-Fi. Lets the
/// sync screens be tried in the simulator without pairing a real Mac, and keeps made-up data from ever reaching one.
struct DemoMac: SyncTransport {
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-demoMac") }

    func push(_ envelope: SealedEnvelope) async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

    func pull(after cursor: SyncCursor?) async throws -> PullResult {
        PullResult(envelopes: [], cursor: cursor, hasMore: false)
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed | 1 }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
