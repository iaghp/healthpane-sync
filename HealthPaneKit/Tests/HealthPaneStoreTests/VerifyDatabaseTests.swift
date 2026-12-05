import Foundation
import Testing
import HealthPaneSecurity
import HealthPaneSync
@testable import HealthPaneStore

/// November 2026, in UTC: the month Verify checks here.
private let november = UTCMonth.interval(UTCMonth.index(of: Date(timeIntervalSince1970: 1_794_000_000)))
private let december = UTCMonth.interval(UTCMonth.index(of: november.end))

private func sample(_ metric: HealthMetric = .heartRate, _ value: Double = 60, at start: Date, id: UUID = UUID()) -> HealthSample {
    HealthSample(id: id, metric: metric, start: start, end: start.addingTimeInterval(60), value: value, source: "watch")
}

private func day(_ day: Double) -> Date { november.start.addingTimeInterval((day - 1) * 86_400) }

private let stream = UUID()

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
}()

private func batch(_ sequence: UInt64, upserts: [HealthSample] = [], deletions: [UUID] = [],
                   summaries: [PeriodSummary]? = nil, manifest: PeriodManifest? = nil) -> ChangeBatch {
    var batch = ChangeBatch(streamID: stream, sequence: sequence, deviceID: "iphone",
                            createdAt: november.start.addingTimeInterval(Double(sequence)), upserts: upserts, deletions: deletions)
    batch.summaries = summaries
    batch.manifest = manifest
    return batch
}

/// The iPhone's summary of what Health holds, computed as the phone does.
private func phoneSummary(_ health: [HealthSample], _ metric: HealthMetric = .heartRate, in period: DateInterval = november) -> PeriodSummary {
    var tally = PeriodSummary.Tally()
    let range = milliseconds(period.start)..<milliseconds(period.end)
    for sample in health where sample.metric == metric && range.contains(milliseconds(sample.start)) { tally.add(sample) }
    return PeriodSummary(metric: metric, period: period, tally: tally)
}

private func ids(in database: HealthDatabase, _ metric: HealthMetric = .heartRate, in period: DateInterval = november) async throws -> Set<UUID> {
    Set(try await database.samples(metric, in: period).map(\.id))
}

extension HealthDatabase {
    /// Removes the listed extra samples for a month after confirmation and returns the count removed.
    @discardableResult
    func removeShown(of metric: HealthMetric, in period: DateInterval, at date: Date = Date()) throws -> Int {
        guard let shown = try extras(of: metric, in: period) else { return 0 }
        return try removeExtras(shown, at: date)
    }
}

