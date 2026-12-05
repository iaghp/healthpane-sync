import Foundation

enum DemoState {
    static let phoneID = UUID(uuidString: "D3E0A1B2-5C4D-4E6F-8A9B-0C1D2E3F4A5B")!

    static let diskUsage = DiskUsage(database: 392_600_000, envelopes: 4_000, other: 12_000, archived: 984_000_000)

    @MainActor static func batchLog(now: Date = .now) -> BatchLog {
        let wifi = (0..<14).map { index in
            BatchLog.Entry(date: now.addingTimeInterval(Double(-index * 3 - 40)), route: .wifi, batches: 1,
                           bytes: 180_000 + (index * 37_919) % 260_000, applied: index > 1)
        }
        let relay = BatchLog.Entry(date: now.addingTimeInterval(-900), route: .relay, batches: 12, bytes: nil, applied: true)
        return BatchLog(entries: wifi + [relay])
    }
}
