import Foundation
import Testing
@testable import HealthPaneSync

/// Counts the asks, and says what the next one answers.
private actor Asked {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

/// Waiting for a device to compare a Verify's checks: until it answers, for a limited time, and no longer than Stop.
@Suite struct AnswerWaitTests {
    private let clock = ContinuousClock()

    @Test func anAnswerThatComesLateEndsTheWait() async {
        let asked = Asked()
        let ending = await AnswerWait.run(for: .seconds(5), every: .milliseconds(10), clock: clock) { await asked.next() == 3 }
        #expect(ending == .answered)
        #expect(await asked.count == 3, "asked at once, then again until the device had compared")
    }

    /// The wait budget is wall-clock time rather than retry count: a slow request consumes the budget and is
    /// canceled when the deadline expires.
    @Test func theTimeAllowedIsTimeElapsedAndCutsShortASlowAsk() async {
        let asked = Asked()
        let started = clock.now
        let ending = await AnswerWait.run(for: .milliseconds(150), every: .milliseconds(10), clock: clock) {
            _ = await asked.next()
            // A device that doesn't answer: the ask waits far longer than the time allowed, unless it is canceled.
            try? await Task.sleep(for: .seconds(10))
            return false
        }
        #expect(ending == .timedOut)
        #expect(clock.now - started < .seconds(2))
        #expect(await asked.count == 1)
    }

    /// Stop cancels the wait: it ends at once, the ask under way is canceled, and nothing is asked afterwards.
    @Test func stopEndsTheWaitAndTheAskUnderWay() async {
        let asked = Asked()
        let started = clock.now
        let wait = Task {
            await AnswerWait.run(for: .seconds(30), every: .milliseconds(10), clock: ContinuousClock()) {
                _ = await asked.next()
                try? await Task.sleep(for: .seconds(10))
                return false
            }
        }
        try? await Task.sleep(for: .milliseconds(60))
        wait.cancel()
        #expect(await wait.value == .stopped)
        #expect(clock.now - started < .seconds(2))
        let count = await asked.count
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await asked.count == count, "nothing is asked once it has stopped")
    }

    /// With nothing to wait for, it asks once and is done.
    @Test func nothingWaitedForIsAnsweredAtOnce() async {
        let asked = Asked()
        let ending = await AnswerWait.run(for: .seconds(5), every: .seconds(5), clock: clock) {
            _ = await asked.next()
            return true
        }
        #expect(ending == .answered)
        #expect(await asked.count == 1)
    }
}
