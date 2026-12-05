import Foundation
import HealthPaneSecurity
import HealthPaneSync
import UIKit

extension PhoneModel {
    /// Months are whole UTC months, so the last 30 days are this month and last.
    func verify(_ period: ResendPeriod) {
        guard engine != nil else { return }
        askToNotify()
        Task { await performSync(live: true, verifying: period.interval(), trigger: .verify) }
    }

    /// The whole history whatever the last run covered, so a check of the last 30 days doesn't shrink it to this year.
    var verifiedYears: [(year: Int, matches: Bool?)] {
        guard let checked = verifyLedger.checkedYears, let first = checked.keys.min(), let last = checked.keys.max() else { return [] }
        let now = UTCMonth.year(UTCMonth.index(of: Date()))
        let oldest = oldestKnown.map { UTCMonth.year(UTCMonth.index(of: $0)) } ?? first
        return (min(first, oldest)...max(last, now)).map { ($0, checked[$0]) }
    }

    /// The earliest sample sent, or that the Mac holds: a check of everything starts there, so months only the Mac still
    /// has are compared too.
    var oldestKnown: Date? { [earliestSent, verifyLedger.macHoldsSince].compactMap { $0 }.min() }

    /// Months not repaired still differ, and checks the Mac never confirmed can't vouch for their months, so neither
    /// reads as a match.
    var verifyStatus: (title: String, detail: String?, matched: Bool?)? {
        if verifyLedger.waitsForAnswer { return ("Checking with your Mac", nil, nil) }
        guard let answer = verifyLedger.answer else { return nil }
        let when = answer.at.formatted(.relative(presentation: .named)).capitalizedFirst
        let covered = verifyLedger.covered.map {
            ", \($0.months.formatted()) \($0.months == 1 ? "month" : "months") across \($0.kinds.formatted()) \($0.kinds == 1 ? "kind" : "kinds")"
        } ?? ""
        if answer.isMatch { return ("Every month checked matches", when + covered, true) }
        let total = answer.differences + answer.notRepaired
        guard total > 0 else { return ("Some checks didn't reach your Mac", "Verify again", false) }
        let months = "\(total) \(total == 1 ? "month differs" : "months differ")"
        if answer.notRepaired == 0 { return (months, "\(when) · repairing", false) }
        if answer.differences == 0 { return (months, "Not repaired. Your Mac lists them in Settings › Storage.", false) }
        return (months, "\(answer.notRepaired) not repaired", false)
    }

    /// While `watching`, polls (`AnswerWait`), since a comparison of the whole history can take over a minute. Stop or
    /// leaving the foreground ends the wait, and unanswered checks stay in `verifyLedger` for the next sync.
    func answerChecks(_ engine: SyncEngine, watching: Bool) async {
        guard let route, let mac = pairedMac, verifyLedger.awaiting != nil else { return }
        guard watching else {
            _ = await askForAnswer(engine, over: route, of: mac)
            return
        }
        isComparing = true
        // The demo has no Mac to answer, so it doesn't wait long for one.
        let wait = Task {
            await AnswerWait.run(for: .seconds(Self.isDemo ? 10 : 180), every: .seconds(3), clock: ContinuousClock()) {
                await self.askForAnswer(engine, over: route, of: mac)
            }
        }
        comparing = wait
        defer {
            comparing = nil
            isComparing = false
        }
        // Cancelling the sync (iOS's time is up) cancels the wait too.
        _ = await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
    }

    /// Asks once. Returns whether nothing waits any more. Nothing of a report is taken in once the wait has been
    /// cancelled: the checks stay unanswered for the next sync.
    private func askForAnswer(_ engine: SyncEngine, over route: any SyncTransport, of mac: PairingInvitation) async -> Bool {
        guard verifyLedger.awaiting != nil else { return true }
        guard let sealed = try? await route.fetchReport(from: mac.macID), !Task.isCancelled,
              let report = macReport(sealed, from: mac) else { return false }
        let differences = verifyLedger.take(report)
        if !differences.isEmpty { await repair(differences, listed: report.differences.count, with: engine) }
        return verifyLedger.awaiting == nil
    }

    func leftFront() {
        guard let comparing else { return }
        comparisonDeferred = true
        comparing.cancel()
    }

    /// Opens a report, or `nil` unless it is sealed with one of this dataset's keys and signed by that device's key, the
    /// one scanned when pairing it: nothing else is its word.
    func macReport(_ sealed: Data, from mac: PairingInvitation) -> VerifyReport? {
        guard let (datasetID, keys) = try? datasetKeys() else { return nil }
        let keyring = Keyring(datasetID: datasetID, datasetKeys: keys, trustedProducers: [mac.macID: mac.macSigningKey])
        guard let report = try? VerifyReport(opening: sealed, keyring: keyring, macID: mac.macID) else { return nil }
        noteHolds(of: report, on: mac)
        noteKey(of: report, sealed: sealed)
        return report
    }

    /// A period counts as repaired only once its manifests are in the outbox: one cut short (the iPhone locked) stays
    /// for the next report.
    private func repair(_ differences: [VerifyReport.Difference], listed: Int, with engine: SyncEngine) async {
        var line = PhoneSync(kind: .repair, triggers: [.report], only: Set(differences.map(\.metric)), live: false,
                             continuedTask: false, startState: Self.appState)
        line.differences = listed
        var total: SyncEngine.VerifyResult?
        var repaired: [String] = []
        var failure: (any Error)?
        for difference in differences {
            // Stopped: the periods left stay owed, and the next report lists them again.
            guard !Task.isCancelled else { break }
            do {
                let result = try await engine.repair([(difference.metric, difference.period)])
                if let stream = result.stream { verifyLedger.sent(checks: result.checked, in: stream, repair: true) }
                verifyLedger.finished(difference, with: result)
                if result.manifests > 0 { repaired.append(PhoneSync.name(difference.metric, difference.period)) }
                if total == nil { total = result } else { total?.add(result) }
            } catch {
                failure = error
                break
            }
        }
        if let total {
            line.record(total)
            line.batchesSent = total.flush.sent
        }
        line.repaired = repaired
        let flushError = total?.flush.error
        let ending: PhoneSync.Outcome = failure != nil ? .failed : flushError == nil ? .done : .interrupted
        line.end(ending, error: failure ?? flushError, endState: Self.appState,
                 locked: !UIApplication.shared.isProtectedDataAvailable)
        diagnostics.write(DiagnosticsEntry(event: .sync, sync: line))
    }

    /// The scheduled refresh's share of Verify: one or two months of every kind, only while charging and not in Low
    /// Power Mode, and not while earlier checks still wait for the Mac's answer (unless a day has passed: a Mac
    /// from before Verify never answers). See `VerifyLedger.Rolling`.
    func verifyInBackground() async {
        guard isReady, history != .pending, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        guard [.charging, .full].contains(UIDevice.current.batteryState) else { return }
        if let awaiting = verifyLedger.awaiting, Date().timeIntervalSince(awaiting) < 86_400 { return }
        guard !Task.isCancelled else { return }
        let range = verifyLedger.rolling.next(now: Date(), earliest: oldestKnown)
        // Waited on without being bound to the refresh: when iOS's time for it is up, the refresh returns at once
        // and the check carries on, or stops, in its own background time (see `performSync`).
        let check = Task { await performSync(verifying: range, trigger: .rollingVerify) }
        await waitUntilDone(check)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).capitalized + dropFirst() }
}
