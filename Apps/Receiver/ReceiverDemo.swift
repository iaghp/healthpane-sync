import Foundation
import HealthPaneStore
import HealthPaneSync

enum ReceiverDemo {
    static func seed(_ database: HealthDatabase) async throws {
        let now = Date.now
        try await database.apply(ChangeBatch(streamID: UUID(), sequence: 1, deviceID: "demo", createdAt: now,
                                             upserts: samples(upTo: now), deletions: []))
        try await database.commit()
    }

    private static func samples(upTo now: Date) -> [HealthSample] {
        var samples: [HealthSample] = []
        func add(_ metric: HealthMetric, _ start: Date, minutes: Double, _ value: Double) {
            samples.append(HealthSample(id: UUID(), metric: metric, start: start, end: start.addingTimeInterval(minutes * 60),
                                        value: value, source: HealthSample.demoSource))
        }
        for hoursAgo in 1...(30 * 24) {
            let hour = now.addingTimeInterval(Double(-hoursAgo) * 3600)
            let ofDay = hoursAgo % 24
            for minute in stride(from: 0.0, to: 60, by: 10) {
                add(.heartRate, hour.addingTimeInterval(minute * 60), minutes: 0, Double(58 + (hoursAgo * 7 + Int(minute)) % 40))
            }
            if ofDay < 16 {
                add(.stepCount, hour, minutes: 60, Double(200 + (hoursAgo * 131) % 900))
                add(.activeEnergyBurned, hour, minutes: 60, Double(15 + (hoursAgo * 17) % 60))
            }
            guard ofDay == 0 else { continue }
            add(.sleepAnalysis, hour.addingTimeInterval(-8 * 3600), minutes: 450, Double(SleepStage.asleepUnspecified.rawValue))
            add(.respiratoryRate, hour, minutes: 0, 14)
            add(.dietaryEnergyConsumed, hour, minutes: 0, 650)
            add(.bodyMass, hour, minutes: 0, 72)
        }
        return samples
    }
}
