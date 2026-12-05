import Foundation
import HealthPaneSecurity
import HealthPaneSync

extension MacModel {
    func configureRelay(address: String, setupToken: String) {
        guard !isDemo else {
            relayProblem = "The relay can't be set up while showing demo data."
            return
        }
        guard Self.location.isUsable else {
            relayProblem = "The relay can be set up once your Health data's folder is available."
            return
        }
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address), ["https", "http"].contains(url.scheme), url.host != nil else {
            relayProblem = "Enter the relay's full address, such as https://relay.example.com."
            return
        }
        // Over plain http the setup token and every device's token would cross the network unprotected.
        guard RelayToken.allows(url) else {
            relayProblem = "Use an https:// address. Plain http:// is only for a relay on this Mac or your local network."
            return
        }
        do {
            UserDefaults.standard.set(url.absoluteString, forKey: "relay.url")
            // A pending revocation is for the relay that has the token. Another relay would confirm it
            // without having revoked anything, so it's dropped, like the old relay's registrations.
            if relayURL != url { pendingRevocations = [] }
            // Nor is the position this Mac collected up to: it is the earlier relay's.
            try? RelayInbound.relayChanged(from: relayURL, to: url, cursorFile: Self.folder.appendingPathComponent("relay-cursor.json"))
            relayURL = url
            let token = setupToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { try Keychain.set(Data(token.utf8), for: "relay.setupToken") }
            if relayAccount?.url != url {
                relayAccount = nil
                forgetRelayHistory()
            }
            relayProblem = nil
            if pairing != nil { showPairingCode() }
            Task { await connectRelay() }
        } catch {
            relayProblem = "Couldn't save the setup token in the Keychain (\(error))."
        }
    }

    /// Stops using the relay. The relay keeps this Mac's registration until its operator removes it.
    func removeRelay() {
        guard !isDemo else { return }
        try? RelayInbound.relayChanged(from: relayURL, to: nil, cursorFile: Self.folder.appendingPathComponent("relay-cursor.json"))
        relayURL = nil
        UserDefaults.standard.removeObject(forKey: "relay.url")
        UserDefaults.standard.removeObject(forKey: "relay.phones")
        forgetRelayHistory()
        pendingRevocations = []
        try? Keychain.remove("relay.setupToken")
        try? Keychain.remove("relay.account")
        relayAccount = nil
        relayConnected = false
        relayProblem = nil
        relayPolling?.cancel()
        relayPolling = nil
        if pairing != nil { showPairingCode() }
    }

    /// An iPhone paired again after being removed is no longer to be revoked.
    func rememberRelayPhone(_ phoneID: UUID, tokenHash: String) {
        pendingRevocations.removeAll { $0 == phoneID }
        var phones = UserDefaults.standard.dictionary(forKey: "relay.phones") as? [String: String] ?? [:]
        phones[phoneID.uuidString] = tokenHash
        UserDefaults.standard.set(phones, forKey: "relay.phones")
    }

    func forgetRelayPhone(_ phoneID: UUID) {
        guard !isDemo, relayURL != nil else { return }
        var phones = UserDefaults.standard.dictionary(forKey: "relay.phones") as? [String: String] ?? [:]
        phones[phoneID.uuidString] = nil
        UserDefaults.standard.set(phones, forKey: "relay.phones")
        if !pendingRevocations.contains(phoneID) { pendingRevocations.append(phoneID) }
    }

    /// Asks the relay to revoke each removed iPhone's token, and forgets each one only once the relay
    /// confirms. The relay confirms even for a device it doesn't have, so asking again is harmless.
    /// Runs on removal, on every connect and on every pull, so a relay that was offline or still
    /// connecting gets the request as soon as it answers again.
    func revokeRemovedPhones() async throws {
        guard let relayAccount else { return }
        for phoneID in pendingRevocations {
            try await relayAccount.transport.removeDevice(phoneID)
            pendingRevocations.removeAll { $0 == phoneID }
        }
    }

    func connectRelay() async {
        guard let url = relayURL, let keyring, let identity else { return }
        do {
            if relayAccount == nil { relayAccount = try storedRelayAccount() }
            if relayAccount == nil {
                guard let setupToken = try Keychain.data(for: "relay.setupToken").map({ String(decoding: $0, as: UTF8.self) }) else {
                    relayProblem = "Enter the relay's setup token to connect."
                    return
                }
                let account = try await RelayAccount.signUp(url: url, setupToken: setupToken, datasetID: keyring.datasetID,
                                                            deviceID: identity.deviceID, role: .mac)
                try Keychain.set(JSONEncoder().encode(account), for: "relay.account")
                relayAccount = account
            }
            guard let relayAccount else { return }
            try await revokeRemovedPhones()
            let phones = UserDefaults.standard.dictionary(forKey: "relay.phones") as? [String: String] ?? [:]
            for (id, hash) in phones {
                guard let phoneID = UUID(uuidString: id) else { continue }
                try await relayAccount.transport.registerDevice(phoneID, role: .phone, tokenHash: hash)
            }
            relayConnected = true
            relayProblem = nil
            startRelayPolling()
        } catch RelayTransport.Failure.notAllowed {
            relayConnected = false
            // A token that worked before stops working when another device removes this Mac from the relay, which they
            // do once the iPhone forgets it.
            relayProblem = relayAccount == nil ? "The relay refused this Mac. Check the setup token."
                : "The relay no longer accepts this Mac. Your iPhone may have removed it: pair again to keep receiving."
        } catch {
            // Once per outage, not every minute while it lasts.
            if relayProblem == nil { diagnostics.write(.failure(error, in: "relay connect")) }
            relayConnected = false
            relayEmptyChecks += 1
            relayProblem = "Couldn't reach the relay (\(error.localizedDescription)). Trying again soon."
            // Keep trying, so a removed iPhone's pending revocation reaches the relay as soon as it is back.
            startRelayPolling()
        }
    }

    var missedHistory: Date? { UserDefaults.standard.object(forKey: "relay.missedHistory") as? Date }

    /// Called on every poll: a gap found within a day of the last request waits until the day is up
    /// (`VerifyReport.missedHistory(published:lastGap:now:)`).
    private func requestHistoryIfMissed() async {
        let lastGap = UserDefaults.standard.object(forKey: "relay.lastGap") as? Date
        let request = VerifyReport.missedHistory(published: missedHistory, lastGap: lastGap, now: Date())
        guard request != missedHistory else { return }
        UserDefaults.standard.set(request, forKey: "relay.missedHistory")
        await verified()
    }

    /// Another relay, or another dataset, starts clean: no gaps, no request, and no report left there yet.
    func forgetRelayHistory() {
        UserDefaults.standard.removeObject(forKey: "relay.lastGap")
        UserDefaults.standard.removeObject(forKey: "relay.missedHistory")
        reportOnRelay = nil
    }

    func storedRelayAccount() throws -> RelayAccount? {
        guard let url = relayURL, let keyring else { return nil }
        return try Keychain.data(for: "relay.account")
            .flatMap { try? JSONDecoder().decode(RelayAccount.self, from: $0) }
            .flatMap { $0.url == url && $0.datasetID == keyring.datasetID ? $0 : nil }
    }

    private func startRelayPolling() {
        guard relayPolling == nil else { return }
        relayPolling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if relayConnected { await pullFromRelay() } else { await connectRelay() }
                try? await Task.sleep(for: RelayPolling.wait(afterEmptyChecks: relayEmptyChecks))
            }
        }
    }

    /// Ignored while disconnected, since connecting has its own retry loop.
    func checkRelayNow() {
        guard !isDemo, relayConnected, relayPolling != nil else { return }
        relayEmptyChecks = 0
        relayPolling?.cancel()
        relayPolling = nil
        startRelayPolling()
    }

    func pullFromRelay() async {
        guard let relayAccount, let keyring, let envelopes else { return }
        do {
            let inbound = RelayInbound(relay: relayAccount.transport, folder: envelopes,
                                       cursorFile: Self.folder.appendingPathComponent("relay-cursor.json"))
            try await revokeRemovedPhones()
            let result = try await inbound.fetch(keyring: keyring)
            relayConnected = true
            relayProblem = nil
            // The relay no longer had history this Mac hadn't collected. The iPhone sends everything again only at
            // this Mac's signed word, in its report, never at the relay's.
            if result.resyncRequested { UserDefaults.standard.set(Date(), forKey: "relay.lastGap") }
            await requestHistoryIfMissed()
            relayEmptyChecks = result.stored > 0 ? 0 : relayEmptyChecks + 1
            if result.stored > 0 {
                batchLog.received(result.stored, bytes: nil, via: .relay)
                updateBurst { $0.arrived(result.stored, viaRelay: true) }
                lastReceived = Date()
                relayArrived = true
                await receive()
            }
            // Every poll, so a report the relay didn't take when it was made (it was out of reach) gets there once it
            // answers again. A failure here is the relay failing, which the next poll's fetch reports.
            try? await publishReport()
        } catch {
            if relayProblem == nil { diagnostics.write(.failure(error, in: "relay pull")) }
            relayConnected = false
            relayEmptyChecks += 1
            relayProblem = "Couldn't reach the relay (\(error.localizedDescription)). Trying again soon."
        }
    }
}
