import Foundation

/// Captures a user-initiated sync interrupted by device lock (when HealthKit becomes unreadable) so
/// a notification or in-app banner can resume it with one tap (docs/background-sync.md).
public struct PausedSync: Codable, Sendable, Equatable {
    public enum Operation: Codable, Sendable, Equatable {
        /// Sync now, or the whole history. Send everything again has started over already, so carrying it on is a sync.
        case sync
        case resend(metrics: [HealthMetric], period: DateInterval)
        case verify(range: DateInterval, metrics: [HealthMetric]?)

        public func remaining(after progress: SyncEngine.Progress?) -> Operation {
            let finished = progress?.finished ?? []
            switch self {
            case .sync:
                return .sync
            case .resend(let metrics, let period):
                let left = metrics.filter { !finished.contains($0) }
                return left.isEmpty ? .sync : .resend(metrics: left, period: period)
            case .verify(let range, let metrics):
                // Before reading started there is no list of kinds yet: all of them again.
                guard let all = metrics ?? progress.flatMap({ $0.metrics.isEmpty ? nil : $0.metrics }) else { return self }
                let left = all.filter { !finished.contains($0) }
                return left.isEmpty ? .sync : .verify(range: range, metrics: left)
            }
        }
    }

    public var operation: Operation
    public var at: Date

    public init(_ operation: Operation, at: Date = Date()) {
        self.operation = operation
        self.at = at
    }

    public static func after(_ operation: Operation, live: Bool, locked: Bool, stopped: Bool, finished: Bool,
                             at date: Date = Date()) -> PausedSync? {
        guard live, locked, !stopped, !finished else { return nil }
        return PausedSync(operation, at: date)
    }

    /// Whether a sync of `kind` that ended with `outcome` did what this pause would carry on, as a sync when the app
    /// opens does for a paused Sync now.
    public func isCarriedOn(by kind: PhoneSync.Kind, outcome: PhoneSync.Outcome) -> Bool {
        operation == .sync && [.sync, .everything].contains(kind) && outcome == .done
    }
}
