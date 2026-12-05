import CryptoKit
import Foundation
import HealthPaneSecurity
import HealthPaneStore
import HealthPaneSync
import Observation

@MainActor @Observable
final class MacModel {
    static let isDemo = ProcessInfo.processInfo.arguments.contains("-demoHealthData")
    var isDemo: Bool { Self.isDemo }

    /// Where views keep their preferences, such as the chosen range. With demo data, a throwaway store,
    /// so trying the demo never changes the real app's settings.
    static let viewDefaults: UserDefaults = {
        guard isDemo, let demo = UserDefaults(suiteName: "\(Keychain.service).demo") else { return .standard }
        demo.removePersistentDomain(forName: "\(Keychain.service).demo")
        return demo
    }()

    private(set) var keyring: Keyring?
    var roster: Roster? = isDemo ? nil : (try? Data(contentsOf: MacModel.folder.appendingPathComponent("roster.json")))
        .flatMap { try? JSONDecoder().decode(Roster.self, from: $0) }
    private(set) var pairing: PairingSession?
    private(set) var changes = 0
    private(set) var metricsWithData: [HealthMetric]?
    var lastReceived = isDemo ? Date.now.addingTimeInterval(-180) : UserDefaults.standard.object(forKey: "lastReceived") as? Date {
        didSet { if !Self.isDemo { UserDefaults.standard.set(lastReceived, forKey: "lastReceived") } }
    }
    private(set) var listening = false
    private(set) var quarantined = 0
    private(set) var held = 0
    private(set) var problem: String?
    private(set) var deviceProblem: String?

    /// Kept here rather than read from UserDefaults each time, so views update when it changes.
    var relayURL: URL? = isDemo ? nil : UserDefaults.standard.string(forKey: "relay.url").flatMap(URL.init(string:))
        .flatMap { RelayToken.allows($0) ? $0 : nil }
    var relayAccount: RelayAccount?
    var relayConnected = false
    var relayProblem: String?
    var relayPolling: Task<Void, Never>?
    /// Checks of the relay in a row that found nothing, or failed: the wait before the next grows with it (`RelayPolling`).
    var relayEmptyChecks = 0
    /// Removed iPhones whose relay token the relay hasn't confirmed revoking yet. Kept across launches
    /// and retried until it does. See `revokeRemovedPhones()`.
    var pendingRevocations: [UUID] = isDemo ? [] : (UserDefaults.standard.stringArray(forKey: "relay.revocations") ?? [])
        .compactMap(UUID.init(uuidString:)) {
        didSet { if !Self.isDemo { UserDefaults.standard.set(pendingRevocations.map(\.uuidString), forKey: "relay.revocations") } }
    }

    var wakePathsOff: Set<WakePath> = isDemo ? [] : Set((UserDefaults.standard.stringArray(forKey: "wake.off") ?? [])
        .compactMap(WakePath.init(rawValue:))) {
        didSet { if !Self.isDemo { UserDefaults.standard.set(wakePathsOff.map(\.rawValue), forKey: "wake.off") } }
    }
    /// How each path's last attempt went. Kept across launches, so quitting and reopening the app can't wake
    /// the iPhone more often than `WakeAttempt.minimumInterval` allows.
    var wakeAttempts: [WakePath: WakeAttempt] = isDemo ? [:] : UserDefaults.standard.data(forKey: "wake.attempts")
        .flatMap { try? JSONDecoder().decode([WakePath: WakeAttempt].self, from: $0) } ?? [:] {
        didSet { if !Self.isDemo { UserDefaults.standard.set(try? JSONEncoder().encode(wakeAttempts), forKey: "wake.attempts") } }
    }
    var wakesInFlight: Set<WakePath> = []

    let batchLog = isDemo ? DemoState.batchLog() : BatchLog()
    /// A demo run keeps its log apart, so it never mixes with the real one, and so does a run whose data folder can't
    /// be used, which must write nothing where it should be.
    let diagnostics = DiagnosticsLog(file: isDemo || !location.isUsable
        ? FileManager.default.temporaryDirectory.appendingPathComponent("\(Keychain.service)-demo-diagnostics.jsonl")
        : folder.appendingPathComponent("diagnostics.jsonl"))
    var burst: MacReceive?
    var burstWrite: Task<Void, Never>?

