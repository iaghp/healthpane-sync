import Foundation

/// Polls for verification answers from paired devices after Verify sends checks (docs/verify.md).
/// Stops immediately on user cancellation or backgrounding; unanswered checks remain in the ledger for the next sync.
public enum AnswerWait {
    public enum Ending: Sendable, Equatable {
        case answered
        case timedOut
        case stopped
    }

    /// `budget` measures total wall-clock time including network waits. `ask` must honor task cancellation.
    public static func run<C: Clock>(for budget: Duration, every interval: Duration, clock: C,
                                     ask: @escaping @Sendable () async -> Bool) async -> Ending where C.Duration == Duration {
        let deadline = clock.now.advanced(by: budget)
        return await withTaskGroup(of: Ending?.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    if await ask() { return .answered }
                    do { try await clock.sleep(for: interval) } catch { break }
                }
                return nil
            }
            group.addTask {
                do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return nil }
                return .timedOut
            }
            var ending: Ending?
            for await result in group {
                guard let result else { continue }
                ending = result
                // The other one stops: the asking when the time is up, the timer once there is an answer.
                group.cancelAll()
                break
            }
            return ending ?? .stopped
        }
    }
}
