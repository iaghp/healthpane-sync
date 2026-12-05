import Foundation
import HealthPaneSecurity
import HealthPaneStore
import HealthPaneSync

extension MacModel {
    func verified() async {
        guard let database, let keyring, let identity,
              let key = keyring.datasetKeys.max(by: { $0.key < $1.key })?.value else { return }
        do {
            try await database.purgeRemoved()
            verification = try await database.verification()
            var report = try await database.verifyReport(macID: identity.deviceID)
            report.missedHistory = missedHistory
            report.seeding = seedProgress
            verifyReport = try report.sealed(by: EnvelopeSealer(datasetID: keyring.datasetID, key: key, signer: identity.signer))
            latestReport = report
            if burst != nil { updateBurst { $0.differences = report.differences.count } }
            try await publishReport()
        } catch {
            diagnostics.write(.failure(error, in: "verify"))
        }
    }

    /// Leaves the latest report on the relay, unless the relay already has it. The report is the iPhone's only proof
    /// of what this Mac has received, so one the relay didn't take is left again on the next poll (`pullFromRelay`).
    func publishReport() async throws {
        guard let relay = relayAccount?.transport, let sealed = verifyReport, let report = latestReport else { return }
        // Unchanged but for its time: the relay already has what the iPhone needs.
        var unchanged = report
        unchanged.createdAt = reportOnRelay?.createdAt ?? report.createdAt
        guard unchanged != reportOnRelay else { return }
        try await relay.leaveReport(sealed)
        reportOnRelay = report
    }

    func extras(_ difference: HealthDatabase.Verification.Difference) async -> HealthDatabase.Extras? {
        guard let database else { return nil }
        do {
            if let extras = try await database.extras(of: difference.metric, in: difference.period) { return extras }
        } catch {
            diagnostics.write(.failure(error, in: "remove"))
        }
        await verified()
        return nil
    }

    /// Does nothing but refresh if the month changed since the confirmation opened.
    func removeExtras(_ extras: HealthDatabase.Extras) async {
        await change("remove") { try await $0.removeExtras(extras) }
    }

    func restore(_ removal: HealthDatabase.Removal) async {
        await change("restore") { try await $0.restoreRemoved(of: removal.metric, in: removal.period) }
    }

    func deleteForGood(_ removal: HealthDatabase.Removal) async {
        await change("delete removed") { try await $0.deleteRemoved(of: removal.metric, in: removal.period) }
    }

    private func change(_ step: String, _ work: (HealthDatabase) async throws -> Void) async {
        guard let database else { return }
        do {
            try await work(database)
        } catch {
            diagnostics.write(.failure(error, in: step))
        }
        await verified()
        await dataChanged()
    }
}