    var verification: HealthDatabase.Verification?
    var verifyReport: Data?
    /// Saved as it goes, so a copy of the history that stops carries on.
    var seedProgress: VerifyReport.Seeding? = isDemo ? nil : UserDefaults.standard.data(forKey: "seed.progress")
        .flatMap { try? JSONDecoder().decode(VerifyReport.Seeding.self, from: $0) } {
        didSet { if !Self.isDemo { UserDefaults.standard.set(try? JSONEncoder().encode(seedProgress), forKey: "seed.progress") } }
    }
    var seedProblem: String?
    var seeding: Task<Void, Never>?
    /// Goes up each time a copy is stopped, so one still in flight knows it is no longer the current one.
    var seedGeneration = 0
    var answeredSeedRequests = SeedRequestLog()
    var latestReport: VerifyReport?
    /// What the relay was last given, so an unchanged report isn't sent again. `nil` for a relay not given one yet.
    var reportOnRelay: VerifyReport?
    /// Envelopes came from the relay and aren't in a report yet. The report is the iPhone's only proof that they
    /// reached this Mac, so the receive that applies them makes a new one.
    var relayArrived = false

    let identity: DeviceIdentity?
    /// This Mac's ML-KEM key, which keys sent to it are sealed with too. `nil` on a system without ML-KEM (before
    /// macOS 26): its pairing code then says so by carrying no hash of one.
    private(set) var kemKey: KEMKey?
    private var server: DirectServer?
    private var ingress: EnvelopeIngress?
    /// Opening the files at launch, which can take a while when the database upgrades. Replacing the dataset
    /// waits for it, so it never moves files that are still opening or has its fresh store overwritten.
    private var opening: Task<Void, Never>?
    private(set) var database: HealthDatabase?
    var inbox: Inbox?
    private(set) var envelopes: EnvelopeFolder?

    private let demoData: @Sendable (HealthDatabase) async throws -> Void

    private let nameSuffix: String
    /// The port this app asks for, so an address stays good across restarts (docs/direct-link.md).
    let addressPort: UInt16

    /// Each Mac app has its own port, so two on one Mac don't contend for one or take each other's direct address.
    init(nameSuffix: String = "", addressPort: UInt16 = DirectAddress.defaultPort,
         demoData: @escaping @Sendable (HealthDatabase) async throws -> Void) {
        self.nameSuffix = nameSuffix
        self.addressPort = addressPort
        self.demoData = demoData
        if Self.isDemo {
            identity = nil
            diagnostics.write(DiagnosticsEntry(event: .launch, launch: .init()))
            startDemo()
            return
        }
        identity = try? DeviceIdentity.loadOrCreate()
        writeBurstOnQuit()
        guard let identity else {
            problem = "HealthPane couldn't open its keys in the Keychain."
            return
        }
        do {
            keyring = try Keychain.data(for: "keyring").map { try Keyring(encoded: $0) }
        } catch {
            problem = "HealthPane couldn't open its keys in the Keychain (\(error))."
        }
        do {
            kemKey = try KEMKey.loadOrCreate()
        } catch {
            // Said, not swallowed: without the key this Mac's codes offer no ML-KEM, and keys already sealed with it
            // can't be opened.
            problem = "HealthPane couldn't open its ML-KEM key in the Keychain (\(error))."
        }
        // The data is on a disk that isn't connected. Nothing listens or opens: an empty database in its place would
        // tell the iPhone this Mac holds nothing. The iPhone keeps what it would send until the disk is back.
        guard Self.location.isUsable else {
            problem = Self.location.problem
            return
        }
        // Not over a Keychain failure above, which stops pairing and is the one to act on first.
        if problem == nil, let moveProblem = Self.location.problem { problem = moveProblem }
        startServer(macID: identity.deviceID)
        wakePhoneWhenActivated()
        #if DEBUG
        // Lets an automated test point the Mac at a local relay without typing in settings.
        if let address = UserDefaults.standard.string(forKey: "relayURL"),
           let token = UserDefaults.standard.string(forKey: "relaySetupToken") {
            configureRelay(address: address, setupToken: token)
        }
        // Lets an automated test get a fresh pairing link from a Mac that is already paired.
        let forcePairingCode = ProcessInfo.processInfo.arguments.contains("-showPairingCode")
        #else
        let forcePairingCode = false
        #endif
        removePairingLinkFile()
        if !isPaired || forcePairingCode { showPairingCode() }
        let started = Date()
        let opening = Task {
            do {
                try await openFiles(signer: identity.signer)
            } catch {
                diagnostics.write(.failure(error, in: "open"))
                problem = "HealthPane couldn't open its files (\(error))."
            }
        }
        self.opening = opening
        Task {
            await opening.value
            diagnostics.write(DiagnosticsEntry(event: .launch, launch: .init(
                upgradedFrom: database?.upgradedFrom, openSeconds: (Date().timeIntervalSince(started) * 1000).rounded() / 1000,
                databaseBytes: databaseBytes())))
            await dataChanged()
            await receive()
            await connectRelay()
            // After the relay connects, so the report reaches it too.
            await verified()
            copyHistoryIfNeeded()
        }
    }

