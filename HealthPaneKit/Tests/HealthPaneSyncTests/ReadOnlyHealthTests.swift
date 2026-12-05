import Foundation
import Testing

/// HealthPane only ever reads Health (docs/security.md). These checks read the source, so a write to Health, or a
/// request for write access, fails the tests the moment it is added, wherever it is added.
@Suite struct ReadOnlyHealthTests {
    /// The repository's root, from this file's place in it.
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// Every Swift file in the apps and the package's sources that imports HealthKit: only those can write to it.
    private static func healthKitFiles() throws -> [(path: String, text: String)] {
        var files: [(String, String)] = []
        for folder in ["Apps", "HealthPaneKit/Sources"] {
            let enumerator = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                guard url.pathExtension == "swift", !url.path.contains("/.build/") else { continue }
                let text = try String(contentsOf: url, encoding: .utf8)
                if text.contains("import HealthKit") { files.append((url.path, text)) }
            }
        }
        return files
    }

    @Test func asksHealthKitToReadOnly() throws {
        let source = try String(contentsOf: Self.root.appendingPathComponent("HealthPaneKit/Sources/HealthPaneSync/HealthKitSource.swift"),
                                encoding: .utf8)
        #expect(source.contains("requestAuthorization(toShare: [], read:"), "the authorization sheet must ask for no write access")
        let files = try Self.healthKitFiles()
        #expect(!files.isEmpty)
        for (path, text) in files {
            for line in text.split(separator: "\n") where line.contains("toShare:") {
                #expect(line.contains("toShare: []"), "asks to write to Health in \(path): \(line)")
            }
        }
    }

    @Test func neverWritesOrDeletesInHealth() throws {
        // HKHealthStore's save and delete calls, and the builders and sessions that save workouts and series.
        let writes = /\.(save|delete|deleteObject|deleteObjects)\(|splitTotalEnergy|HK(Live)?WorkoutBuilder|HKWorkoutSession|HKWorkoutRouteBuilder|HKQuantitySeriesSampleBuilder|HKHeartbeatSeriesBuilder|recoverActiveWorkoutSession/
        for (path, text) in try Self.healthKitFiles() {
            for line in text.split(separator: "\n") where line.contains(writes) {
                #expect(Bool(false), "writes to Health in \(path): \(line)")
            }
        }
    }

    /// Without this key iOS refuses any write access, so the app can't be given it by mistake.
    @Test func declaresNoReasonToWrite() throws {
        for file in ["project.yml", "Apps/iPhone/Info.plist", "Apps/iPhone/HealthPane.entitlements"] {
            let text = try String(contentsOf: Self.root.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("NSHealthUpdateUsageDescription"), "\(file)")
        }
    }
}
