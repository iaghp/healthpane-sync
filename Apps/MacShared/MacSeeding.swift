import Foundation
import HealthPaneSecurity
import HealthPaneStore
import HealthPaneSync
#if canImport(CryptoKit)
import CryptoKit
#endif

extension MacModel {
    func serveSeed(_ bytes: Data) async -> WireMessage {
        // A Mac still copying has only part of the history, and a device copying from it would take that for all of it.
        guard let identity, let keyring, let database, let inbox, let roster, !needsHistory else { return .failed(EnvelopeIngress.refusal) }
        do {
            let request = try SeedRequest(encoded: bytes)
            guard request.isAllowed(by: roster, askedOf: identity.deviceID, datasetID: keyring.datasetID),
                  // Once each: anything on the network can record a request and send it again while it is still good.
                  answeredSeedRequests.isFirst(request)
            else { return .failed(EnvelopeIngress.refusal) }
            // The seed is cut after everything waiting here is applied, so it has all this Mac received before: after a
            // pass already running has ended and one more has gone through. If that fails, no seed: what is applied
            // later could land behind pages already sent, and the new device would take the copy for whole.
            if request.after == nil, try await inbox.receiveWhenFree().applied > 0 { scheduleDataChanged() }
            let page = try await database.seedPage(after: request.after)
            // Asked again, of the roster and keys as they are now: applying what was waiting, and making the page, let
            // a roster through that forgets the requester, with data sealed for those who remain. Nothing waits between
            // here and the sealing, so the page goes only to a device still listed, under the newest key.
            guard let roster = self.roster, let keyring = self.keyring,
                  request.isAllowed(by: roster, askedOf: identity.deviceID, datasetID: keyring.datasetID),
                  let datasetKey = keyring.datasetKeys.max(by: { $0.key < $1.key })?.value
            else { return .failed(EnvelopeIngress.refusal) }
            let sealer = EnvelopeSealer(datasetID: keyring.datasetID, key: datasetKey, signer: identity.signer)
            return .seedPage(try page.sealed(with: sealer, answering: request).encoded)
        } catch {
            return .failed(EnvelopeIngress.refusal)
        }
    }

    var needsHistory: Bool {
        guard let roster, let identity, seedProgress?.finished != true, !removedByPhone else { return false }
        return roster.devices.first { $0.id == identity.deviceID }?.copiesHistory == true
    }

    var copyingText: String? {
        if let seedProblem, needsHistory { return seedProblem }
        guard let progress = seedProgress else { return needsHistory ? "Waiting to copy your history from another of your devices" : nil }
        let name = roster?.devices.first { $0.id == progress.from }?.name ?? "another device"
        if progress.finished { return "Copied your history from \(name)" }
        return "Copying your history from \(name) · \(progress.share.formatted(.percent.precision(.fractionLength(0))))"
    }

    /// A copy that couldn't reach another device is tried again every minute while the history is still needed. The
    /// other device may have been asleep, and nothing arrives here when it wakes: with no new data from the iPhone,
    /// both Macs could be open and the copy stay stuck until this one was opened again.
    func copyHistoryIfNeeded() {
        guard needsHistory, seeding == nil, !isDemo else { return }
        let generation = seedGeneration
        seeding = Task {
            while generation == seedGeneration, !Task.isCancelled {
                await copyHistory(generation)
                guard generation == seedGeneration, needsHistory else { break }
                try? await Task.sleep(for: .seconds(60))
            }
            if generation == seedGeneration { seeding = nil }
        }
    }

    /// Bumps `seedGeneration` so any in-flight page from the previous membership cannot overwrite progress or mark seeding done.
    func stopCopying() {
        seedGeneration += 1
        seeding?.cancel()
        seeding = nil
        seedProgress = nil
        seedProblem = nil
        UserDefaults.standard.removeObject(forKey: "seed.next")
    }

    /// Each page and where the next starts are saved together, so stopping partway carries on from there.
    private func copyHistory(_ generation: Int) async {
        guard let roster, let identity, let keyring, let database else { return }
        // Collect from the relay from its floor on: what is below it, every earlier device had, and the seed brings it.
        if let relayAccount, let envelopes {
            try? await RelayInbound(relay: relayAccount.transport, folder: envelopes,
                                    cursorFile: Self.folder.appendingPathComponent("relay-cursor.json")).startAtFloor()
        }
        let peers = roster.devices.filter { $0.id != identity.deviceID && !roster.removed.contains($0.id) }
        // The one it was copying from first, so a copy carries on from the same device.
        let ordered = peers.filter { $0.id == seedProgress?.from } + peers.filter { $0.id != seedProgress?.from }
        for peer in ordered {
            guard let peerKey = try? P256.Signing.PublicKey(compressedRepresentation: peer.signingKey) else { continue }
            // Positions are the other device's, so a different device starts again from the beginning.
            var after = seedProgress?.from == peer.id ? UserDefaults.standard.string(forKey: "seed.next").flatMap(UUID.init) : nil
            var done = seedProgress?.from == peer.id ? seedProgress?.done ?? 0 : 0
            do {
                var pages = 0
                while !Task.isCancelled {
                    let request = try SeedRequest(asking: peer.id, datasetID: keyring.datasetID, after: after, signer: identity.signer)
                    guard case .seedPage(let bytes) = try await DirectClient(macID: peer.id).send(.seedRequest(request.encoded))
                    else { throw DirectLink.Failure.unexpectedReply }
                    // Only the answer to this request: a page recorded earlier, sent by something posing as the other
                    // device, could otherwise end the copy early or skip part of it.
                    let page = try SeedPage(opening: bytes, from: peer.id, peerKey: peerKey, keyring: keyring, answering: request)
                    try await database.apply(page)
                    try await database.commit()
                    // Stopped meanwhile (`stopCopying`): the page is harmless, its progress isn't.
                    guard generation == seedGeneration else { return }
                    done += page.count
                    after = page.next
                    UserDefaults.standard.set(after?.uuidString, forKey: "seed.next")
                    let total = max(done, page.total, seedProgress?.from == peer.id ? seedProgress?.total ?? 0 : 0)
                    seedProgress = VerifyReport.Seeding(from: peer.id, done: done, total: total, finished: after == nil)
                    seedProblem = nil
                    pages += 1
                    if after == nil || pages % 50 == 0 {
                        scheduleDataChanged()
                        await verified()
                    }
                    if after == nil { return }
                }
                return
            } catch {
                diagnostics.write(.failure(error, in: "seed"))
            }
        }
        guard generation == seedGeneration else { return }
        let names = peers.map(\.name).formatted(.list(type: .or))
        seedProblem = "Copying your history needs \(names.isEmpty ? "another of your devices" : names) on this Wi-Fi with HealthPane open."
    }
}