    /// Where the data folder is this run (DataLocation.swift). Unusable until `settleLocation()` has run, which the
    /// app does before it makes the model, so nothing can open a folder before it is settled.
    private(set) static var location = DataLocation(folder: defaultFolder, isDefault: true, isUsable: false, problem: nil)
    static var folder: URL { location.folder }

    static var hasMoveWaiting: Bool { !isDemo && UserDefaults.standard.data(forKey: DataLocation.Key.moveTo) != nil }

    /// Runs at most once per process; concurrent callers await the same detached task so closing and
    /// reopening the window cannot start a duplicate move or trigger recovery against an active copy.
    static func settleLocation() async {
        guard !isDemo else {
            location = DataLocation(folder: defaultFolder, isDefault: true, isUsable: true, problem: nil)
            return
        }
        let name = Keychain.service
        let settling = settling ?? Task.detached(priority: .userInitiated) {
            DataLocation.settle(name: name, defaultParent: .applicationSupportDirectory, defaults: .standard)
        }
        Self.settling = settling
        location = await settling.value
    }

    private static var settling: Task<DataLocation, Never>?
    /// Default data folder in Application Support, named after `Keychain.service` so each Mac app gets
    /// its own directory whether sandboxed or not; custom parent folders use the same subdirectory name.
    static let defaultFolder = URL.applicationSupportDirectory.appendingPathComponent(Keychain.service)

    private static let datasetFiles = ["health.sqlite", "health.sqlite-wal", "health.sqlite-shm", "envelopes", "inbox",
                                       "relay-cursor.json", "roster.json"]

