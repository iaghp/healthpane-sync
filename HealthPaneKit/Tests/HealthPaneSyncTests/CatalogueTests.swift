import Foundation
import Testing
@testable import HealthPaneSync

@Suite struct CatalogueTests {
    /// The metrics that shipped before the catalogue. Their wire names are in every existing database.
    static let legacyWireNames = [
        "stepCount", "distanceWalkingRunning", "activeEnergyBurned", "basalEnergyBurned", "flightsClimbed",
        "appleExerciseTime", "appleStandTime", "appleStandHour", "workout", "heartRate", "restingHeartRate",
        "walkingHeartRateAverage", "heartRateVariabilitySDNN", "respiratoryRate", "oxygenSaturation", "vo2Max",
        "bodyMass", "bodyFatPercentage", "sleepAnalysis", "mindfulSession",
    ]

    @Test func keepsTheLegacyWireNames() {
        let known = Set(HealthMetric.allCases.map(\.rawValue))
        for name in Self.legacyWireNames {
            #expect(known.contains(name), "\(name) must keep its wire name")
        }
        #expect(HealthMetric.vo2Max.rawValue == "vo2Max")
        #expect(HealthMetric.heartRateVariabilitySDNN.rawValue == "heartRateVariabilitySDNN")
    }

    /// Units existing data is stored in. Changing one would silently rescale every stored value.
    @Test func keepsTheLegacyUnits() {
        let units: [HealthMetric: String] = [
            .stepCount: "count", .distanceWalkingRunning: "m", .activeEnergyBurned: "kcal", .basalEnergyBurned: "kcal",
            .flightsClimbed: "count", .appleExerciseTime: "min", .appleStandTime: "min", .heartRate: "count/min",
            .restingHeartRate: "count/min", .walkingHeartRateAverage: "count/min", .heartRateVariabilitySDNN: "ms",
            .respiratoryRate: "count/min", .oxygenSaturation: "%", .bodyMass: "kg", .bodyFatPercentage: "%",
            .workout: "min",
        ]
        for (metric, unit) in units {
            #expect(metric.unit == unit, "\(metric.rawValue)")
        }
    }

    @Test func everyEntryIsComplete() {
        let entries = HealthMetric.Entry.catalogue
        #expect(entries.count > 190)
        #expect(Set(entries.map(\.metric)).count == entries.count, "wire names are unique")
        #expect(Set(entries.map(\.healthKitIdentifier)).count == entries.count, "HealthKit identifiers are unique")
        for entry in entries {
            #expect(!entry.title.isEmpty && entry.title != entry.metric.rawValue, "\(entry.metric.rawValue) has a real title")
            #expect(entry.healthKitIdentifier.hasPrefix("HK"))
            #expect(entry.metric.isKnown)
        }
    }