@Suite struct VerifyDatabaseTests {
    @Test func theMacSummarisesWhatItStoredAsThePhoneDoes() async throws {
        let health = (0..<50).map { sample(.heartRate, Double($0) * 0.37, at: day(1).addingTimeInterval(Double($0) * 3_600.000_7)) }
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health.shuffled()))
        #expect(try await database.summary(of: .heartRate, in: november) == phoneSummary(health))
        // After a Send again the Mac has the same samples, once.
        try await database.apply(batch(2, upserts: health))
        #expect(try await database.summary(of: .heartRate, in: november) == phoneSummary(health))
    }

    @Test func aSampleBelongsToTheMonthItStartsIn() async throws {
        let atStart = sample(at: november.start), beforeEnd = sample(at: november.end.addingTimeInterval(-0.001))
        let next = sample(at: november.end), before = sample(at: november.start.addingTimeInterval(-0.001))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: [atStart, beforeEnd, next, before]))
        #expect(try await database.summary(of: .heartRate, in: november) == phoneSummary([atStart, beforeEnd]))
        #expect(try await database.summary(of: .heartRate, in: december) == phoneSummary([next], in: december))
    }

    @Test func recordsAMatch() async throws {
        let health = [sample(at: day(2)), sample(at: day(3))]
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health))
        try await database.apply(batch(2, summaries: [phoneSummary(health), phoneSummary([], in: december)]))
        let verification = try await database.verification()
        #expect(verification.checkedKinds == 1 && verification.verifiedKinds == 1)
        #expect(verification.differences.isEmpty)
        #expect(verification.span == DateInterval(start: november.start, end: december.end))
        let report = try await database.verifyReport(macID: UUID())
        #expect(report.differences.isEmpty && report.notRepaired == 0)
        #expect(report.checked == [stream.uuidString: [2]], "the batch with the summaries, not the samples'")
        #expect(report.holdsSince == day(2))
    }

    @Test func findsAValueStoredWithAnotherMeaning() async throws {
        let health = [sample(.heartRate, 64, at: day(2)), sample(.heartRate, 70, at: day(3))]
        var stored = health
        stored[1].value *= 100
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: stored))
        try await database.apply(batch(2, summaries: [phoneSummary(health)]))
        let difference = try #require(try await database.verification().differences.first)
        #expect((difference.phoneCount, difference.macCount) == (2, 2))
        #expect(try await database.verifyReport(macID: UUID()).differences.count == 1)
    }

    @Test func findsAMissingSampleAndAResendRepairsIt() async throws {
        let health = [sample(at: day(2)), sample(at: day(3)), sample(at: day(4))]
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: Array(health.prefix(2))))
        try await database.apply(batch(2, summaries: [phoneSummary(health)]))
        let difference = try #require(try await database.verifyReport(macID: UUID()).differences.first)
        #expect((difference.phoneCount, difference.macCount) == (3, 2))
        // The repair: the period sent again, its manifest, then a fresh summary.
        try await database.apply(batch(3, upserts: health))
        try await database.apply(batch(4, manifest: PeriodManifest(metric: .heartRate, start: november.start, end: november.end, ids: health.map(\.id))))
        try await database.apply(batch(5, summaries: [phoneSummary(health)]))
        #expect(try await database.verification().differences.isEmpty)
        #expect(try await ids(in: database) == Set(health.map(\.id)))
    }

    /// The repair of a month the Mac holds more of: the resend, a manifest of what Health has, a fresh summary.
    private func repair(_ database: HealthDatabase, health: [HealthSample], from sequence: UInt64, in period: DateInterval = november) async throws {
        try await database.apply(batch(sequence, upserts: health))
        try await database.apply(batch(sequence + 1, manifest: PeriodManifest(metric: .heartRate, start: period.start, end: period.end,
                                                                            ids: health.map(\.id))))
        try await database.apply(batch(sequence + 2, summaries: [phoneSummary(health, in: period)]))
    }

    /// When an iPhone is only partly restored from iCloud, repair adds anything the Mac lacks without deleting
    /// existing samples: the unrestored sample remains listed as an extra and is not re-requested for repair.
    @Test func aPartlyRestoredMonthKeepsTheMacsSampleAndListsIt() async throws {
        let restored = sample(at: day(2)), notYet = sample(at: day(3))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: [restored, notYet]))
        try await database.apply(batch(2, summaries: [phoneSummary([restored])]))
        #expect(try await database.verifyReport(macID: UUID()).differences.count == 1)
        try await repair(database, health: [restored], from: 3)
        #expect(try await ids(in: database) == [restored.id, notYet.id])
        #expect(try await database.summary(of: .heartRate, in: november) == phoneSummary([restored, notYet]), "the Mac's own counts both")
        let difference = try #require(try await database.verification().differences.first)
        #expect(difference.extras == 1 && !difference.givenUp)
        #expect((difference.phoneCount, difference.macCount) == (1, 2))
        let report = try await database.verifyReport(macID: UUID())
        #expect(report.differences.isEmpty, "a resend can't change it")
        #expect(report.notRepaired == 1, "never read as a match")
        #expect(report.unrepaired == [UTCMonth.year(UTCMonth.index(of: november.start))], "and its year is named")
        #expect(try await database.verification().verifiedKinds == 0)
        // The restore finishes: the iPhone sends the sample, Health's later word, and the next check matches.
        try await database.apply(batch(6, upserts: [notYet]))
        try await database.apply(batch(7, summaries: [phoneSummary([restored, notYet])]))
        #expect(try await database.verification().differences.isEmpty)
    }

    /// Confirming removal of an extra sample deletes it from samples, rollups, and Verify summaries,
    /// leaving a tombstone so older batches cannot restore it.
    @Test func aConfirmedRemovalHidesTheSampleEverywhere() async throws {
        let health = [sample(at: day(2)), sample(at: day(3))]
        let deletedInHealth = sample(at: day(5))
        let elsewhere = [sample(at: december.start), sample(.stepCount, at: day(5))]
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [deletedInHealth] + elsewhere))
        try await database.apply(batch(2, summaries: [phoneSummary(health)]))
        try await repair(database, health: health, from: 3)
        let fifth = DateInterval(start: day(5), duration: 86_400)
        #expect(try await database.rollups(of: .heartRate, by: .day, in: fifth, calendar: utc).first?.count == 1)

        #expect(try await database.removeShown(of: .heartRate, in: november, at: day(20)) == 1)
        #expect(try await ids(in: database) == Set(health.map(\.id)))
        #expect(try await database.sample(id: deletedInHealth.id) == nil)
        #expect(try await database.count(.heartRate) == 3, "December's sample stays")
        #expect(try await database.count(.stepCount) == 1, "another metric's sample stays")
        #expect(try await database.rollups(of: .heartRate, by: .day, in: fifth, calendar: utc).first?.count == 0)
        #expect(try await database.summary(of: .heartRate, in: november) == phoneSummary(health))
        let verification = try await database.verification()
        #expect(verification.differences.isEmpty && verification.verifiedKinds == 1, "worked out again: it matches now")
        #expect(verification.removed == [HealthDatabase.Removal(metric: .heartRate, period: november, count: 1, removed: day(20))])
        // The removal is a tombstone like any deletion: an older batch can't bring the sample back.
        try await database.apply(batch(1, upserts: [deletedInHealth]))
        #expect(try await ids(in: database) == Set(health.map(\.id)))
    }

    /// If a late batch adds another extra sample before removal is confirmed, nothing is removed
    /// and the updated set must be re-confirmed.
    @Test func removesNothingWhenTheSamplesChangedSinceTheyWereConfirmed() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3)), late = sample(at: day(4))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(2, upserts: health + [onlyMac]))
        try await repair(database, health: health, from: 3)
        let shown = try #require(try await database.extras(of: .heartRate, in: november))
        #expect(shown.ids == [onlyMac.id])
        // Held on the relay, and older than the manifest: stored, and not in Health.
        try await database.apply(batch(1, upserts: [late]))
        #expect(try await database.removeExtras(shown) == 0)
        #expect(try await ids(in: database) == Set((health + [onlyMac, late]).map(\.id)))
        #expect(try await database.verification().differences.first?.extras == 2)
        #expect(try await database.removeShown(of: .heartRate, in: november) == 2)
    }

    /// If a newer matching summary verifies the month while a removal confirmation is open,
    /// confirming the stale dialog must remove nothing even though an older manifest still omits the sample.
    @Test func aNewerMatchingSummaryCancelsAnOpenRemoval() async throws {
        let health = [sample(at: day(2))], restoredSince = sample(at: day(3))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [restoredSince]))
        try await repair(database, health: health, from: 2)
        let shown = try #require(try await database.extras(of: .heartRate, in: november))
        #expect(shown.ids == [restoredSince.id])
        try await database.apply(batch(5, summaries: [phoneSummary(health + [restoredSince])]))
        #expect(try await database.verification().differences.isEmpty, "verified")
        #expect(try await database.extras(of: .heartRate, in: november) == nil, "nothing left to offer")
        #expect(try await database.removeExtras(shown) == 0)
        #expect(try await ids(in: database) == Set((health + [restoredSince]).map(\.id)))
        #expect(try await database.verification().verifiedKinds == 1)
    }

    /// Removal is tied to the exact sample IDs shown: if the originally shown extra is deleted and a late batch
    /// introduces a different extra under the same revision, confirming the stale list removes nothing.
    @Test func removesOnlyTheSamplesConfirmed() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3)), late = sample(at: day(4))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(2, upserts: health + [onlyMac]))
        try await repair(database, health: health, from: 3)
        let shown = try #require(try await database.extras(of: .heartRate, in: november))
        #expect(shown.ids == [onlyMac.id])
        try await database.apply(batch(6, deletions: [onlyMac.id]))
        // Held on the relay, and older than the manifest: stored, and not in Health.
        try await database.apply(batch(1, upserts: [late]))
        let now = try #require(try await database.extras(of: .heartRate, in: november))
        #expect(now.ids == [late.id] && now.revision == shown.revision, "the same check, another sample")
        #expect(try await database.removeExtras(shown) == 0)
        #expect(try await ids(in: database) == Set((health + [late]).map(\.id)))
    }

    /// The month stops being "Mac has more" while the samples offered stay the same: Health has a new sample the summary
    /// didn't count. Applying it doesn't work the result out again, so the removal does, and removes nothing.
    @Test func aRemovalChecksTheMonthAgainFirst() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3)), new = sample(at: day(4))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [onlyMac]))
        try await repair(database, health: health, from: 2)
        let shown = try #require(try await database.extras(of: .heartRate, in: november))
        try await database.apply(batch(5, upserts: [new]))
        #expect(try await database.removeExtras(shown) == 0)
        #expect(try await ids(in: database) == Set((health + [onlyMac, new]).map(\.id)))
    }

    /// Each confirmation is bound to its check revision: a newer check invalidates prior confirmations even if the extra IDs match.
    @Test func aNewerCheckAsksAgain() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [onlyMac]))
        try await repair(database, health: health, from: 2)
        let shown = try #require(try await database.extras(of: .heartRate, in: november))
        try await database.apply(batch(5, summaries: [phoneSummary(health)]))
        #expect(try await database.removeExtras(shown) == 0)
        let again = try #require(try await database.extras(of: .heartRate, in: november))
        #expect(again.ids == shown.ids && again.revision != shown.revision)
        #expect(try await database.removeExtras(again) == 1)
    }

    /// Undo puts the sample back exactly, as one Health doesn't have, with the version it had: an older batch still can't
    /// change it, and a newer one still does.
    @Test func undoPutsTheSampleBackExactly() async throws {
        let health = [sample(at: day(2))]
        var onlyMac = sample(.heartRate, 71.5, at: day(3))
        onlyMac.end = day(3).addingTimeInterval(1)
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(2, upserts: health + [onlyMac]))
        try await repair(database, health: health, from: 3)
        try await database.removeShown(of: .heartRate, in: november)
        #expect(try await database.restoreRemoved(of: .heartRate, in: november) == 1)
        #expect(try await database.sample(id: onlyMac.id) == onlyMac)
        let verification = try await database.verification()
        #expect(verification.removed.isEmpty)
        #expect(verification.differences.first?.extras == 1, "Mac has more, again")
        #expect(try await database.restoreRemoved(of: .heartRate, in: november) == 0, "nothing left to put back")
        var older = onlyMac, newer = onlyMac
        older.value = 1
        newer.value = 2
        try await database.apply(batch(1, upserts: [older]))
        #expect(try await database.sample(id: onlyMac.id) == onlyMac, "older than the version it kept")
        try await database.apply(batch(9, upserts: [newer]))
        #expect(try await database.sample(id: onlyMac.id) == newer)
    }

    /// Health has the sample after all (a restore from iCloud finished): the iPhone's newer upsert brings it back, and
    /// the archive no longer offers it.
    @Test func aNewerUpsertBringsBackARemovedSample() async throws {
        let health = [sample(at: day(2))], restoredLater = sample(at: day(3))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [restoredLater]))
        try await repair(database, health: health, from: 2)
        try await database.removeShown(of: .heartRate, in: november)
        try await database.apply(batch(5, upserts: [restoredLater]))
        #expect(try await ids(in: database) == Set((health + [restoredLater]).map(\.id)))
        #expect(try await database.verification().removed.isEmpty)
        #expect(try await database.restoreRemoved(of: .heartRate, in: november) == 0)
        #expect(try await database.count(.heartRate) == 2)
    }

    /// A deletion from Health overrides a restored sample even if it was created before Undo and arrives late;
    /// a deletion arriving while the sample is archived prevents restoring it.
    @Test func aLaterDeletionRemovesARestoredSample() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3))
        for deletionFirst in [false, true] {
            let database = try HealthDatabase.inMemory()
            try await database.apply(batch(1, upserts: health + [onlyMac]))
            try await repair(database, health: health, from: 2)
            // Removed and restored on the Mac at day 20, after the iPhone made the deletion (batch 5, day 1 of November).
            try await database.removeShown(of: .heartRate, in: november, at: day(20))
            if deletionFirst { try await database.apply(batch(5, deletions: [onlyMac.id])) }
            #expect(try await database.restoreRemoved(of: .heartRate, in: november) == (deletionFirst ? 0 : 1))
            if !deletionFirst { try await database.apply(batch(5, deletions: [onlyMac.id])) }
            #expect(try await ids(in: database) == Set(health.map(\.id)), deletionFirst ? "deleted while removed" : "deleted after")
            try await database.apply(batch(6, summaries: [phoneSummary(health)]))
            #expect(try await database.verification().differences.isEmpty)
        }
    }

    @Test func theArchiveIsEmptiedAfter30DaysOrOnRequest() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3)), alsoOnlyMac = sample(at: december.start)
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [onlyMac, alsoOnlyMac]))
        try await repair(database, health: health, from: 2)
        try await repair(database, health: [], from: 5, in: december)
        try await database.removeShown(of: .heartRate, in: november, at: day(1))
        try await database.removeShown(of: .heartRate, in: december, at: day(10))
        try await database.purgeRemoved(at: day(30))
        #expect(try await database.verification().removed.count == 2, "29 days on, both are kept")
        try await database.purgeRemoved(at: day(32))
        #expect(try await database.verification().removed.map(\.period) == [december])
        #expect(try await database.restoreRemoved(of: .heartRate, in: november) == 0, "gone for good")
        try await database.deleteRemoved(of: .heartRate, in: december)
        #expect(try await database.verification().removed.isEmpty)
        #expect(try await database.restoreRemoved(of: .heartRate, in: december) == 0)
        // The tombstones stay: an older batch can't bring them back.
        try await database.apply(batch(1, upserts: [onlyMac, alsoOnlyMac]))
        #expect(try await database.count(.heartRate) == 1)
    }

    /// Confirmed removals commit immediately alongside any pending inbox writes so a crash cannot undo them.
    @Test func aRemovalSurvivesACrash() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("health.sqlite")
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3))
        do {
            let database = try HealthDatabase(file: file)
            try await database.apply(batch(1, upserts: health + [onlyMac]))
            try await repair(database, health: health, from: 2)
            try await database.removeShown(of: .heartRate, in: november)
            try await database.apply(batch(9, upserts: [sample(at: day(9))]))
        }
        let reopened = try HealthDatabase(file: file)
        #expect(try await reopened.count(.heartRate) == 1, "removed; the batch applied after it, never committed, is gone")
        #expect(try await reopened.verification().removed.count == 1)
    }

    /// A manifest removes nothing: not an empty one, not one for another period or kind.
    @Test func aManifestRemovesNothing() async throws {
        let health = [sample(at: day(10)), sample(at: day(11))]
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health))
        try await database.apply(batch(2, manifest: PeriodManifest(metric: .heartRate, start: day(10), end: day(12), ids: [])))
        try await database.apply(batch(3, manifest: PeriodManifest(metric: .heartRate, start: december.start, end: december.end, ids: [])))
        try await database.apply(batch(4, manifest: PeriodManifest(metric: .stepCount, start: november.start, end: november.end, ids: [])))
        #expect(try await ids(in: database) == Set(health.map(\.id)))
    }

    /// Legacy batches that encode the period listing under the `manifest` key are decoded as informational
    /// listings and never delete samples automatically.
    @Test func aManifestUnderTheEarlierKeyRemovesNothing() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [onlyMac]))
        let listing = batch(2, manifest: PeriodManifest(metric: .heartRate, start: november.start, end: november.end, ids: health.map(\.id)))
        let earlier = String(decoding: try BatchCodec.encode(listing), as: UTF8.self)
            .replacingOccurrences(of: "\"listing\"", with: "\"manifest\"")
        try await database.apply(BatchCodec.decode(Data(earlier.utf8)))
        try await database.apply(batch(3, summaries: [phoneSummary(health)]))
        #expect(try await ids(in: database) == [health[0].id, onlyMac.id])
        #expect(try await database.verification().differences.first?.extras == 1)
    }

    /// A summary can arrive before its manifest across different transports: re-evaluating when the manifest arrives
    /// prevents repeated repair requests.
    @Test func aManifestAfterItsSummaryIsTakenIntoAccount() async throws {
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [onlyMac]))
        try await database.apply(batch(4, summaries: [phoneSummary(health)]))
        #expect(try await database.verifyReport(macID: UUID()).differences.count == 1)
        try await database.apply(batch(3, manifest: PeriodManifest(metric: .heartRate, start: november.start, end: november.end,
                                                                    ids: health.map(\.id))))
        #expect(try await database.verification().differences.first?.extras == 1)
        #expect(try await database.verifyReport(macID: UUID()).differences.isEmpty)
    }

    /// Only the newest manifest covering a sample counts, and a sample sent after it isn't one Health lacks.
    @Test func onlyTheNewestWordCounts() async throws {
        let health = [sample(at: day(2))], restored = sample(at: day(3)), sentLater = sample(at: day(4))
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health + [restored]))
        try await database.apply(batch(2, manifest: PeriodManifest(metric: .heartRate, start: november.start, end: november.end,
                                                                    ids: health.map(\.id))))
        try await database.apply(batch(3, manifest: PeriodManifest(metric: .heartRate, start: november.start, end: november.end,
                                                                    ids: (health + [restored]).map(\.id))))
        try await database.apply(batch(4, upserts: [sentLater]))
        try await database.apply(batch(5, summaries: [phoneSummary(health + [restored, sentLater])]))
        #expect(try await database.verification().differences.isEmpty)
        #expect(try await database.extras(of: .heartRate, in: november) == nil)
    }

    /// A manifest split across envelopes: each part speaks for its own range, so the Mac has more only once every part
    /// has come.
    @Test func aSplitManifestSpeaksPartByPart() async throws {
        let listed = (0..<6).map { sample(at: day(Double($0) + 2)) }
        let unlisted = [sample(at: day(2.5)), sample(at: day(6.5))]
        let manifests = PeriodManifest.split(.heartRate, period: november, samples: listed.map { ($0.id, milliseconds($0.start)) }, limit: 3)
        #expect(manifests.count == 2)
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: listed + unlisted))
        try await database.apply(batch(5, summaries: [phoneSummary(listed)]))
        try await database.apply(batch(3, manifest: manifests[1]))
        #expect(try await database.verification().differences.first?.extras == 0, "the first part's range isn't spoken for yet")
        try await database.apply(batch(2, manifest: manifests[0]))
        #expect(try await database.verification().differences.first?.extras == 2)
        #expect(try await ids(in: database) == Set((listed + unlisted).map(\.id)))
    }

    @Test func anOlderSummaryDoesNotReplaceANewerResult() async throws {
        let health = [sample(at: day(2))]
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: health))
        try await database.apply(batch(3, summaries: [phoneSummary(health)]))
        // An envelope from before, delivered late or again, that disagreed.
        try await database.apply(batch(2, summaries: [phoneSummary([])]))
        #expect(try await database.verification().differences.isEmpty)
    }

    @Test func stopsAskingAfterTwoRepairs() async throws {
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: [sample(at: day(2))]))
        let wrong = phoneSummary([sample(at: day(3))])
        for (sequence, asked) in [(2, true), (3, true), (4, false), (5, false)] {
            try await database.apply(batch(UInt64(sequence), summaries: [wrong]))
            let report = try await database.verifyReport(macID: UUID())
            #expect(report.differences.isEmpty == !asked, "check \(sequence - 1)")
            #expect(report.notRepaired == (asked ? 0 : 1), "given up on, and said so")
            #expect(try await database.verification().differences.count == 1, "still shown, as not repaired")
        }
        #expect(try await database.verification().differences.first?.givenUp == true)
    }

    /// The report names every batch applied in a stream: the Mac's word to the iPhone, batch by batch, that it arrived.
    @Test func reportsEachBatchAppliedInAStream() async throws {
        let database = try HealthDatabase.inMemory()
        #expect(try await database.verifyReport(macID: UUID()).received == [:])
        // Out of order, as a relay and the direct link together can deliver them, and one twice.
        for sequence in [2, 7, 4, 1, 3, 7] as [UInt64] { try await database.apply(batch(sequence, upserts: [sample(at: day(2))])) }
        let other = UUID()
        try await database.apply(ChangeBatch(streamID: other, sequence: 3, deviceID: "iphone", createdAt: day(5), upserts: [], deletions: []))
        let report = try await database.verifyReport(macID: UUID())
        #expect(report.received == [stream.uuidString: [1...4, 7...7], other.uuidString: [3...3]])
        // Sequence gaps stay unreceived: applying 1..4 and 7 must not mark 5 or 6 as received.
        #expect(report.hasReceived(7, of: stream) && !report.hasReceived(5, of: stream) && !report.hasReceived(6, of: stream))
    }

    /// Only the newest streams are listed: the one an iPhone writes now is always among them, and a report stays
    /// small however many times the iPhone has started over.
    @Test func reportsOnlyTheNewestStreams() async throws {
        let database = try HealthDatabase.inMemory()
        let streams = (1...6).map { _ in UUID() }
        for (index, id) in streams.enumerated() {
            try await database.apply(ChangeBatch(streamID: id, sequence: 1, deviceID: "iphone", createdAt: day(Double(index + 1)),
                                                 upserts: [], deletions: []))
        }
        let received = try #require(try await database.verifyReport(macID: UUID()).received)
        #expect(Set(received.keys) == Set(streams.suffix(4).map(\.uuidString)))
    }

    @Test func ignoresSummariesOfAKindItDoesNotKnow() async throws {
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, summaries: [phoneSummary([sample(HealthMetric(rawValue: "fromTheFuture"), at: day(2))],
                                                                    HealthMetric(rawValue: "fromTheFuture"))]))
        #expect(try await database.verification().checkedKinds == 0)
        #expect(try await database.verifyReport(macID: UUID()).checked.isEmpty, "nothing compared")
    }

    /// A check that arrives late, after a newer check of the same period, is still answered.
    @Test func listsEveryCheckComparedInAnyOrder() async throws {
        let database = try HealthDatabase.inMemory()
        let health = [sample(at: day(2))]
        try await database.apply(batch(1, upserts: health))
        try await database.apply(batch(5, summaries: [phoneSummary(health)]))
        try await database.apply(batch(3, summaries: [phoneSummary(health)]))
        #expect(try await database.verifyReport(macID: UUID()).checked[stream.uuidString].map(Set.init) == [3, 5])
    }

    /// An older upsert arriving after the manifest, from the relay while the manifest came over Wi-Fi, is stored, even
    /// across a restart, and listed as one Health doesn't have.
    @Test func anOlderUpsertAfterTheManifestIsStoredAndListed() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("health.sqlite")
        let listed = sample(at: day(2)), notInHealth = sample(at: day(3))
        do {
            let database = try HealthDatabase(file: file)
            try await database.apply(batch(2, manifest: PeriodManifest(metric: .heartRate, start: november.start, end: november.end,
                                                                        ids: [listed.id])))
            try await database.commit()
        }
        let database = try HealthDatabase(file: file)
        try await database.apply(batch(1, upserts: [listed, notInHealth]))
        try await database.apply(batch(3, summaries: [phoneSummary([listed])]))
        #expect(try await ids(in: database) == [listed.id, notInHealth.id])
        #expect(try await database.verification().differences.first?.extras == 1)
    }

    /// The 200-difference report cap is applied after filtering out given-up months so older repairable months are not hidden.
    @Test func theReportCapsWhatItAsksForAfterLeavingOutWhatItGaveUpOn() async throws {
        let months = (1...201).map { UTCMonth.interval(UTCMonth.index(of: november.start) - Int64($0)) }
        let database = try HealthDatabase.inMemory()
        try await database.apply(batch(1, upserts: months.map { sample(at: $0.start) }))
        let wrong = months.dropLast().map { phoneSummary([], in: $0) }
        for sequence in 2...4 { try await database.apply(batch(UInt64(sequence), summaries: wrong)) }
        try await database.apply(batch(5, summaries: [phoneSummary([], in: months[200])]))
        var report = try await database.verifyReport(macID: UUID())
        #expect(report.differences.map(\.start) == [months[200].start])
        #expect(report.notRepaired == 200)
        // And every month given up on is counted, beyond 200.
        for sequence in 6...8 { try await database.apply(batch(UInt64(sequence), summaries: [phoneSummary([], in: months[200])])) }
        report = try await database.verifyReport(macID: UUID())
        #expect(report.differences.isEmpty && report.notRepaired == 201)
    }

    @Test func upgradesAVersion7FileWithData() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("health.sqlite")
        let health = [sample(at: day(2))], onlyMac = sample(at: day(3))
        do {
            let database = try HealthDatabase(file: file)
            try await database.apply(batch(1, upserts: health + [onlyMac]))
            try await database.apply(batch(2, summaries: [phoneSummary(health)]))
            try await database.commit()
        }
        try downgrade(file, to: 7)
        let database = try HealthDatabase(file: file)
        #expect(database.upgradedFrom == 7)
        #expect(try await ids(in: database) == [health[0].id, onlyMac.id])
        #expect(try await database.verification().differences.count == 1, "what Verify found is kept")
        try await repair(database, health: health, from: 3)
        #expect(try await database.verification().differences.first?.extras == 1)
        try await database.removeShown(of: .heartRate, in: november)
        #expect(try await ids(in: database) == [health[0].id])
        #expect(try await database.verification().differences.isEmpty)
    }

    @Test func upgradesAVersion5File() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("health.sqlite")
        let kept = sample(at: day(2)), deleted = sample(at: day(3))
        do {
            let database = try HealthDatabase(file: file)
            try await database.apply(batch(1, upserts: [kept, deleted]))
            try await database.apply(batch(2, summaries: [phoneSummary([kept])]))
            try await database.commit()
        }
        try downgrade(file, to: 5)
        let database = try HealthDatabase(file: file)
        #expect(database.upgradedFrom == 5)
        #expect(try await ids(in: database) == [kept.id, deleted.id])
        #expect(try await database.verification().differences.count == 1, "what Verify found is kept")
        try await database.apply(batch(3, manifest: PeriodManifest(metric: .heartRate, start: november.start, end: november.end, ids: [kept.id])))
        #expect(try await ids(in: database) == [kept.id, deleted.id])
    }

    @Test func upgradesAVersion4File() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("health.sqlite")
        let kept = sample(at: day(2))
        do {
            let database = try HealthDatabase(file: file)
            try await database.apply(batch(1, upserts: [kept]))
            try await database.commit()
        }
        try downgrade(file, to: 4)
        let database = try HealthDatabase(file: file)
        #expect(database.upgradedFrom == 4)
        #expect(try await ids(in: database) == [kept.id])
        try await database.apply(batch(2, summaries: [phoneSummary([kept])]))
        #expect(try await database.verification().verifiedKinds == 1)
    }

    /// Whatever prefix the demo's source has: an earlier build's differs from this one's.
    @Test(arguments: [HealthSample.demoSource, "com.example.HealthPane.demo"])
    func theUpgradeToVersion7RemovesADemosSamplesOnly(source: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("health.sqlite")
        let real = sample(at: day(2))
        var demo = sample(at: day(3))
        demo.source = source
        do {
            let database = try HealthDatabase(file: file)
            try await database.apply(batch(1, upserts: [real]))
            try await database.commit()
        }
        // Construct a schema 6 database containing a demo sample to verify the migration to schema 7 strips it.
        try downgrade(file, to: 6)
        let old = try SQLiteConnection(path: file.path)
        try old.execute("""
            INSERT INTO names (name) VALUES ('\(source)');
            INSERT INTO samples SELECT metric, \(demo.start.timeIntervalSince1970), X'\(demo.id.uuidString.replacingOccurrences(of: "-", with: ""))',
                end, value, (SELECT id FROM names WHERE name = '\(source)'), details FROM samples;
            INSERT INTO versions SELECT X'\(demo.id.uuidString.replacingOccurrences(of: "-", with: ""))', batch, metric, \(demo.start.timeIntervalSince1970) FROM versions;
            """)
        #expect(try await ids(in: HealthDatabase(file: file)) == [real.id], "only the real sample is left")
        // The demo sample's removal is a tombstone: an older batch can't bring it back.
        let database = try HealthDatabase(file: file)
        try await database.apply(batch(0, upserts: [demo]))
        #expect(try await ids(in: database) == [real.id])
    }

    /// Takes a current file back to an older schema's tables, as that HealthPane left it.
    private func downgrade(_ file: URL, to version: Int) throws {
        let old = try SQLiteConnection(path: file.path)
        if version < 8 {
            try old.execute("""
                DROP TABLE removed_samples; ALTER TABLE verifications DROP COLUMN phone_checksum;
                ALTER TABLE verifications DROP COLUMN phone_fingerprint; ALTER TABLE verifications DROP COLUMN extras;
                """)
        }
        if version < 6 { try old.execute("DROP TABLE manifests; DROP TABLE manifest_ids; DROP TABLE checks;") }
        if version < 5 { try old.execute("DROP TABLE verifications;") }
        try old.execute("PRAGMA user_version = \(version);")
    }
}

