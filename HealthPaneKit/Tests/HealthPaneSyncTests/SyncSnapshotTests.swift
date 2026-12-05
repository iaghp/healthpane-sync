import Foundation
import Testing
@testable import HealthPaneSync

@Suite struct SyncSnapshotTests {
    private func progress(reading: HealthMetric?, metrics: [HealthMetric], finished: Set<HealthMetric>,
                          waiting: Int = 0) -> SyncEngine.Progress {
        var progress = SyncEngine.Progress(reading: reading, sent: 0, waiting: waiting, earliestSample: nil)
        progress.metrics = metrics
        progress.finished = finished
        return progress
    }

    @Test func aRunningSyncCountsKindsFinishedOutOfKindsToRead() {
        let snapshot = SyncSnapshot(progress(reading: .heartRate, metrics: [.stepCount, .heartRate, .sleepAnalysis],
                                             finished: [.stepCount], waiting: 4), samplesRead: 1_000_000)
        #expect(snapshot.phase == .reading(.heartRate))
        #expect(snapshot.title == "Reading Heart Rate")
        #expect(snapshot.kindsLine == "1 of 3 kinds read")
        #expect(snapshot.fraction == 1.0 / 3)
        #expect(snapshot.samplesRead == 1_000_000)
        #expect(snapshot.waiting == 4)
        #expect(snapshot.isRunning)
    }

    @Test func beforeReadingStartsItIsSendingWithNothingCounted() {
        for snapshot in [SyncSnapshot(nil, samplesRead: 0),
                         SyncSnapshot(progress(reading: nil, metrics: [], finished: [], waiting: 12), samplesRead: 0)] {
            #expect(snapshot.phase == .sending)
            #expect(snapshot.kindsLine == nil)
            // No division by zero: the bar stays empty rather than showing NaN.
            #expect(snapshot.fraction == 0)
        }
    }

    @Test func endingKeepsTheCountsAndSaysWhatToDo() {
        let running = SyncSnapshot(progress(reading: .heartRate, metrics: [.stepCount, .heartRate], finished: [.stepCount]),
                                   samplesRead: 10)
        let locked = running.ending(.paused(.locked))
        #expect(locked.kindsLine == "1 of 2 kinds read")
        #expect(locked.samplesRead == 10)
        #expect(!locked.isRunning)
        #expect(locked.title == "Paused while iPhone is locked")
        #expect(locked.explanation?.contains("Open HealthPane") == true)
        #expect(running.ending(.done(viaRelay: false)).explanation == nil)
        #expect(running.ending(.done(viaRelay: true)).title == "Sent to your relay")
        #expect(running.ending(.failed("The Mac refused it.")).explanation == "The Mac refused it.")
    }

    /// A Live Activity left showing "Reading" after iOS suspended the app would be a lie.
    @Test func aStaleRunningSyncShowsAsPausedButAnEndedOneStaysAsItWas() {
        let running = SyncSnapshot(progress(reading: .heartRate, metrics: [.heartRate], finished: []), samplesRead: 1)
        #expect(running.seen(isStale: false) == running)
        #expect(running.seen(isStale: true).phase == .paused(.inBackground))
        let synced = running.ending(.done(viaRelay: false))
        #expect(synced.seen(isStale: true) == synced)
    }

    @Test func roundTripsThroughJSONAsActivityKitStoresIt() throws {
        for phase: SyncSnapshot.Phase in [.reading(.heartRate), .sending, .paused(.macUnreachable),
                                         .done(viaRelay: true), .failed("Stopped")] {
            let snapshot = SyncSnapshot(phase: phase, kindsRead: 87, kindsToRead: 191, samplesRead: 1_000_000, waiting: 3)
            let decoded = try JSONDecoder().decode(SyncSnapshot.self, from: JSONEncoder().encode(snapshot))
            #expect(decoded == snapshot)
        }
    }
}

@Test func progressShowsOnceASecondOnlyForAUserStartedSyncOffScreen() {
    #expect(SyncSnapshot.progressInterval(isLive: true, appActive: false) == .seconds(1))
    #expect(SyncSnapshot.progressInterval(isLive: true, appActive: true) == .milliseconds(200))
    // A background wake keeps the fast rate, so it ends as soon as it can.
    #expect(SyncSnapshot.progressInterval(isLive: false, appActive: false) == .milliseconds(200))
    #expect(SyncSnapshot.progressInterval(isLive: false, appActive: true) == .milliseconds(200))
}

/// iOS 26's own progress card for a continued sync can't be hidden: a Live Activity under it would be a second card.
@Test func theLiveActivityShowsOnlyWithoutTheSystemsProgressCard() {
    #expect(SyncSnapshot.showsLiveActivity(continuesInBackground: false))
    #expect(!SyncSnapshot.showsLiveActivity(continuesInBackground: true))
}
