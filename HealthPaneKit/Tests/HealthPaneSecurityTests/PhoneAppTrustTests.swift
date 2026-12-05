import Foundation
import HealthPaneSecurity
import Testing

/// What the iPhone app must never take on trust. These read its source, like `ReadOnlyHealthTests`, because the
/// app has no test target.
@Suite struct PhoneAppTrustTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// The iPhone app's Swift files, by name.
    private static func sources() throws -> [(name: String, text: String)] {
        let folder = root.appendingPathComponent("Apps/iPhone")
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }.sorted().map {
            ($0, try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8))
        }
    }

    /// A relay, whatever ends HTTPS in front of it, and anything holding a token for it can say what they like.
    /// Whether the Mac has the data, and whether it wants everything again, come only from the Mac's signed report
    /// (docs/relay.md): on a relay's word, data that never arrived would show as on the Mac, and the iPhone could be
    /// made to resend its whole history on every sync.
    @Test func neverActsOnWhatTheRelaySaysAboutTheMac() throws {
        let relaysWord = /\.status\(\)|resyncRequested|everythingCollected|\.acknowledged\b|clearResync|requestResync/
        let files = try Self.sources()
        #expect(!files.isEmpty)
        for (name, text) in files {
            for line in text.split(separator: "\n") where line.contains(relaysWord) {
                #expect(Bool(false), "acts on the relay's word in \(name): \(line)")
            }
        }
    }

    /// A `healthpane://pair/…` link can be opened from any external source (web page, message, Camera app). Because pairing
    /// grants the Mac the dataset key, `.onOpenURL` must require explicit user confirmation before pairing (docs/pairing.md).
    @Test func aLinkNeverPairsWithoutBeingConfirmed() throws {
        var handlers = 0
        for (name, text) in try Self.sources() {
            // What each `.onOpenURL { … }` does, up to its closing brace.
            for handler in text.components(separatedBy: ".onOpenURL").dropFirst() {
                handlers += 1
                let body = handler.prefix { $0 != "}" }
                #expect(!body.contains("pair("), "a link pairs without asking in \(name): \(body)")
            }
        }
        #expect(handlers == 1, "expected the one place that takes a pairing link")
    }

    /// Forgetting a device requires rotating the dataset key before anything further is sealed (docs/devices.md).
    /// Rotation runs in `settleDevices()` at the start of every sync, and aborts the sync if rotation fails.
    @Test func nothingIsSealedWhileAForgottenDeviceStillHoldsTheKey() throws {
        let model = try #require(try Self.sources().first { $0.name == "PhoneModel.swift" }?.text)
        #expect(model.components(separatedBy: "try rotateKey()").count == 2, "the key changes only in settleDevices()")
        #expect(model.components(separatedBy: "await sendRoster()").count == 2, "the roster is queued only in settleDevices()")
        let settle = try #require(model.components(separatedBy: "private func settleDevices()").last?
            .components(separatedBy: "\n    }\n").first)
        #expect(settle.contains("try rotateKey()") && settle.contains("return false"))
        // Every sync goes through performSync, which settles before it reads or seals anything.
        let sync = try #require(model.components(separatedBy: "func performSync(").last?.components(separatedBy: "func serialized(").first)
        let settled = try #require(sync.range(of: "guard await self.settleDevices() else { return }"))
        let reads = try #require(sync.range(of: "await self.syncOnce("))
        #expect(settled.lowerBound < reads.lowerBound)
    }

    /// A Mac serving the history waits on its inbox and database before it has a page, and a roster forgetting the
    /// requester can be applied meanwhile. So it asks the roster again after the page is made and before it is sealed.
    @Test func aSeedPageIsSealedOnlyForADeviceStillListed() throws {
        let seeding = try String(contentsOf: Self.root.appendingPathComponent("Apps/MacShared/MacSeeding.swift"), encoding: .utf8)
        let serve = try #require(seeding.components(separatedBy: "func serveSeed(").last?.components(separatedBy: "\n    }\n").first)
        let page = try #require(serve.range(of: "database.seedPage("))
        let sealed = try #require(serve.range(of: "page.sealed("))
        let asked = try #require(serve.range(of: "request.isAllowed(by: roster", options: .backwards))
        #expect(page.lowerBound < asked.lowerBound && asked.lowerBound < sealed.lowerBound)
    }

    /// The wait for a device to compare a Verify (`AnswerWait`, tested in the package) is tied into the app in three
    /// places: Stop cancels it, leaving the app cancels it, and its "comparing" state is cleared however it ends.
    @Test func theWaitForAVerifysAnswerStopsAndClearsItsState() throws {
        let sources = try Self.sources()
        let model = try #require(sources.first { $0.name == "PhoneModel.swift" }?.text)
        let stop = try #require(model.components(separatedBy: "func stopSync() {").last?.components(separatedBy: "\n    }\n").first)
        #expect(stop.contains("comparing?.cancel()"))
        let verify = try #require(sources.first { $0.name == "PhoneVerify.swift" }?.text)
        let answer = try #require(verify.components(separatedBy: "func answerChecks(").last?.components(separatedBy: "\n    }\n").first)
        let cleared = try #require(answer.range(of: "defer {\n            comparing = nil\n            isComparing = false"))
        let waited = try #require(answer.range(of: "await wait.value"))
        #expect(cleared.lowerBound < waited.lowerBound, "set to clear before anything is waited on")
        #expect(answer.contains("AnswerWait.run(for:"))
        let app = try #require(sources.first { $0.name == "HealthPanePhoneApp.swift" }?.text)
        #expect(app.contains("model.leftFront()"))
    }

    /// Starting over deletes the outbox, which may hold the only roster giving a device that was away the new key. The
    /// roster is saved as owed before the outbox goes, so an app stopped in between makes it again: otherwise that
    /// device would get batches sealed with a key it never received.
    @Test func theRosterIsOwedBeforeTheOutboxIsDeleted() throws {
        let model = try #require(try Self.sources().first { $0.name == "PhoneModel.swift" }?.text)
        let startOver = try #require(model.components(separatedBy: "private func startOver() throws {").last?
            .components(separatedBy: "\n    }\n").first)
        let owed = try #require(startOver.range(of: "updated.startedOver()\n        try store(updated)"))
        let deleted = try #require(startOver.range(of: "removeItem(at: url)"))
        #expect(owed.lowerBound < deleted.lowerBound)
    }

    /// The secret of a device's pairing code goes on sealing keys to it (docs/pairing.md, the delivery secret). The
    /// iPhone keeps it in the Keychain alone: saved before the device is listed, the device listed without it, the
    /// list of devices sealed with the Keychain's copy, and that copy removed when the device is forgotten.
    @Test func aDevicesDeliverySecretIsOnlyInTheKeychain() throws {
        let model = try #require(try Self.sources().first { $0.name == "PhoneModel.swift" }?.text)
        let adopt = try #require(model.components(separatedBy: "private func adopt(").last?.components(separatedBy: "\n    }\n").first)
        let saved = try #require(adopt.range(of: "Keychain.set(secret.rawRepresentation, for: Self.deliverySecretAccount(invitation.macID))"))
        let listed = try #require(adopt.range(of: "updated.add(invitation.withoutSecret, kemKey: kemKey, "))
        let stored = try #require(adopt.range(of: "try store(updated)"))
        #expect(saved.lowerBound < listed.lowerBound && listed.lowerBound < stored.lowerBound)
        #expect(!adopt.contains("updated.add(invitation)"), "the device is listed with its code's secret")

        let roster = try #require(model.components(separatedBy: "private func sendRoster() async {").last?
            .components(separatedBy: "\n    }\n").first)
        let made = try #require(roster.range(of: "secrets: secrets,"))
        // A list that can't be made, for want of a secret, must not use up a revision at every sync.
        let revision = try #require(roster.range(of: #"Keychain.set(Data(String(updated.rosterRevision).utf8), for: "roster.revision")"#))
        #expect(made.lowerBound < revision.lowerBound)
        #expect(roster.contains("catch PairingError.missingDeliverySecret(let id)"), "the user isn't told which device to pair again")

        let forget = try #require(model.components(separatedBy: "private func forgetNow(").last?.components(separatedBy: "\n    }\n").first)
        #expect(forget.contains("Keychain.remove(Self.deliverySecretAccount(deviceID))"))
    }

    /// Where a device's code names an ML-KEM key and this iPhone can use one, the key is asked for, taken only when
    /// it matches the code, handed to the request (which refuses to be made without it), kept with the device, and
    /// used for every key sent later. The Mac gives its key out only while it is showing a code.
    @Test func aDevicesMLKEMKeyIsUsedWheneverThereIsOne() throws {
        let model = try #require(try Self.sources().first { $0.name == "PhoneModel.swift" }?.text)
        let pair = try #require(model.components(separatedBy: "func pair(withCode code: String) {").last?
            .components(separatedBy: "private func adopt(").first)
        let asked = try #require(pair.range(of: "if let hash = invitation.kemKeyHash, KEMKey.isAvailable {"))
        let checked = try #require(pair.range(of: "if case .kemKey(let key) = $0 { KEMKey.hash(of: key) == hash } else { false }"))
        let requested = try #require(pair.range(of: "relayTokenHash: relayToken.map(RelayToken.hash), kemKey: kemKey)"))
        #expect(asked.lowerBound < checked.lowerBound && checked.lowerBound < requested.lowerBound)
        #expect(model.components(separatedBy: ".makeRequest(").count == 2, "expected the one place that makes a pairing request")
        #expect(pair.contains("self.adopt(invitation, relayToken: relayToken, kemKey: kemKey)"))
        #expect(model.contains("kemKeys: Dictionary(uniqueKeysWithValues: updated.devices.compactMap"))

        let mac = try String(contentsOf: Self.root.appendingPathComponent("Apps/MacShared/MacModel.swift"), encoding: .utf8)
        #expect(mac.contains("guard let key = pairing?.kemPublicKey() else { return .failed("), "the Mac gives out its key without a code showing")
        // A button that offers a code is offered on the terms the code is shown on.
        #expect(mac.contains("var canPair: Bool { !isDemo && identity != nil && Self.location.isUsable && (kemKey != nil || !KEMKey.isAvailable) }"))
        // A code under a listed device's ID with another key isn't answered, and that is settled before anything is sent.
        let refused = try #require(pair.range(of: "guard !devices.holdsAnotherKey(for: invitation) else {"))
        #expect(refused.lowerBound < asked.lowerBound)
        #expect(mac.contains("agreementKey: identity.agreementKey, kemKey: kemKey, endpoints: endpoints"), "the Mac's code doesn't name its key")
        #expect(mac.contains("agreementKey: identity.agreementKey, kemKey: kemKey)"), "the Mac opens later keys without its key")
        let show = try #require(mac.components(separatedBy: "func showPairingCode() {").last?.components(separatedBy: "\n    }\n").first)
        let guarded = try #require(show.range(of: "guard kemKey != nil || !KEMKey.isAvailable else { return }"))
        let shown = try #require(show.range(of: "PairingSession("))
        #expect(guarded.lowerBound < shown.lowerBound, "a Mac that can use ML-KEM shows a code without its key")
    }

    /// A pairing code holds that secret, so the Mac apps never leave one in a file. Debug builds write it for a test
    /// script only when asked, and remove it at launch, with each new code, when the code is put away and once paired.
    @Test func aPairingCodeIsNeverLeftInAFile() throws {
        let model = try String(contentsOf: Self.root.appendingPathComponent("Apps/MacShared/MacModel.swift"), encoding: .utf8)
        let writes = model.components(separatedBy: "invitation.link.write(")
        #expect(writes.count == 2, "expected the one place that writes a pairing link")
        let before = try #require(writes.first)
        let asked = try #require(before.range(of: #"if ProcessInfo.processInfo.arguments.contains("-writePairingLink") {"#, options: .backwards))
        #expect(!before[asked.upperBound...].contains("}"), "the link is written without being asked for")
        let debugOnly = try #require(before.range(of: "#if DEBUG", options: .backwards))
        #expect(!before[debugOnly.upperBound...].contains("#endif"), "the link is written outside Debug builds")

        func body(of function: String) throws -> String {
            try #require(model.components(separatedBy: function).last?.components(separatedBy: "\n    }\n").first)
        }
        #expect(model.contains("removePairingLinkFile()\n        if !isPaired || forcePairingCode { showPairingCode() }"), "not removed at launch")
        #expect(try body(of: "func showPairingCode() {").contains("removePairingLinkFile()"))
        #expect(try body(of: "func cancelPairing() {").contains("removePairingLinkFile()"))
        #expect(try body(of: "private func accept(pairRequest bytes: Data) async -> WireMessage {").contains("removePairingLinkFile()"))
    }
}

/// A relay sees a device's token on every request, so an iPhone keeps one token per relay: pairing with a Mac that
/// names another relay never hands that relay the first one's token, and saving the new token leaves the old alone.
@Test func eachRelayHasItsOwnTokenInTheKeychain() throws {
    let first = try #require(URL(string: "https://relay.example.com")), second = try #require(URL(string: "https://other.example.net"))
    #expect(RelayToken.keychainAccount(for: first) != RelayToken.keychainAccount(for: second))
    #expect(RelayToken.keychainAccount(for: first) == RelayToken.keychainAccount(for: try #require(URL(string: "https://relay.example.com"))))
    // Keep the legacy "relay.token" account distinct from per-relay accounts.
    #expect(RelayToken.keychainAccount(for: first) != "relay.token")
}
