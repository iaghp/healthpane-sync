import Foundation
import Testing
@testable import HealthPaneSync

@Suite struct SyncRecordTests {
    private let day = Date(timeIntervalSince1970: 1_800_000_000)
    private let now = Date(timeIntervalSince1970: 1_800_086_400)

    /// A phone that has sent its whole history once, back to `day`, with one earlier sync that stopped short.
    private var synced: SyncRecord {
        var record = SyncRecord(history: .sent, lastSync: day, lastSent: 3, earliestRead: day, earliestSent: day,
                                samplesRead: [.heartRate: 10])
        record.problem = "Your Mac isn't reachable right now."
        return record
    }

    /// A sync's progress after reading `samples` heart rate samples, the earliest starting at `earliest` and the
    /// latest ending at `latest`.
    private func progress(samples: Int, earliest: Date, latest: Date? = nil) -> SyncEngine.Progress {
        var progress = SyncEngine.Progress(reading: .heartRate, sent: 0, waiting: 0, earliestSample: earliest, latestSample: latest)
        progress.samplesRead = [.heartRate: samples]
        return progress
    }

    @Test func aSyncCountsWhatItReadAndHowFarBackItGoes() {
        let older = day.addingTimeInterval(-86_400)
        let record = synced.reading(progress(samples: 4, earliest: older), of: .sync(everyType: false),
                                    countedBefore: synced.samplesRead)
        #expect(record.samplesRead == [.heartRate: 14])
        #expect(record.earliestRead == older)
        #expect(record.earliestSent == day, "not on the Mac until the sync ends")

        var unknown = synced
        unknown.history = .unknown
        #expect(unknown.reading(progress(samples: 4, earliest: older), of: .sync(everyType: true),
                                countedBefore: [:]).earliestRead == day, "recent changes say nothing about how far back it goes")
    }

    /// A targeted resend does not alter the recorded earliest or latest sync history bounds.
    @Test func aResendReadingAnOlderSampleLeavesTheHistoryAlone() {
        let record = synced.reading(progress(samples: 4, earliest: day.addingTimeInterval(-86_400), latest: now), of: .resend,
                                    countedBefore: synced.samplesRead)
        #expect(record == synced)
    }

    @Test func aSyncMovesHowRecentTheDataIs() {
        var record = synced
        record.latestRead = day
        record.latestSent = day
        let newer = record.reading(progress(samples: 1, earliest: now, latest: now), of: .sync(everyType: false),
                                   countedBefore: [:])
        #expect(newer.latestRead == now)
        #expect(newer.latestSent == day, "not on the Mac until the sync ends")
        #expect(newer.earliestRead == day)

        let older = record.reading(progress(samples: 1, earliest: now, latest: day.addingTimeInterval(-60)),
                                   of: .sync(everyType: false), countedBefore: [:])
        #expect(older.latestRead == day, "an older sample doesn't move it back")

        // Unlike the earliest date, known whatever the history: any sync reads up to now.
        record.history = .unknown
        #expect(record.reading(progress(samples: 1, earliest: now, latest: now), of: .sync(everyType: false),
                               countedBefore: [:]).latestRead == now)
        #expect(SyncRecord(history: .pending).reading(progress(samples: 1, earliest: now, latest: now),
                                                      of: .sync(everyType: true), countedBefore: [:]).latestRead == now)
    }

    @Test func theLatestIsOnTheMacOnceASyncEndsWithNothingLeftOnTheRelay() {
        let read = SyncRecord(history: .sent, earliestSent: day, latestRead: now, latestSent: day)

        let collected = read.applying(.finished(sent: 1, read: 1, leftOnRelay: false), of: .sync(everyType: false), at: now)
        #expect(collected.latestSent == now)

        let onRelay = read.applying(.finished(sent: 1, read: 1, leftOnRelay: true), of: .sync(everyType: false), at: now)
        #expect(onRelay.latestSent == day, "on the relay, not yet on the Mac")

        let interrupted = read.applying(.interrupted(sent: 1, problem: "Locked"), of: .sync(everyType: false), at: now)
        #expect(interrupted.latestSent == day)
        #expect(read.applying(.stopped, of: .sync(everyType: false), at: now).latestSent == day)
        #expect(read.applying(.finished(sent: 1, read: 1, leftOnRelay: false), of: .resend, at: now).latestSent == day,
                "a resend only records its own outcome")
    }

    @Test func aFinishedSyncOfEveryTypeHasSentTheWholeHistory() {
        let first = SyncRecord(history: .pending, earliestRead: day)

        let some = first.applying(.finished(sent: 2, read: 2, leftOnRelay: false), of: .sync(everyType: false), at: now)
        #expect(some.history == .pending, "only a sweep of every type reads it all")
        #expect(some.lastSync == now && some.lastSent == 2 && some.earliestSent == day)

        let all = first.applying(.finished(sent: 5, read: 4, leftOnRelay: true), of: .sync(everyType: true), at: now)
        #expect(all.history == .sent)
        #expect(all.lastSent == 5, "with what earlier syncs left")
        #expect(all.earliestSent == nil, "on the relay, not yet on the Mac")
    }

    @Test func aFinishedSyncClearsTheProblemAndAnInterruptedOneKeepsItsCount() {
        let finished = synced.applying(.finished(sent: 1, read: 1, leftOnRelay: false), of: .sync(everyType: true), at: now)
        #expect(finished.problem == nil)

        let stopped = synced.applying(.interrupted(sent: 7, problem: "Locked"), of: .sync(everyType: true), at: now)
        #expect(stopped.lastSent == 7 && stopped.problem == "Locked")
        #expect(stopped.lastSync == day && stopped.earliestSent == day && stopped.history == .sent)
    }

    /// A resend records only its own outcome without overwriting the regular sync's count or error state.
    @Test func aResendRecordsOnlyItsOwnOutcome() {
        let ordinary = synced
        let finished = ordinary.applying(.finished(sent: 6, read: 4, leftOnRelay: true), of: .resend, at: now)
        let interrupted = ordinary.applying(.interrupted(sent: 2, problem: "Locked"), of: .resend, at: now)
        let stopped = ordinary.applying(.stopped, of: .resend, at: now)

        #expect(finished.resend == .sent(4), "its own batches, not the backlog sent first")
        #expect(interrupted.resend == .failed("Locked"))
        #expect(stopped.resend == nil, "nothing went wrong")
        for var record in [finished, interrupted, stopped] {
            record.resend = nil
            #expect(record == ordinary)
        }
        #expect(finished.applying(.stopped, of: .resend, at: now).resend == nil, "only the last resend shows")
    }
}