    /// High-frequency sensor metrics wake the iPhone at most hourly; lower-frequency events wake it immediately.
    @Test func onlyRareDataWakesTheiPhoneAtOnce() {
        let frequent: [HealthMetric] = [
            .activeEnergyBurned, .physicalEffort, .basalEnergyBurned, .heartRate, .distanceWalkingRunning, .stepCount,
            .appleStandTime, .environmentalAudioExposure, .headphoneAudioExposure, .bloodGlucose,
        ]
        for metric in frequent { #expect(!metric.wakesImmediately, "\(metric.rawValue)") }
        let rare: [HealthMetric] = [
            .workout, .sleepAnalysis, .medicationDoseEvent, .medication, .bodyMass, .headache, .mindfulSession,
            .dietaryEnergyConsumed, .irregularHeartRhythmEvent, .menstrualFlow,
        ]
        for metric in rare { #expect(metric.wakesImmediately, "\(metric.rawValue)") }
    }

    @Test func isGroupedByCategory() {
        let order = HealthCategory.allCases
        let positions = HealthMetric.allCases.map { order.firstIndex(of: $0.category)! }
        #expect(positions == positions.sorted())
    }

    @Test func describesKindsAndAggregations() {
        #expect(HealthMetric.stepCount.kind == .quantity && HealthMetric.stepCount.aggregation == .sum)
        #expect(HealthMetric.bodyTemperature.aggregation == .average && HealthMetric.bodyTemperature.unit == "degC")
        #expect(HealthMetric.bloodPressureSystolic.unit == "mmHg")
        #expect(HealthMetric.mindfulSession.kind == .category && HealthMetric.mindfulSession.aggregation == .duration)
        #expect(HealthMetric.headache.aggregation == .occurrences && HealthMetric.headache.category == .symptoms)
        #expect(HealthMetric.sleepAnalysis.aggregation == .sleep)
        #expect(HealthMetric.workout.kind == .workout && HealthMetric.workout.aggregation == .workout)
        #expect(HealthMetric.medicationDoseEvent.kind == .medicationDose)
        #expect(HealthMetric.medication.kind == .medication && HealthMetric.medication.category == .medications)
        #expect(HealthMetric.headache.title == "Headache" && HealthMetric.oxygenSaturation.title == "Blood Oxygen")
    }

    @Test func marksTheValuesThatMeanItDidntHappen() {
        #expect(HealthMetric.appleStandHour.entry?.absentValue == 1, "idle")
        #expect(HealthMetric.headache.entry?.absentValue == 1, "not present")
        #expect(HealthMetric.menstrualFlow.entry?.absentValue == 5, "none")
        #expect(HealthMetric.mindfulSession.entry?.absentValue == nil)
        #expect(HealthMetric.stepCount.entry?.absentValue == nil)
    }

    @Test func fallsBackForAMetricItDoesntKnow() {
        let future = HealthMetric(rawValue: "somethingNew")
        #expect(!future.isKnown)
        #expect(future.title == "somethingNew" && future.kind == .quantity && future.unit == "")
        #expect(future.aggregation == .average && future.category == .other)
    }

    @Test func encodesAsItsWireName() throws {
        #expect(try JSONEncoder().encode([HealthMetric.stepCount]) == Data(#"["stepCount"]"#.utf8))
        #expect(try JSONDecoder().decode([HealthMetric].self, from: Data(#"["vo2Max"]"#.utf8)) == [.vo2Max])
    }

    /// The checked-in catalogue is what the generator makes from the iOS SDK it records. The test runs only
    /// with that same SDK installed, so a contributor on another Xcode isn't failed by Apple's newer types.
    /// To take up a new SDK, run the command in `docs/health-data.md` and review the new types.
    @Test(.enabled(if: CatalogueGenerator.isAvailable, "needs the iOS SDK the catalogue was generated from"))
    func matchesTheGeneratorOutput() throws {
        let checkedIn = try String(contentsOf: CatalogueGenerator.catalogueFile, encoding: .utf8)
        #expect(try CatalogueGenerator.run() == checkedIn)
    }
}

/// Runs `Scripts/generate-health-catalogue.swift`, which needs Xcode's iOS SDK.
enum CatalogueGenerator {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let script = repository.appendingPathComponent("Scripts/generate-health-catalogue.swift")
    static let catalogueFile = repository.appendingPathComponent("HealthPaneKit/Sources/HealthPaneSync/HealthCatalogue.swift")

    /// Whether this Mac has the iOS SDK named in the catalogue's `// iOS SDK:` line.
    static var isAvailable: Bool {
        #if os(macOS)
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun"),
              let checkedIn = try? String(contentsOf: catalogueFile, encoding: .utf8),
              let line = checkedIn.split(separator: "\n").first(where: { $0.hasPrefix("// iOS SDK: ") }),
              let installed = try? launch("/usr/bin/xcrun", ["--sdk", "iphoneos", "--show-sdk-version"]) else { return false }
        return line.dropFirst("// iOS SDK: ".count) == installed.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        false
        #endif
    }

    static func run() throws -> String {
        try launch("/usr/bin/xcrun", ["swift", script.path])
    }

    private static func launch(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