    /// Database opening runs off the main actor so schema upgrades on large datasets keep the window
    /// responsive; views stay in a loading state and incoming iPhone batches receive a retryable refusal.
    private func openFiles(signer: any EnvelopeSigner) async throws {
        let folder = Self.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let envelopes = try EnvelopeFolder(directory: folder.appendingPathComponent("envelopes"))
        let databaseFile = folder.appendingPathComponent("health.sqlite")
        if !FileManager.default.fileExists(atPath: databaseFile.path) {
            // A new database starts empty, so the inbox reads every stored envelope again. Applied envelopes
            // are deleted, though, so only unapplied ones are left: the rest needs the iPhone to send everything again.
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("inbox/cursor.json"))
        }
        let database = try await Task.detached(priority: .userInitiated) { try HealthDatabase(file: databaseFile) }.value
        // Before pairing there is no dataset yet; the inbox gets the real keyring once paired.
        let inbox = try Inbox(
            transport: envelopes,
            keyring: keyring ?? Keyring(datasetID: UUID(), datasetKeys: [], trustedProducers: [:]),
            store: database,
            directory: folder.appendingPathComponent("inbox"),
            onRoster: { [weak self] roster in try await self?.apply(roster) }
        )
        // Before anything arrives, so a new envelope is never numbered at or below what the inbox already took.
        try await inbox.alignTransport()
        self.inbox = inbox
        ingress = EnvelopeIngress(folder: envelopes, mac: signer)
        self.envelopes = envelopes
        self.database = database
    }

    /// Only after every earlier iPhone was removed (`PairingSession.accept`). The old dataset's files move to a dated
    /// folder beside this one, never deleted.
    private func startNewDataset(signer: any EnvelopeSigner) async throws {
        await opening?.value
        relayPolling?.cancel()
        relayPolling = nil
        // Removed iPhones still to be revoked belong to the old dataset's account: one last try with it.
        if let oldAccount = relayAccount, !pendingRevocations.isEmpty {
            let removed = pendingRevocations
            Task { for phone in removed { try? await oldAccount.transport.removeDevice(phone) } }
        }
        relayAccount = nil
        relayConnected = false
        pendingRevocations = []
        roster = nil
        lastReceived = nil
        stopCopying()
        UserDefaults.standard.removeObject(forKey: "relay.phones")
        forgetRelayHistory()
        database = nil
        inbox = nil
        envelopes = nil
        ingress = nil
        let archive = DiskUsage.previousFolder(for: Self.folder)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        for name in Self.datasetFiles {
            let file = Self.folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            try FileManager.default.moveItem(at: file, to: archive.appendingPathComponent(name))
        }
        try await openFiles(signer: signer)
    }

    var isPaired: Bool { keyring?.trustedProducers.isEmpty == false }

    private(set) var directHost = UserDefaults.standard.string(forKey: "direct.host")
    /// The port an address can use while the server holds it. `nil` before it listens, or when something else has
    /// the port: the Mac is then found on the local network only.
    private(set) var directPort: UInt16?
    var directProblem: String?

    var directAddress: DirectAddress? {
        guard let directHost, let directPort else { return nil }
        return DirectAddress(host: directHost, port: directPort)
    }

    private func listens(_ ready: Bool, on port: UInt16?) {
        listening = ready
        guard port != directPort else { return }
        directPort = port
        // A code on screen was made before the port was known: show one that has the address.
        if pairing != nil, directHost != nil { showPairingCode() }
    }

    func setDirectHost(_ text: String) {
        guard !isDemo else { return }
        let host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty, DirectAddress(host: host) == nil {
            directProblem = "Enter this Mac's name or IP address only, such as my-mac.example.ts.net: no https://, port or spaces."
            return
        }
        directProblem = nil
        directHost = host.isEmpty ? nil : host
        UserDefaults.standard.set(directHost, forKey: "direct.host")
        if pairing != nil { showPairingCode() }
    }

    /// On the same terms as `showPairingCode()`, so a button that offers a code is never one that shows none.
    var canPair: Bool { !isDemo && identity != nil && Self.location.isUsable && (kemKey != nil || !KEMKey.isAvailable) }

    func showPairingCode() {
        // Pairing needs the data folder: there is nowhere to keep what the iPhone sends.
        guard let identity, Self.location.isUsable else { return }
        // A Mac that can use ML-KEM never shows a code without its key: an iPhone would pair with one layer fewer and
        // nothing would say so. The Keychain's failure is already shown.
        guard kemKey != nil || !KEMKey.isAvailable else { return }
        // The Mac's ID is its Bonjour name. Its address, if it has one, is where else the iPhone finds it, and the
        // relay, if set, is where the iPhone goes when it can't.
        let endpoints = [identity.deviceID.uuidString] + [directAddress?.endpoint, relayURL?.absoluteString].compactMap { $0 }
        let session: PairingSession
        do {
            session = try PairingSession(signer: identity.signer, agreementKey: identity.agreementKey, kemKey: kemKey, endpoints: endpoints,
                                         name: (Host.current().localizedName ?? "Mac") + nameSuffix)
        } catch {
            problem = "HealthPane couldn't sign a pairing code (\(error))."
            return
        }
        pairing = session
        removePairingLinkFile()
        #if DEBUG
        // Lets an automated test pair the simulator without reading the screen, when launched with `-writePairingLink`.
        // On a first launch the code is shown before the data folder is made, so it is made here.
        if ProcessInfo.processInfo.arguments.contains("-writePairingLink") {
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try? session.invitation.link.write(to: Self.pairingLinkFile, atomically: true, encoding: .utf8)
        }
        #endif
    }

    func cancelPairing() {
        pairing = nil
        removePairingLinkFile()
    }

    private static var pairingLinkFile: URL { folder.appendingPathComponent("pairing-link.txt") }

    /// The code's secret goes on sealing keys to this Mac after pairing, so a code is never left in a file. One is
    /// written only when launched with `-writePairingLink`; it is removed at launch, when another code is shown, when the code
    /// is put away, and once an iPhone has paired with it.
    private func removePairingLinkFile() {
        try? FileManager.default.removeItem(at: Self.pairingLinkFile)
    }

    private func startServer(macID: UUID) {
        do {
            let server = try DirectServer(macID: macID, port: addressPort) { [weak self] message in
                await self?.handle(message) ?? .failed("HealthPane is closing")
            }
            server.start { [weak self] state, port in
                var ready = false
                if case .ready = state { ready = true }
                Task { @MainActor in self?.listens(ready, on: ready ? port : nil) }
            }
            self.server = server
        } catch {
            problem = "HealthPane can't listen on the local network (\(error))."
        }
    }

    private func handle(_ message: WireMessage) async -> WireMessage {
        switch message {
        case .pairRequest(let bytes):
            return await accept(pairRequest: bytes)
        case .kemKeyRequest:
            // Only while a code is showing, as for a pairing request: otherwise anything on the network could ask
            // this Mac for a key that tells it apart from every other.
            guard let key = pairing?.kemPublicKey() else { return .failed("This Mac isn't showing a pairing code") }
            return .kemKey(key)
        case .reportRequest(let bytes):
            // Only for an iPhone paired with this Mac: the report is sealed, but its header names the dataset, and
            // making it costs work. Anything else gets the refusal an envelope from a stranger gets.
            guard let keyring, let identity, let request = try? ReportRequest(encoded: bytes),
                  request.isValid(askedOf: identity.deviceID, trusted: keyring.trustedProducers)
            else { return .failed(EnvelopeIngress.refusal) }
            if receiveScheduled || reportStale {
                await receive()
                if reportStale {
                    reportStale = false
                    await verified()
                }
            }
            return .report(verifyReport ?? Data())
        case .seedRequest(let bytes):
            return await serveSeed(bytes)
        case .envelope(let bytes):
            return await accept(envelope: bytes)
        default:
            return .failed("Unexpected message")
        }
    }

    private func accept(pairRequest bytes: Data) async -> WireMessage {
        guard var session = pairing else { return .failed("This Mac isn't showing a pairing code") }
        do {
            var updated = keyring
            let request = try PairingRequest(encoded: bytes)
            let confirmation = try session.accept(request, into: &updated)
            pairing = session.isUsed ? nil : session
            guard let updated, let identity else { return .failed("Pairing failed") }
            // The new dataset's fresh store is in place before its keyring is saved. A quit or a failure in between
            // leaves the old keyring, which trusts no iPhone, with an empty store: nothing is mixed, and pairing
            // again carries on. The other order could leave the new keyring with the old database.
            // The same when the dataset's ID is the same but none of the keys held before are kept: every iPhone
            // had been removed and this one brought a key this Mac didn't hold (`PairingSession.accept`).
            let replaced = keyring.map { old in
                old.datasetID != updated.datasetID
                    || (!old.datasetKeys.isEmpty && old.datasetKeys.keys.allSatisfy { updated.datasetKeys[$0] == nil })
            } ?? false
            if replaced { try await startNewDataset(signer: identity.signer) }
            // Paired again after the iPhone forgot this Mac: the roster says so, or the key it brings is newer than any
            // held here, which only a change of key made without this Mac explains.
            let rejoined = !replaced && (removedByPhone || keyring.map {
                $0.datasetID == updated.datasetID && !$0.datasetKeys.isEmpty
                    && (updated.datasetKeys.keys.max() ?? 0) > ($0.datasetKeys.keys.max() ?? 0)
            } ?? false)
            try Keychain.set(updated.encoded, for: "keyring")
            keyring = updated
            removePairingLinkFile()
            if rejoined { rejoin() }
            if let hash = request.relayTokenHash { rememberRelayPhone(request.phoneID, tokenHash: hash) }
            Task {
                await inbox?.update(updated)
                await receive()
                await connectRelay()
            }
            return .pairConfirmation(confirmation.encoded)
        } catch {
            pairing = session
            // Shown on the iPhone as is, so in words.
            return switch error {
            case PairingError.differentDataset:
                .failed("This Mac is still paired with another iPhone. Remove it in HealthPane on your Mac, in Settings › Devices, then scan again.")
            case PairingError.expired, PairingError.alreadyUsed:
                .failed("That code is no longer valid. Show a new one on your Mac and scan again.")
            case is PairingError:
                // Whatever sent this may not have the code at all, so it isn't told which check failed.
                .failed("Show a new code on your Mac and scan again.")
            default:
                .failed("Show a new code on your Mac and scan again (\(error)).")
            }
        }
    }

    /// The iPhone forgot this Mac and has now paired it again. What it knew of being forgotten goes, so it is a device
    /// like any newly added one: the next roster applies whatever its number, the history it missed is copied again if
    /// the roster says to, and it signs up with the relay again, where the other devices revoked its token.
    private func rejoin() {
        roster = nil
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("roster.json"))
        stopCopying()
        // The report made for the earlier pairing may say its copy of the history finished. It is dropped, here and
        // for the relay, and made again when next asked for, so the iPhone never takes it for this pairing's.
        verifyReport = nil
        latestReport = nil
        reportOnRelay = nil
        reportStale = true
        relayAccount = nil
        relayConnected = false
        try? Keychain.remove("relay.account")
    }

    private func accept(envelope bytes: Data) async -> WireMessage {
        guard let keyring else { return .failed("This Mac isn't paired") }
        // Opening (or upgrading) the database: the iPhone keeps the envelope and sends it again later.
        guard let ingress else { return .failed("HealthPane on your Mac is still opening") }
        let reply = await ingress.accept(bytes, keyring: keyring)
        if case .accepted = reply {
            batchLog.received(bytes: bytes.count, via: .wifi)
            updateBurst { $0.arrived(bytes: bytes.count, viaRelay: false) }
            lastReceived = Date()
            scheduleReceive()
        }
        return reply
    }

    private var receiveScheduled = false
    /// Batches were applied since the report was made: it no longer says what this Mac holds. Made again when asked for.
    private var reportStale = false

    private func scheduleReceive() {
        guard !receiveScheduled else { return }
        receiveScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            receiveScheduled = false
            await receive()
        }
    }

    func receive() async {
        guard let inbox, isPaired else { return }
        let started = Date()
        do {
            let result = try await inbox.receive()
            if result.pulled > 0 || result.applied > 0 || !result.rejected.isEmpty {
                updateBurst { $0.add(result, seconds: Date().timeIntervalSince(started)) }
            }
            // Everything that arrived before the pass ended went through it: a batch arriving mid-pass makes the
            // inbox pull once more before it returns. An overlapping call returns at once with nothing applied, so
            // only a pass that applied something counts. (A batch held back in such a pass is counted under held.)
            if result.applied > 0 { batchLog.applied(receivedBefore: .now) }
            held = result.held
            quarantined = try await inbox.quarantined().count
            if result.applied > 0 { scheduleDataChanged() }
            if result.checks > 0 || result.manifests > 0 || (relayArrived && result.applied > 0) {
                relayArrived = false
                reportStale = false
                await verified()
            } else if result.applied > 0 {
                reportStale = true
            }
            copyHistoryIfNeeded()
        } catch {
            diagnostics.write(.failure(error, in: "receive"))
            problem = "Couldn't apply received data (\(error))."
        }
    }

    private var dataChangedScheduled = false

    /// Tells open screens to reload at most every two seconds while data streams in. During a first sync a
    /// receive finishes every second or so, and each reload runs dozens of queries on the database the inbox
    /// is writing to.
    func scheduleDataChanged() {
        guard !dataChangedScheduled else { return }
        dataChangedScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            dataChangedScheduled = false
            await dataChanged()
        }
    }

    func dataChanged() async {
        if let metrics = try? await database?.metricsWithData() { metricsWithData = metrics }
        if let found = try? await database?.verification() { verification = found }
        changes += 1
    }

    var inboxNotice: String? {
        var parts: [String] = []
        if held > 0 { parts.append("\(held) waiting for an update or a paired device") }
        if quarantined > 0 { parts.append("\(quarantined) rejected as damaged or tampered") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Devices

    var pairedPhones: [UUID] {
        (keyring?.trustedProducers.keys).map { $0.sorted { $0.uuidString < $1.uuidString } } ?? []
    }

    func removePhone(_ phoneID: UUID) async {
        guard var updated = keyring else { return }
        updated.trustedProducers[phoneID] = nil
        deviceProblem = nil
        if !isDemo {
            do {
                try Keychain.set(updated.encoded, for: "keyring")
            } catch {
                deviceProblem = "Couldn't save the change in the Keychain (\(error)). The iPhone is still paired."
                return
            }
        }
        keyring = updated
        // Before anything awaits, so a relay reconnect can't register it again.
        forgetRelayPhone(phoneID)
        await inbox?.update(updated)
        if !isPaired { showPairingCode() }
        // If this fails, Settings › Devices says the revocation is pending, and it's retried.
        try? await revokeRemovedPhones()
    }

    // MARK: - The iPhone's list of devices (docs/devices.md; see also MacRoster.swift)

    /// Throws if the Keychain can't keep a new key: the inbox then holds the batch and tries again, rather than lose it.
    func apply(_ roster: Roster) throws -> Keyring? {
        guard !isDemo, let identity, var updated = keyring else { return nil }
        let added = try updated.add(keysFrom: roster, for: identity.deviceID, agreementKey: identity.agreementKey, kemKey: kemKey)
        if added {
            try Keychain.set(updated.encoded, for: "keyring")
            keyring = updated
        }
        if roster.isNewer(than: self.roster) {
            try JSONEncoder().encode(roster).write(to: Self.folder.appendingPathComponent("roster.json"), options: .atomic)
            self.roster = roster
            // Forgotten, it misses what is sent from now on. Added again, it copies the history again.
            if roster.removed.contains(identity.deviceID) { stopCopying() }
            copyHistoryIfNeeded()
            // A device the iPhone forgot leaves the relay. Only a Mac's token can revoke, so the Macs that remain do it.
            if relayURL != nil {
                // A device added again is no longer to be revoked: a removal still waiting here would lock it out.
                pendingRevocations.removeAll { id in roster.devices.contains { $0.id == id } }
                for id in roster.removed where id != identity.deviceID && !pendingRevocations.contains(id) {
                    pendingRevocations.append(id)
                }
                Task { try? await revokeRemovedPhones() }
            }
        }
        return added ? updated : nil
    }

    // MARK: - Demo

    private func startDemo() {
        do {
            let database = try HealthDatabase.inMemory()
            keyring = Keyring(datasetID: UUID(), datasetKeys: [],
                              trustedProducers: [DemoState.phoneID: P256.Signing.PrivateKey().publicKey])
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) { [demoData] in try await demoData(database) }.value
                    // Only now, so screens show their spinner rather than "Nothing yet" while it fills.
                    self.database = database
                    await dataChanged()
                } catch {
                    problem = "Couldn't make the demo data (\(error))."
                }
            }
        } catch {
            problem = "Couldn't open an in-memory database (\(error))."
        }
    }
}