/// The Mac's report says how many samples it holds of each kind, so the iPhone can show each category's share of what
/// is really on the Mac: its own count of what it read isn't always whole. A deleted sample isn't held.
@Test func theReportSaysHowManySamplesTheMacHoldsOfEachKind() async throws {
    let database = try HealthDatabase.inMemory()
    let gone = UUID()
    try await database.apply(batch(1, upserts: [sample(at: day(1)), sample(at: day(2)), sample(at: day(3), id: gone),
                                                sample(.stepCount, 500, at: day(1))]))
    try await database.apply(batch(2, deletions: [gone]))
    let report = try await database.verifyReport(macID: UUID())
    #expect(report.holds == ["heartRate": 2, "stepCount": 1])
    #expect(report.held[.heartRate] == 2)
    #expect(HealthCategory.shares(of: report.held).reduce(0) { $0 + $1.samples } == 3)
    // It travels in the report, and a report from a Mac that doesn't say still reads.
    let decoded = try JSONDecoder().decode(VerifyReport.self, from: JSONEncoder().encode(report))
    #expect(decoded.holds == report.holds)
    #expect(VerifyReport(macID: UUID(), createdAt: Date(), checked: [:], differences: [], notRepaired: 0).held.isEmpty)
}

/// The same counts for the Mac's own screens, by kind: only kinds with samples, and a deleted sample isn't counted.
@Test func sampleCountsAreByKindAndLeaveOutWhatWasDeleted() async throws {
    let database = try HealthDatabase.inMemory()
    #expect(try await database.sampleCounts().isEmpty)
    let gone = UUID()
    try await database.apply(batch(1, upserts: [sample(at: day(1)), sample(at: day(2)), sample(.stepCount, 500, at: day(1), id: gone)]))
    #expect(try await database.sampleCounts() == [.heartRate: 2, .stepCount: 1])
    try await database.apply(batch(2, deletions: [gone]))
    #expect(try await database.sampleCounts() == [.heartRate: 2])
}

/// And how many from each source, for the iPhone to list the sources with how much each one sent. A sample that
/// doesn't say its source isn't counted, nor is a deleted one.
@Test func theReportSaysHowManySamplesTheMacHoldsFromEachSource() async throws {
    let database = try HealthDatabase.inMemory()
    let gone = UUID()
    var fromScale = sample(.bodyMass, 70, at: day(2))
    fromScale.source = "scale"
    var unsourced = sample(at: day(4))
    unsourced.source = nil
    try await database.apply(batch(1, upserts: [sample(at: day(1)), sample(.stepCount, 500, at: day(1)), sample(at: day(3), id: gone),
                                                fromScale, unsourced]))
    try await database.apply(batch(2, deletions: [gone]))
    let report = try await database.verifyReport(macID: UUID())
    #expect(report.sources == ["watch": 2, "scale": 1])
    let decoded = try JSONDecoder().decode(VerifyReport.self, from: JSONEncoder().encode(report))
    #expect(decoded.sources == report.sources)
    #expect(VerifyReport(macID: UUID(), createdAt: Date(), checked: [:], differences: [], notRepaired: 0).sources == nil)
}
