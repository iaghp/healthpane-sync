import BackgroundTasks
import Foundation
import HealthKit
import HealthPaneSecurity
import HealthPaneSync
import Observation
import os
import UIKit
import UserNotifications

@MainActor @Observable
final class PhoneModel {
    private(set) var healthRequested = PhoneModel.defaults.bool(forKey: "healthRequested")
    private(set) var medicationsRequested = PhoneModel.defaults.bool(forKey: "medicationsRequested")
    private(set) var devices = PairedDevices()
    var pairedMac: PairingInvitation? { devices.devices.first?.invitation }
    private(set) var deviceWaiting: [UUID: Int] = [:]
    private(set) var deviceCopying: [UUID: VerifyReport.Seeding] = [:]
    private(set) var isPairing = false
    private(set) var progress: SyncEngine.Progress?
    private var record: SyncRecord {
        didSet {
            guard record != oldValue else { return }
            let defaults = PhoneModel.defaults
            defaults.set(record.history.rawValue, forKey: "history")
            defaults.set(record.lastSync, forKey: "lastSync")
            defaults.set(record.lastSent, forKey: "lastSent")
            defaults.set(record.earliestRead, forKey: "earliestRead")
            defaults.set(record.earliestSent, forKey: "earliestSent")
            defaults.set(record.latestRead, forKey: "latestRead")
            defaults.set(record.latestSent, forKey: "latestSent")
        }
    }
    var history: SyncRecord.History { record.history }
    var lastSync: Date? { record.lastSync }
    var lastSent: Int { record.lastSent }
    var earliestRead: Date? { record.earliestRead }
    var earliestSent: Date? { record.earliestSent }
    var latestSent: Date? { record.latestSent }
    var samplesRead: [HealthMetric: Int] { record.samplesRead }
    var syncProblem: String? { record.problem }
    var resend: SyncRecord.Resend? { record.resend }
    private(set) var waiting = 0
    /// Batches went to the relay because the Mac was out of reach, and the relay hasn't shown that
    /// the Mac has collected them yet. Checked at the start of every sync.
    private(set) var leftOnRelay = PhoneModel.defaults.bool(forKey: leftOnRelayKey) {
        didSet { PhoneModel.defaults.set(leftOnRelay, forKey: Self.leftOnRelayKey) }
    }
    /// From the Mac's latest signed report. Shown when there is one: this iPhone's own count isn't always whole.
    private(set) var macHolds: [HealthMetric: Int] = Dictionary(
        uniqueKeysWithValues: (PhoneModel.defaults.dictionary(forKey: "macHolds") as? [String: Int] ?? [:]).map { (HealthMetric(rawValue: $0.key), $0.value) })
    private(set) var macHoldsOn = PhoneModel.defaults.string(forKey: "macHoldsOn")
    private(set) var macSources = PhoneModel.defaults.dictionary(forKey: "macSources") as? [String: Int] ?? [:]
    private(set) var sourceNames = PhoneModel.defaults.dictionary(forKey: "sourceNames") as? [String: String] ?? [:]
    private(set) var devicesAnswered: [UUID: Bool] = [:]
    private var asking: Task<Void, Never>?
    var relayLastUsed: Date? { PhoneModel.defaults.object(forKey: "relayLastUsed") as? Date }
    private(set) var readFilter = PhoneModel.savedReadFilter {
        didSet {
            filterBox.filter = readFilter
            PhoneModel.defaults.set(try? JSONEncoder().encode(readFilter), forKey: "readFilter")
        }
    }
    private let filterBox = ReadFilterBox(PhoneModel.savedReadFilter)
    /// Whether the read of what the filter owes is queued or running, so it isn't queued twice.
    private var sendingOwed = false
    private static var savedReadFilter: ReadFilter {
        defaults.data(forKey: "readFilter").flatMap { try? JSONDecoder().decode(ReadFilter.self, from: $0) } ?? ReadFilter()
    }

    var categoryShares: (shares: [CategoryShare], on: String?) {
        let held = HealthCategory.shares(of: macHolds)
        if !held.isEmpty, !Self.isDemo { return (held, macHoldsOn ?? "your Mac") }
        return (samplesCountKnown ? HealthCategory.shares(of: samplesRead) : [], nil)
    }

    /// Takes what a device's report says it holds. Not from one still copying the history: it holds only part of it.
    func noteHolds(of report: VerifyReport, on mac: PairingInvitation) {
        guard let holds = report.holds, !holds.isEmpty,
              devices.devices.first(where: { $0.id == mac.macID }).map({ !$0.copiesHistory || $0.copiedHistory }) ?? false
        else { return }
        macHolds = report.held
        macHoldsOn = devices.devices.count == 1 ? "your Mac" : mac.name
        PhoneModel.defaults.set(holds, forKey: "macHolds")
        PhoneModel.defaults.set(macHoldsOn, forKey: "macHoldsOn")
        if let sources = report.sources {
            macSources = sources
            PhoneModel.defaults.set(sources, forKey: "macSources")
        }
    }

    /// Never queries the relay, since a cached report does not indicate current reachability.
    private func askDevices(wait: Duration) async {
        guard !Self.isDemo, let signer = identity?.signer else { return }
        let asked = devices.devices
        let answers = await withTaskGroup(of: (PairedDevices.Device, Data?).self) { group in
            for device in asked {
                group.addTask {
                    let direct = DirectTransport(macID: device.id, macKey: device.invitation.macSigningKey, signer: signer,
                                                 address: device.invitation.directAddress, reportTimeout: wait)
                    return (device, try? await direct.fetchReport(from: device.id))
                }
            }
            var answers: [(PairedDevices.Device, Data?)] = []
            for await answer in group { answers.append(answer) }
            return answers
        }
        var answered: [UUID: Bool] = [:]
        for (device, sealed) in answers {
            // Only its own signed report counts as its answer.
            answered[device.id] = sealed.flatMap { macReport($0, from: device.invitation) } != nil
        }
        // A newer ask took over: its answers are the ones to show.
        guard !Task.isCancelled else { return }
        devicesAnswered = answered
    }

    var answerLine: (text: String, allAnswered: Bool)? {
        let listed = devices.devices.filter { devicesAnswered[$0.id] != nil }
        guard !listed.isEmpty, listed.count == devices.devices.count else { return nil }
        let silent = listed.filter { devicesAnswered[$0.id] == false }
        let relay = leftOnRelay ? " · sent to your relay" : ""
        if devices.devices.count == 1 {
            return silent.isEmpty ? ("Your Mac is online", true) : ("Your Mac is out of reach" + relay, false)
        }
        if silent.isEmpty { return ("Every device is online", true) }
        return (silent.map(\.invitation.name).formatted(.list(type: .and)) + (silent.count == 1 ? " is" : " are") + " out of reach" + relay, false)
    }

    // MARK: What is sent (docs/sync-format.md, read filter)

    /// An earlier date lets older data through, which no later sync would read again by itself, so that stretch is sent now.
    func setDataFrom(_ date: Date?) {
        var filter = readFilter
        let before = filter.from
        filter.from = date
        if let before, date.map({ $0 < before }) ?? true {
            filter.owe(from: date ?? ResendPeriod.allTime.interval().start, to: before)
        }
        change(to: filter)
    }

    func isSending(_ source: String) -> Bool {
        readFilter.off[source] == nil && (readFilter.newSourcesOffSince == nil || readFilter.known.contains(source))
    }

    func setSending(_ sending: Bool, from source: String) {
        guard sending != isSending(source) else { return }
        var filter = readFilter
        filter.known.insert(source)
        if sending {
            if let since = filter.off.removeValue(forKey: source) ?? filter.newSourcesOffSince { filter.owe(from: since, to: Date()) }
        } else {
            filter.off[source] = Date()
        }
        change(to: filter)
    }

    var sendsNewSources: Bool { readFilter.newSourcesOffSince == nil }

    func setSendsNewSources(_ sends: Bool, listed: [String]) {
        guard sends != sendsNewSources else { return }
        var filter = readFilter
        if sends {
            if let since = filter.newSourcesOffSince { filter.owe(from: since, to: Date()) }
            filter.newSourcesOffSince = nil
        } else {
            filter.known.formUnion(listed)
            filter.newSourcesOffSince = Date()
        }
        change(to: filter)
    }

    private func change(to filter: ReadFilter) {
        readFilter = filter
        sendOwed()
    }

    /// Also run when the app comes to the front: the app may have been stopped before the read finished, and no
    /// ordinary sync reads that stretch again.
    func sendOwed() {
        guard let owed = readFilter.owed, engine != nil, !sendingOwed else { return }
        sendingOwed = true
        askToNotify()
        Task {
            await performSync(live: true, resending: owed, trigger: .sendAgain) { (Set(HealthMetric.allCases), []) }
            sendingOwed = false
        }
    }

    var sources: [(id: String, name: String, samples: Int)] {
        if Self.isDemo {
            return [("demo.watch", "Apple Watch", 2_980_112), ("demo.phone", "This iPhone", 904_220), ("demo.sleep", "Sleep tracker app", 214_880),
                    ("demo.scale", "Smart scale app", 61_744), ("demo.food", "Food log app", 1_362), ("demo.yoga", "Yoga app", 3)]
                .map { (id: $0.0, name: $0.1, samples: $0.2) }
        }
        return Set(macSources.keys).union(sourceNames.keys).union(readFilter.off.keys)
            .map { (id: $0, name: sourceNames[$0] ?? $0, samples: macSources[$0] ?? 0) }
            .sorted { $0.samples != $1.samples ? $0.samples > $1.samples : $0.name < $1.name }
    }

    func loadSourceNames() async {
        guard !Self.isDemo else { return }
        let names = await health.sourceNames()
        guard !names.isEmpty, names != sourceNames else { return }
        sourceNames = names
        PhoneModel.defaults.set(names, forKey: "sourceNames")
    }

    /// iOS never says which kinds an app may read, so a kind a device holds and Health shows nothing of is the only sign.
    func kindsHealthHides() async -> [HealthMetric] {
        guard !Self.isDemo else { return [] }
        var hidden: [HealthMetric] = []
        for (metric, count) in macHolds where count > 0 && metric.isKnown {
            if (try? await health.earliestSample(of: metric)) == .some(nil) { hidden.append(metric) }
        }
        return hidden.sorted { $0.title < $1.title }
    }

    /// Whether `samplesRead` covers everything read since the history started over. Not for an install that
    /// synced before counting began, nor after a sync that iOS ended before it saved its counts: the anchors
    /// it saved skip what it read, so those counts can't be made up later. Valid again after starting over.
    private(set) var samplesCountKnown = PhoneModel.defaults.bool(forKey: "samplesCountKnown")
    private(set) var isResending = false
    private(set) var isVerifying = false
    var isComparing = false
    var comparing: Task<AnswerWait.Ending, Never>?
    /// Set if the app leaves the foreground while waiting for a Verify report, so the next foreground sync resumes waiting.
    var comparisonDeferred = false
    var verifyLedger = PhoneModel.defaults.data(forKey: "verifyLedger")
        .flatMap { try? JSONDecoder().decode(VerifyLedger.self, from: $0) } ?? VerifyLedger() {
        didSet { PhoneModel.defaults.set(try? JSONEncoder().encode(verifyLedger), forKey: "verifyLedger") }
    }
    private(set) var pausedSync = PhoneModel.defaults.data(forKey: "pausedSync")
        .flatMap { try? JSONDecoder().decode(PausedSync.self, from: $0) } {
        didSet {
            PhoneModel.defaults.set(try? JSONEncoder().encode(pausedSync), forKey: "pausedSync")
            if pausedSync == nil { Self.removePausedNotification() }
        }
    }
    private var verifyResult: SyncEngine.VerifyResult?
    private(set) var problem: String?
    private(set) var wakeLog = PhoneModel.defaults.data(forKey: "wakeLog")
        .flatMap { try? JSONDecoder().decode(WakeLog.self, from: $0) } ?? WakeLog() {
        didSet { PhoneModel.defaults.set(try? JSONEncoder().encode(wakeLog), forKey: "wakeLog") }
    }
    private(set) var wakeSetup: [WakePath: String] = [:]

    /// Where `leftOnRelay` is saved. The transport writes it too, from whichever thread sends.
    nonisolated static let leftOnRelayKey = "leftOnRelay"
    /// The transport adds to it from whichever thread sends.
    private let relayBound = OSAllocatedUnfairLock(initialState: PhoneModel.defaults.data(forKey: relayBoundKey)
        .flatMap { try? JSONDecoder().decode([UUID: LeftOnRelay].self, from: $0) } ?? [:])
    nonisolated static let relayBoundKey = "leftOnRelayByDevice"
    /// Where builds with one Mac kept its `LeftOnRelay`. Moved to that Mac at launch.
    nonisolated static let oneMacRelayBoundKey = "leftOnRelayBatches"

    @discardableResult
    nonisolated private static func updateRelayBound(_ lock: OSAllocatedUnfairLock<[UUID: LeftOnRelay]>,
                                                     _ change: @Sendable (inout [UUID: LeftOnRelay]) -> Void) -> Bool {
        lock.withLock { bound in
            change(&bound)
            bound = bound.filter { !$0.value.isEmpty }
            PhoneModel.defaults.set(try? JSONEncoder().encode(bound), forKey: relayBoundKey)
            return !bound.isEmpty
        }
    }

    private let identity: DeviceIdentity?
    private let health = HealthKitSource()
    private let source: any ChangeSource
    private(set) var engine: SyncEngine?
    private(set) var route: (any SyncTransport)?
    private var isWatchingHealth = false
    /// The last sync queued or running. Each waits for the one before it, and cancelling this one
    /// cancels them all. See `serialized(_:)`.
    private var runningSync: Task<Void, Never>?
    private var syncsQueued = 0
    /// Requests that arrive while a sync waits join it, so a burst of Health wakes runs one sync rather than a queue
    /// of them, and a type that changes while another sync runs is still read.
    private var waitingSync: (id: UUID, metrics: Set<HealthMetric>?, triggers: Set<PhoneSync.Trigger>, task: Task<Void, Never>)?
    private var pushToken: Data?
    /// The push token the relay last accepted this launch, so a changed token is given to it again.
    private var registeredToken: Data?
    /// Wake setups run one at a time, so an older push token can't reach the relay after a newer one.
    private let wakeSetupQueue = WakeSetupQueue()
    /// A setup was asked for whatever the policy says (after pairing, or a token that changed mid-setup), so
    /// a waiting check of the policy that replaces it in the queue still sets up.
    private var wakeSetupForced = false
    private var personAsked = false
    /// Set when Stop is tapped so the canceled sync is not reported as an error.
    private(set) var stopRequested = false
    /// Active read/send task, allowing `stopSync()` to cancel the current sync without canceling queued syncs.
    private var runningRead: Task<SyncEngine.FlushResult, any Error>?
    private let activity = SyncActivity()
    private var liveSnapshot: SyncSnapshot?
    private var continuedTask: BGTask?
    /// Whether the app delegate registered the continued-processing task at launch. Without a handler,
    /// iOS would have nothing to start.
    var continuedTaskRegistered = false
    let diagnostics: DiagnosticsLog
    /// Counted by the transport, on whichever thread sends.
    private let relayBatches = OSAllocatedUnfairLock(initialState: 0)

    /// The background refresh task and the continued-processing task (iOS 26). iOS takes only identifiers that
    /// start with the bundle ID and are listed under `BGTaskSchedulerPermittedIdentifiers` in Info.plist, the
    /// second by its wildcard, `.sync.*`.
    static let refreshTaskID = "\(Bundle.main.bundleIdentifier ?? "HealthPane").refresh"
    static let continuedTaskID = "\(Bundle.main.bundleIdentifier ?? "HealthPane").sync.health"

    init() {
        diagnostics = DiagnosticsLog(file: Self.isDemo
            ? FileManager.default.temporaryDirectory.appendingPathComponent("HealthPane-demo-diagnostics.jsonl")
            : ((try? Self.folder()) ?? FileManager.default.temporaryDirectory).appendingPathComponent("diagnostics.jsonl"))
        source = FilteredSource(DemoSource.isEnabled ? DemoSource() : health, filter: filterBox)
        if DemoSource.isEnabled { healthRequested = true }
        let defaults = PhoneModel.defaults
        let lastSync = defaults.object(forKey: "lastSync") as? Date
        record = SyncRecord(
            history: defaults.string(forKey: "history").flatMap(SyncRecord.History.init(rawValue:))
                ?? (lastSync == nil ? .pending : .unknown),
            lastSync: lastSync,
            lastSent: defaults.integer(forKey: "lastSent"),
            earliestRead: defaults.object(forKey: "earliestRead") as? Date,
            earliestSent: defaults.object(forKey: "earliestSent") as? Date,
            samplesRead: (defaults.dictionary(forKey: "samplesRead") as? [String: Int] ?? [:])
                .reduce(into: [:]) { $0[HealthMetric(rawValue: $1.key)] = $1.value },
            latestRead: defaults.object(forKey: "latestRead") as? Date,
            latestSent: defaults.object(forKey: "latestSent") as? Date)
        do {
            // A demo's keys are made for the run: it never opens the real ones.
            identity = Self.isDemo ? .ephemeral() : try DeviceIdentity.loadOrCreate()
        } catch {
            identity = nil
            problem = "HealthPane couldn't open its keys in the Keychain."
        }
        // Held, not written: most launches are iOS waking the app, and the sync that follows writes it with its own line.
        diagnostics.hold(DiagnosticsEntry(event: .launch, launch: .init(
            background: UIApplication.shared.applicationState == .background)))
        loadDevices()
        // Demo mode uses two ephemeral in-memory Macs, an isolated folder and defaults suite, and `DemoMac` transport
        // so synthetic data is completely isolated from any real pairing.
        if Self.isDemo, let identity {
            devices = PairedDevices()
            for name in ["Mac mini", "MacBook Air"] {
                _ = try? devices.add(try PairingSession(signer: SoftwareSigner(deviceID: UUID()), agreementKey: identity.agreementKey,
                                                    endpoints: [UUID().uuidString], name: name).invitation)
            }
            if let second = devices.devices.last { devices.copiedHistory(second.id) }
            try? startOver()
        }
        makeEngine()
        Task { await refreshDeviceWaiting() }
        watchHealthChanges()
    }

    /// A demo run (`-demoHealthData`, or `-demoMac` in Debug builds) touches nothing outside the app: no iCloud, push
    /// service, relay or paired Mac, and none of the real app's files or settings.
    nonisolated static var isDemo: Bool {
        #if DEBUG
        if DemoMac.isEnabled { return true }
        #endif
        return DemoSource.isEnabled
    }

    nonisolated static var defaults: UserDefaults {
        isDemo ? UserDefaults(suiteName: "HealthPane.demo") ?? .standard : .standard
    }

    var isReady: Bool { healthRequested && !devices.devices.isEmpty }
    var isSyncing: Bool { syncsQueued > 0 }
    var isSendingWholeHistory: Bool { history == .pending }
    var isContinuingInBackground: Bool { continuedTask != nil }

    func requestHealthAccess() {
        guard HKHealthStore.isHealthDataAvailable() else {
            problem = "Health isn't available on this device, so there's nothing for HealthPane to send."
            return
        }
        Task {
            do {
                // HealthKit does not say which read permissions were granted.
                try await health.requestAuthorization()
                healthRequested = true
                problem = nil
                PhoneModel.defaults.set(true, forKey: "healthRequested")
                watchHealthChanges()
                syncIfReady(.healthAccess)
                setUpWakeUps()
            } catch {
                diagnostics.write(.failure(error, in: "health access"))
                problem = "Couldn't ask for Health access (\(error.localizedDescription)). Try again."
            }
        }
    }

    /// iOS shows its sheet only while some kinds haven't been answered: `false` when nothing will show.
    func askAgainForHealthAccess() async -> Bool {
        guard !DemoSource.isEnabled, (try? await health.needsAuthorization()) == true else { return false }
        requestHealthAccess()
        return true
    }

    func chooseMedications() {
        Task {
            do {
                if !DemoSource.isEnabled { try await health.requestMedicationAccess() }
                medicationsChosen()
            } catch {
                problem = "Couldn't ask about medications (\(error.localizedDescription)). Try again."
            }
        }
    }

    func medicationsChosen() {
        medicationsRequested = true
        problem = nil
        PhoneModel.defaults.set(true, forKey: "medicationsRequested")
        if isReady { Task { await requestSync([.medication, .medicationDoseEvent], for: .medications) } }
    }

    var healthStore: HKHealthStore { health.healthStore }

    func healthHasQuestions() async -> Bool {
        guard !DemoSource.isEnabled else { return false }
        return (try? await health.needsAuthorization()) == true
    }

    func pair(withCode code: String) {
        guard let identity else { return }
        guard !Self.isDemo else {
            problem = "HealthPane is showing demo data, so it can't pair with a Mac. Open it without the demo to pair."
            return
        }
        guard !isPairing else {
            problem = "Already pairing with a Mac. Wait for it to finish, then try again."
            return
        }
        let invitation: PairingInvitation
        do {
            invitation = try PairingInvitation(link: code.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch PairingError.badSignature {
            // The Mac signs its code. A link can be changed by whatever carried it; a code on the Mac's screen can't.
            problem = "That code isn't as your Mac made it: it was changed on its way here. Scan a new code from your Mac's screen."
            return
        } catch {
            problem = "That isn't a HealthPane pairing code. Open HealthPane on your Mac to show one."
            return
        }
        guard invitation.expiresAt > Date() else {
            problem = "That pairing code has expired. Show a new one on your Mac and try again."
            return
        }
        // A device keeps its ID and its keys together. A code with a listed device's ID and another key isn't that
        // device's: whatever carried the link may have put its own keys in. Nothing is sent to it.
        guard !devices.holdsAnotherKey(for: invitation) else {
            problem = "That code names \(invitation.name), which is already paired, but with a different key, so it may not be from that device. Show a new code on it and scan it from its screen. If you set it up again from scratch, forget it in Settings first."
            return
        }
        isPairing = true
        problem = nil
        Task {
            defer { isPairing = false }
            do {
                let (datasetID, key) = try dataset()
                // With a relay, the Mac registers this iPhone there using only its token's hash. A relay this
                // iPhone doesn't use yet gets a new token, never the one another relay knows.
                let relayToken = try invitation.relayURL.map { try relayToken(for: $0) ?? RelayToken.generate() }
                // The Mac's ML-KEM key is too large for the code, which carries its hash. So the Mac is asked for it,
                // and only a key with that hash is its answer. Without one the request below isn't made: an iPhone
                // that can use ML-KEM never pairs without it with a Mac that has it.
                var kemKey: Data?
                if let hash = invitation.kemKeyHash, KEMKey.isAvailable {
                    let reply = try await DirectClient(macID: invitation.macID, address: invitation.directAddress)
                        .send(.kemKeyRequest) { if case .kemKey(let key) = $0 { KEMKey.hash(of: key) == hash } else { false } }
                    switch reply {
                    case .kemKey(let key): kemKey = key
                    case .failed(let reason): throw DirectLink.Failure.refused(reason)
                    default: throw DirectLink.Failure.unexpectedReply
                    }
                }
                let request = try invitation.makeRequest(datasetID: datasetID, key: key, signer: identity.signer,
                                                         relayTokenHash: relayToken.map(RelayToken.hash), kemKey: kemKey)
                // Only a confirmation the Mac signed is its answer: anything else, and the other way to it is tried.
                let reply = try await DirectClient(macID: invitation.macID, address: invitation.directAddress)
                    .send(.pairRequest(request.encoded)) { reply in
                        guard case .pairConfirmation(let bytes) = reply, let confirmation = try? PairingConfirmation(encoded: bytes)
                        else { return false }
                        return (try? invitation.verify(confirmation, for: request)) != nil
                    }
                switch reply {
                case .pairConfirmation(let bytes):
                    try invitation.verify(PairingConfirmation(encoded: bytes), for: request)
                case .failed(let reason):
                    throw DirectLink.Failure.refused(reason)
                default:
                    throw DirectLink.Failure.unexpectedReply
                }
                // After any running sync, so starting over can't delete files a sync is writing.
                await serialized { self.adopt(invitation, relayToken: relayToken, kemKey: kemKey) }
                isPairing = false
                syncIfReady(.paired)
            } catch DirectLink.Failure.unreachable {
                problem = invitation.directAddress.map {
                    "Couldn't reach your Mac. Make sure HealthPane is open on it, and that both are on the same Wi-Fi or this iPhone can reach \($0.host)."
                } ?? "Couldn't reach your Mac. Make sure HealthPane is open on it and both are on the same Wi-Fi."
            } catch DirectLink.Failure.refused(let reason) {
                problem = "Your Mac turned the pairing down. \(reason)"
            } catch PairingError.badSignature {
                problem = "Something other than your Mac answered. Show a new code on your Mac and try again."
            } catch PairingError.badCode {
                problem = "That code doesn't match the Mac that answered. Show a new code on your Mac and try again."
            } catch PairingError.outdatedCode {
                problem = "That code is from an older HealthPane. Update HealthPane on your Mac, then show a new code."
            } catch {
                problem = "Pairing didn't work (\(error)). Show a new code on your Mac and try again."
            }
        }
    }

    /// Adds a device that confirmed pairing, or one paired again in its place. The relay token is saved only now,
    /// under its own relay's name: the earlier pairing keeps its token until this one is saved, whether the Mac never
    /// confirms, starting over fails, or the app is stopped in between.
    /// The first device needs the whole history, so the sync starts over. One paired beside others copies it from them
    /// instead (docs/devices.md, seeding), and this iPhone keeps its stream.
    private func adopt(_ invitation: PairingInvitation, relayToken: String?, kemKey: Data?) {
        var updated = devices
        do {
            // What seals every key sent to this device from now on. In the Keychain before the device is listed, so a
            // listed device always has one. The device is listed without the code's secret, in memory as in
            // `devices.json`, so the Keychain's copy is the only one there is to seal with.
            if let secret = invitation.deliverySecret {
                try Keychain.set(secret.rawRepresentation, for: Self.deliverySecretAccount(invitation.macID))
            }
            let isNew = try updated.add(invitation.withoutSecret, kemKey: kemKey, keyVersion: try dataset().1.version)
            if let relayToken, let relay = invitation.relayURL {
                try Keychain.set(Data(relayToken.utf8), for: RelayToken.keychainAccount(for: relay))
            }
            try store(updated)
            if isNew && updated.devices.count == 1 { try startOver() }
            if isNew { verifyLedger.newDeviceAdded(invitation.macID, at: Date()) }
        } catch PairedDevices.Problem.differentRelay(let relay) {
            problem = "This Mac uses a different relay from your other devices, which use \(relay.host() ?? "another"). Set the same relay on it, or none, then pair again."
            return
        } catch {
            problem = "Couldn't get ready to send to this Mac (\(error)). Show a new code on your Mac and try again."
            return
        }
        makeEngine()
        // A device paired again with another relay is noted in `devices` (`relayChanged`), which is on disk by now,
        // and dealt with at the next sync (`checkRelay`), so stopping the app here loses nothing.
        Task { await serialized { _ = await self.settleDevices() } }
        setUpWakeUps()
    }

    private func loadDevices() {
        guard !Self.isDemo, let file = try? Self.folder().appendingPathComponent("devices.json") else { return }
        do {
            let legacy = PhoneModel.defaults.data(forKey: "pairedMac")
            devices = try PairedDevices.load(from: file, legacyPairedMac: legacy)
            guard legacy != nil else { return }
            // Saved before the old settings go, so a stop in between moves them again to the same result.
            try devices.write(to: file)
            if let only = devices.devices.first, let data = PhoneModel.defaults.data(forKey: Self.oneMacRelayBoundKey),
               let bound = try? JSONDecoder().decode(LeftOnRelay.self, from: data) {
                Self.updateRelayBound(relayBound) { $0[only.id] = bound }
            }
            PhoneModel.defaults.removeObject(forKey: Self.oneMacRelayBoundKey)
            PhoneModel.defaults.removeObject(forKey: "pairedMac")
        } catch {
            diagnostics.write(.failure(error, in: "devices"))
            problem = "HealthPane couldn't open its list of devices (\(error))."
        }
    }

    private func store(_ updated: PairedDevices) throws {
        if !Self.isDemo { try updated.write(to: Self.folder().appendingPathComponent("devices.json")) }
        devices = updated
    }

    /// Settles what a change to the devices left owed (`PairedDevices.owesNewKey`, `owesRoster`): a new dataset key after
    /// a device was forgotten, then the roster that tells the devices. Run inside `serialized(_:)` after each change and
    /// before every sync, so one that failed, or that the app was stopped in the middle of, is made then.
    /// Returns `false` when the key is owed and couldn't be changed: nothing may be sealed then, as the forgotten device
    /// holds the old key. And when the roster couldn't be queued: batches sealed with a key the devices haven't been
    /// given yet would only wait on them unopened.
    private func settleDevices() async -> Bool {
        guard !Self.isDemo else { return true }
        if devices.owesNewKey == true {
            do {
                try rotateKey()
                var updated = devices
                updated.changedKey()
                try store(updated)
            } catch {
                diagnostics.write(.failure(error, in: "key rotation"))
                problem = "Couldn't change the key that seals your data (\(error)). Nothing is sent until it changes: it is owed after a device is forgotten, or paired again more safely. HealthPane tries again at the next sync."
                return false
            }
            // Sealing with the new key from here on.
            makeEngine()
        }
        if devices.owesRoster == true { await sendRoster() }
        return devices.devices.isEmpty || devices.owesRoster != true
    }

    private static func deliverySecretAccount(_ deviceID: UUID) -> String { "delivery.\(deviceID.uuidString)" }

    /// It goes in turn with the batches, one copy sealed with each key version, so a device opens it with whichever
    /// key it holds (docs/devices.md).
    private func sendRoster() async {
        guard let engine, !devices.devices.isEmpty, !Self.isDemo else { return }
        do {
            let (datasetID, keys) = try datasetKeys()
            var updated = devices
            // Kept in the Keychain too, which outlives a reinstall as the dataset keys do: a Mac holding a higher revision
            // would otherwise ignore every roster after one.
            let kept = try Keychain.data(for: "roster.revision").flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
            updated.rosterRevision = max(updated.rosterRevision, kept) + 1
            var secrets: [UUID: DeliverySecret] = [:]
            for device in updated.devices {
                secrets[device.id] = try Keychain.data(for: Self.deliverySecretAccount(device.id))
                    .map(DeliverySecret.init(rawRepresentation:))
            }
            // Made before the revision is saved: a roster that can't be made must not use one up at every sync.
            let roster = try Roster(revision: updated.rosterRevision, datasetID: datasetID, keys: keys,
                                    devices: updated.devices.map(\.invitation), removed: updated.removed,
                                    copying: Set(updated.devices.filter(\.copiesHistory).map(\.id)), secrets: secrets,
                                    kemKeys: Dictionary(uniqueKeysWithValues: updated.devices.compactMap { device in
                                        device.kemKey.map { (device.id, $0) }
                                    }))
            try Keychain.set(Data(String(updated.rosterRevision).utf8), for: "roster.revision")
            try store(updated)
            // Awaited: the engine that seals it must be done with the sync state before another is made.
            // Not with a key every device has moved on from: only a forgotten device could still open that copy.
            try await engine.queue(roster, sealedWith: updated.rosterKeys(of: keys))
            updated.queuedRoster()
            try store(updated)
        } catch PairingError.missingDeliverySecret(let id) {
            // After restoring this iPhone from a backup, say: the list of devices comes back and the Keychain doesn't.
            diagnostics.write(.failure(PairingError.missingDeliverySecret(id), in: "roster"))
            let name = devices.devices.first { $0.id == id }?.invitation.name ?? "one of your devices"
            problem = "This iPhone no longer has what it needs to send keys to \(name) safely, so nothing is sent to any device. Pair \(name) again, or forget it in Settings."
        } catch {
            diagnostics.write(.failure(error, in: "roster"))
            problem = "Couldn't tell your devices about each other (\(error))."
        }
    }

    /// Only call it inside `serialized(_:)`, so no sync is writing those files meanwhile.
    private func startOver() throws {
        engine = nil
        // The outbox holds any roster still waiting for a device, and with it the keys that device lacks. So the
        // roster is saved as owed before the outbox goes: stopped in between, the next launch makes it again.
        var updated = devices
        updated.startedOver()
        try store(updated)
        let folder = try Self.folder()
        // `anchors` is `SyncState`'s folder of anchors by stream. A new stream never reads an old one's,
        // so this only tidies up.
        for name in ["state.json", "anchors", "outbox", "kept"] {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        record.history = .pending
        record.earliestRead = nil
        record.earliestSent = nil
        record.samplesRead = [:]
        samplesCountKnown = true
        PhoneModel.defaults.set(true, forKey: "samplesCountKnown")
        PhoneModel.defaults.set(false, forKey: "countingSync")
        // The new stream sends everything again, so what the old one left on the relay no longer matters.
        leftOnRelay = false
        Self.updateRelayBound(relayBound) { $0 = [:] }
        if let marks = try? Self.folder().appendingPathComponent("delivered.json") { try? FileManager.default.removeItem(at: marks) }
        waiting = 0
        PhoneModel.defaults.removeObject(forKey: "samplesRead")
    }

    private func relay() throws -> RelayTransport? {
        guard let identity, let url = devices.relayURL, let token = try relayToken(for: url) else { return nil }
        let (datasetID, _) = try dataset()
        return RelayAccount(url: url, datasetID: datasetID, deviceID: identity.deviceID, token: token).transport
    }

    /// Each relay has its own token. One made before that was kept under one name, and is the paired Mac's relay's.
    private func relayToken(for relay: URL) throws -> String? {
        let saved = try Keychain.data(for: RelayToken.keychainAccount(for: relay))
            ?? (relay == devices.relayURL ? Keychain.data(for: "relay.token") : nil)
        return saved.map { String(decoding: $0, as: UTF8.self) }
    }

    /// Relay metadata is never trusted for delivery state or full-resend triggers; only signed device reports are acted on.
    private func checkRelay(answeringResync: Bool) async -> Bool {
        let relay = try? relay()
        var reports: [VerifyReport] = []
        for device in devices.devices {
            var sealed: Data?
            if let relay, device.invitation.relayURL != nil {
                sealed = try? await relay.fetchReport(from: device.id)
            } else if relayBound.withLock({ $0[device.id] != nil }), let route {
                // Paired again without a relay: query the device directly so it can confirm batches sent via the previous relay
                // and allow local copies to be released.
                sealed = try? await route.fetchReport(from: device.id)
            }
            guard let sealed, let report = macReport(sealed, from: device.invitation) else { continue }
            reports.append(report)
            guard leftOnRelay else { continue }
            // Saved by a build that didn't note which batches went to the relay: the last one handed out stands for them.
            let last = await engine?.lastBatch
            let anyLeft = Self.updateRelayBound(relayBound) { bound in
                if bound.isEmpty, let last {
                    bound[device.id, default: LeftOnRelay()].left(last.sequence, of: last.stream)
                }
                bound[device.id]?.confirm(with: report)
            }
            if !anyLeft { leftOnRelay = false }
        }
        // Every device has vouched for the rest, so those copies can go.
        try? Self.keptBatches().release(keeping: Array(relayBound.withLock { $0.values }))
        await checkCopying(alreadyRead: reports)

        // A device that missed some of what a relay took for it is sent those again, alone, from the copies kept here.
        // Only when a copy is gone does everything go again, to every device, as before any was kept.
        var startingOverFor: VerifyReport?
        // Paired again with another relay, or none (`PairedDevices.relayChanged`): the earlier one may still hold
        // batches the device never collected. Settled once it has vouched for all of them or they are queued again.
        // With a copy gone, and the device's own word that it lacks them, everything is sent.
        var updated = devices
        for device in devices.devices where device.relayChanged {
            if relayBound.withLock({ $0[device.id] == nil }) {
                updated.settledRelayChange(device.id)
            } else if await sendKeptAgain(to: device.id) {
                updated.settledRelayChange(device.id)
            } else if let report = reports.first(where: { $0.macID == device.id }) {
                startingOverFor = startingOverFor ?? report
            }
        }
        if updated != devices { try? store(updated) }
        guard answeringResync else { return false }
        // Each device that asks is answered for itself: sending one what it missed says nothing about another.
        for report in reports where verifyLedger.owesEverything(to: report) {
            if await sendKeptAgain(to: report.macID) {
                verifyLedger.sentKeptAgain(for: report)
            } else {
                startingOverFor = startingOverFor ?? report
            }
        }
        guard let report = startingOverFor else { return false }
        do {
            try startOver()
            makeEngine()
            _ = await settleDevices()
            verifyLedger.startedOver(for: report)
        } catch {
            record.problem = "Couldn't start sending everything again (\(error))."
        }
        return true
    }

    /// Returns `false`, queuing nothing, when there are none or a copy is gone: sending part would leave a gap nobody
    /// knows about.
    private func sendKeptAgain(to deviceID: UUID) async -> Bool {
        guard let engine, let fanout = route as? DeviceFanout,
              let left = relayBound.withLock({ $0[deviceID] }), let stream = left.stream, let first = left.runs.first?.lowerBound,
              await engine.lastBatch.stream == stream,
              let envelopes = try? Self.keptBatches().envelopes(for: left) else { return false }
        do {
            try await engine.sendAgain(envelopes)
            await fanout.sendAgain(to: deviceID, from: first, of: stream)
            return true
        } catch {
            diagnostics.write(.failure(error, in: "send kept again"))
            return false
        }
    }

    private static func keptBatches() throws -> KeptBatches {
        try KeptBatches(directory: folder().appendingPathComponent("kept"))
    }

    private func checkCopying(alreadyRead reports: [VerifyReport]) async {
        let copying = devices.devices.filter { $0.copiesHistory && !$0.copiedHistory }
        guard !copying.isEmpty else { return }
        for device in copying {
            var report = reports.first { $0.macID == device.id }
            if report == nil, let route, let sealed = try? await route.fetchReport(from: device.id) {
                report = macReport(sealed, from: device.invitation)
            }
            // Read after the report: opening one may have changed `devices` (`noteKey`).
            var updated = devices
            // Only a report made since this pairing counts (`noteCopying`).
            guard let report, let seeding = updated.noteCopying(report) else { continue }
            deviceCopying[device.id] = seeding
            if updated != devices { try? store(updated) }
        }
    }

    /// Notes the key a device's report was sealed with, which is the newest it holds (`PairedDevices.rosterKeys`).
    func noteKey(of report: VerifyReport, sealed: Data) {
        guard let version = try? SealedEnvelope(encoded: sealed).header.keyVersion else { return }
        var updated = devices
        if updated.noteKey(version, heldBy: report.macID, at: report.createdAt) { try? store(updated) }
    }

    /// Stops sending to a device and moves to a new dataset key that only the remaining devices get, in a roster they
    /// can open with a key they hold, so the forgotten one can read nothing sent from now on (docs/devices.md). What it
    /// already has stays on it. A remaining Mac that uses the relay revokes it there.
    func forget(_ deviceID: UUID) {
        cancelSyncs()
        Task { await serialized { await self.forgetNow(deviceID) } }
    }

    private func forgetNow(_ deviceID: UUID) async {
        var updated = devices
        updated.remove(deviceID)
        do {
            try store(updated)
        } catch {
            problem = "Couldn't forget that device (\(error)). Try again."
            return
        }
        // Nothing is sealed to it again. Left behind by a failure, it is replaced if the device is ever paired again.
        try? Keychain.remove(Self.deliverySecretAccount(deviceID))
        Self.updateRelayBound(relayBound) { $0[deviceID] = nil }
        leftOnRelay = !relayBound.withLock { $0.isEmpty }
        // Built after the list changes, so nothing more goes to the forgotten device. The list is saved as owing a new
        // key and a roster, so both happen even if this is cut short.
        makeEngine()
        let settled = await settleDevices()
        if devices.devices.isEmpty {
            engine = nil
            route = nil
            record.problem = nil
            waiting = 0
        } else if settled {
            await refreshDeviceWaiting()
            syncIfReady(.paired)
        }
    }

    func syncIfReady(_ trigger: PhoneSync.Trigger) {
        guard isReady else { return }
        sync(trigger)
    }

    func syncNow() {
        personAsked = true
        sync(.syncNow)
    }

    func sync(_ trigger: PhoneSync.Trigger) {
        guard engine != nil else { return }
        Task { await requestSync(nil, for: trigger) }
    }

    func sendEverythingAgain() {
        guard engine != nil else { return }
        askToNotify()
        Task { await performSync(startingOver: true, trigger: .sendEverything) }
    }

    func resend(_ metrics: Set<HealthMetric>, in period: DateInterval) {
        guard engine != nil, !metrics.isEmpty else { return }
        askToNotify()
        Task { await performSync(live: true, resending: period, trigger: .sendAgain) { (metrics, []) } }
    }

    /// Syncs queued behind the stopped one still run: a Health wake that arrived meanwhile waits for its types to be read.
    func stopSync() {
        stopRequested = true
        runningRead?.cancel()
        // The reading is over when the device is comparing: Stop ends that wait, with any ask or repair under way.
        comparing?.cancel()
        comparisonDeferred = false
    }

    func syncInBackground(changed: Set<HealthMetric>?, for trigger: PhoneSync.Trigger) async {
        guard isReady else { return }
        await requestSync(changed, for: trigger)
    }

    /// The phone is unlocked here and a sheet can be shown: after an update that adds metrics, iOS asks for access to
    /// the new ones.
    func becameActive() {
        Task {
            if healthRequested, !DemoSource.isEnabled, (try? await health.needsAuthorization()) == true {
                try? await health.requestAuthorization()
            }
            syncIfReady(.appOpened)
            sendOwed()
            // Right after pairing the relay usually refuses the push token, because the Mac registers this
            // iPhone there a moment later. Retrying here covers that, and an iCloud setup that hit a bad network.
            // Also covers a launch in the background, which doesn't set up, and a token that changed meanwhile.
            setUpWakeUpsIfNeeded()
        }
    }

    // MARK: Regular syncs

    /// Runs opportunistically under iOS scheduling (skipped in Low Power Mode or when Background App Refresh is off).
    /// Submission errors (such as in the Simulator) are ignored because foreground syncs and HealthKit wakes do not depend on it.
    func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Cancelling it (iOS's time for the refresh is up) only stops it waiting: the sync may be shared with
    /// a Health wake or the app opening, so it carries on in its own background time (see `performSync`).
    func refreshInBackground() async {
        scheduleRefresh()
        diagnostics.hold(DiagnosticsEntry(event: .wake, wake: .init(via: .refresh, appState: Self.appState)))
        guard isReady else { return }
        await requestSync(nil, for: .refresh)
        await verifyInBackground()
    }

    private func watchHealthChanges() {
        guard healthRequested, !DemoSource.isEnabled, !isWatchingHealth else { return }
        isWatchingHealth = true
        Task {
            do {
                try await health.observeChanges { changed, done in
                    Task { @MainActor in
                        self.diagnostics.hold(DiagnosticsEntry(event: .wake, wake: .init(via: .health, types: changed,
                                                                                          appState: Self.appState)))
                        await self.syncInBackground(changed: changed, for: .healthChange)
                        done()
                    }
                }
            } catch {
                diagnostics.write(.failure(error, in: "background delivery"))
                // Syncing when the app opens still works; only background updates are missing.
                problem = "iOS didn't allow background updates (\(error)). HealthPane will sync when you open it."
            }
        }
    }

    /// Cancelling a caller only stops that caller waiting, so a scheduled refresh whose time is up can't
    /// stop a sync that a Health wake still needs. Only `cancelSyncs()` stops syncs.
    private func requestSync(_ metrics: Set<HealthMetric>?, for trigger: PhoneSync.Trigger) async {
        let task: Task<Void, Never>
        if let waiting = waitingSync {
            waitingSync?.metrics = waiting.metrics.flatMap { earlier in metrics.map { earlier.union($0) } }
            waitingSync?.triggers.insert(trigger)
            task = waiting.task
        } else {
            // The task starts once this method suspends, so `waitingSync` is set before it reads it.
            let id = UUID()
            task = Task {
                await performSync {
                    // The entry is gone, or is a newer sync's, only after `cancelSyncs()` dropped this one, so
                    // it reads nothing. (`nil` would mean every type, and taking the newer entry would leave
                    // its callers' types unread.)
                    guard let waiting = self.waitingSync, waiting.id == id else { return ([], []) }
                    self.waitingSync = nil
                    return (waiting.metrics, waiting.triggers)
                }
            }
            waitingSync = (id, metrics, [trigger], task)
        }
        await waitUntilDone(task)
    }

    /// Requests after this start a new sync, rather than joining a stopped one that would return without reading
    /// their types.
    private func cancelSyncs() {
        runningSync?.cancel()
        waitingSync?.task.cancel()
        waitingSync = nil
    }

    func performSync(startingOver: Bool = false, live: Bool = false, resending period: DateInterval? = nil,
                     verifying range: DateInterval? = nil, trigger: PhoneSync.Trigger? = nil,
                             request: @escaping @MainActor () -> (Set<HealthMetric>?, Set<PhoneSync.Trigger>) = { (nil, []) }) async {
        // Dropped by `cancelSyncs()` before it was queued behind the running sync.
        guard !Task.isCancelled else { return }
        syncsQueued += 1
        defer { syncsQueued -= 1 }
        let backgroundTime = BackgroundTime {
            // A continued-processing task keeps the app running past this, so only its own expiry stops syncs.
            guard self.continuedTask == nil else { return }
            self.cancelSyncs()
            // iOS suspends the app right after this, before the sync gets to say how it ended. The update may
            // not land in time; the activity's stale date covers that.
            if let snapshot = self.liveSnapshot {
                Task { await self.activity.end(snapshot.ending(self.livePhase(after: CancellationError()))) }
            }
        }
        defer { backgroundTime.end() }
        await serialized {
            // Dropped by `cancelSyncs()` while it waited behind the running sync.
            guard !Task.isCancelled else { return }
            if startingOver {
                do {
                    try self.startOver()
                    self.makeEngine()
                } catch {
                    self.record.problem = "Couldn't start over (\(error))."
                    return
                }
            }
            guard await self.settleDevices() else { return }
            let (metrics, triggers) = request()
            await self.syncOnce(only: metrics, live: live, resending: period, verifying: range,
                                triggers: triggers.union(trigger.map { [$0] } ?? []), startingOver: startingOver)
        }
    }

    /// Runs `work` after everything queued before it, so two syncs never overlap: a background sync
    /// that arrives during the user's still reads what changed meanwhile, and starting over can't
    /// delete the sync files while a sync is writing them. Cancelling `runningSync` cancels them all;
    /// cancelling the caller doesn't (see `requestSync`).
    private func serialized(_ work: @escaping @MainActor () async -> Void) async {
        let previous = runningSync
        let current = Task {
            await withTaskCancellationHandler {
                await previous?.value
            } onCancel: {
                previous?.cancel()
            }
            await work()
        }
        runningSync = current
        await current.value
    }

    /// A resend reads samples already counted and leaves the anchors where they were, so it changes none of
    /// the history's bookkeeping, only its own outcome (see `SyncRecord`).
    private func syncOnce(only metrics: Set<HealthMetric>?, live: Bool = false, resending period: DateInterval? = nil,
                          verifying range: DateInterval? = nil, triggers: Set<PhoneSync.Trigger> = [], startingOver: Bool = false) async {
        let startState = Self.appState
        // Background continuation (iOS 26) and the Live Activity must both be asked for in the foreground, before any
        // await that could outlast it.
        let isLive = (personAsked || live || isSendingWholeHistory) && UIApplication.shared.applicationState != .background
        personAsked = false
        stopRequested = false
        // Before the relay check, which can take a while, so Stop shows at once.
        isResending = period != nil
        isVerifying = range != nil
        var continued = false
        if isLive {
            let snapshot = SyncSnapshot(nil, samplesRead: period == nil ? samplesRead.values.reduce(0, +) : 0)
            liveSnapshot = snapshot
            continued = continueInBackground()
            if SyncSnapshot.showsLiveActivity(continuesInBackground: continued) {
                await activity.start(wholeHistory: isSendingWholeHistory, snapshot)
            } else {
                // One an earlier sync left would sit under the system's card.
                await activity.clearStopped()
            }
        } else if UIApplication.shared.applicationState == .active {
            await activity.clearStopped()
        }
        var line = PhoneSync(kind: period != nil ? .resend : range != nil ? .verify : startingOver ? .everything : .sync, triggers: triggers,
                             only: metrics, live: isLive, continuedTask: continued, startState: startState)
        var ending = PhoneSync.Outcome.abandoned
        var failure: (any Error)?
        var lastProgress: SyncEngine.Progress?
        relayBatches.withLock { $0 = 0 }
        defer {
            line.viaRelay = relayBatches.withLock { $0 }
            let locked = Self.lockedOut(by: failure)
            line.end(ending, error: failure, endState: Self.appState, locked: locked)
            diagnostics.write(DiagnosticsEntry(event: .sync, sync: line))
            let operation: PausedSync.Operation = if let period {
                .resend(metrics: (metrics ?? []).sorted { $0.rawValue < $1.rawValue }, period: period)
            } else if let range {
                .verify(range: range, metrics: metrics?.sorted { $0.rawValue < $1.rawValue })
            } else {
                .sync
            }
            notePause(after: operation, kind: line.kind, ended: line.outcome ?? ending, progress: lastProgress, live: isLive,
                      locked: locked, stopped: stopRequested)
        }
        // Skip full-history resets during a scoped resend so the user's filter and Stop action stay intact.
        // The resend sends on the current stream, and the next ordinary sync handles the reset.
        let startedOver = await checkRelay(answeringResync: period == nil)
        let metrics = startedOver ? nil : metrics
        // Starting over sends everything, so there is nothing to check against yet.
        let range = startedOver ? nil : range
        isVerifying = range != nil
        if startedOver {
            line.kind = .everything
            line.only = nil
        }
        guard let engine else {
            isResending = false
            isVerifying = false
            if isLive { await endLive(nil) }
            return
        }
        // A verify reads every kind but the medication list, so it never counts as reading the whole history.
        let kind: SyncRecord.Kind = isResending ? .resend : .sync(everyType: metrics == nil && range == nil)
        // A first sync of years of data can take a while: keep the screen on while it runs.
        // iOS ignores this while the app is in the background.
        let keepAwake = isSendingWholeHistory
        if keepAwake { UIApplication.shared.isIdleTimerDisabled = true }
        let readBefore = samplesRead
        // Set until this sync saves its counts. Still set at the next start means one ended without saving.
        // A resend counts nothing, so it leaves the flag to the syncs that do.
        if !isResending {
            if PhoneModel.defaults.bool(forKey: "countingSync") {
                line.previousCutShort = true
                samplesCountKnown = false
                PhoneModel.defaults.set(false, forKey: "samplesCountKnown")
            }
            PhoneModel.defaults.set(true, forKey: "countingSync")
        }
        defer {
            if keepAwake { UIApplication.shared.isIdleTimerDisabled = false }
            progress = nil
            if !isResending {
                PhoneModel.defaults.set(Dictionary(uniqueKeysWithValues: samplesRead.map { ($0.key.rawValue, $0.value) }),
                                          forKey: "samplesRead")
                PhoneModel.defaults.set(false, forKey: "countingSync")
            }
            isResending = false
            isVerifying = false
        }

        // The engine reports after every batch. Keep only the newest report and show it at the rate
        // `SyncSnapshot.progressInterval` gives, so a long sync doesn't flood the main actor.
        let (updates, reporter) = AsyncStream.makeStream(of: SyncEngine.Progress.self, bufferingPolicy: .bufferingNewest(1))
        let display = Task {
            for await update in updates {
                progress = update
                waiting = update.waiting
                record = record.reading(update, of: kind, countedBefore: readBefore)
                if isLive { await showLive(update) }
                let appActive = UIApplication.shared.applicationState == .active
                try? await Task.sleep(for: SyncSnapshot.progressInterval(isLive: isLive, appActive: appActive))
            }
        }
        // A task of its own, so Stop cancels this sync and not the queue behind it, as cancelling the sync's
        // task in `serialized` would. Cancelling that task (iOS's time is up) still stops this one.
        verifyResult = nil
        let read = Task {
            guard let range else { return try await engine.sync(only: metrics, resending: period) { _ = reporter.yield($0) } }
            // Verify sends what changed first, so it counts as a sync of the kinds it checks (see SyncEngine.verify).
            let result = try await engine.verify(range, since: oldestKnown, only: metrics) { _ = reporter.yield($0) }
            verifyResult = result
            return result.flush
        }
        runningRead = read
        // Stop came during the relay check, before there was a read to cancel.
        if stopRequested { read.cancel() }
        let outcome = await withTaskCancellationHandler { await read.result } onCancel: { read.cancel() }
        runningRead = nil
        reporter.finish()
        await display.value
        lastProgress = progress
        // The last progress has the counts whichever way the sync ended, including batches queued before a read failed.
        if let progress { line.record(progress) }
        // From the last progress, so checks sent by a verify that was stopped or cut short are still asked about.
        if let progress, let stream = progress.stream { verifyLedger.sent(checks: progress.checked, in: stream) }
        if let verifyResult {
            line.record(verifyResult)
            verifyLedger.ran(verifyResult)
        }
        switch outcome {
        case .success(let result):
            failure = result.error
            // A read of every kind over a period, queued in full, settles what a looser filter owed of it.
            if let period, !stopRequested, metrics.map({ $0.count == HealthMetric.allCases.count }) ?? true {
                var filter = readFilter
                filter.read(period)
                if filter != readFilter { readFilter = filter }
            }
        case .failure(let error):
            failure = error
        }
        // The Mac was forgotten, or the sync started over, while this ran.
        guard self.engine === engine else {
            if isLive { await endLive(nil) }
            return
        }
        // The route records batches it leaves on the relay as it sends them (see `transport(to:)`),
        // so this also covers a sync that then failed, or one cut short by iOS before an earlier launch.
        leftOnRelay = PhoneModel.defaults.bool(forKey: Self.leftOnRelayKey)
        if case .success(let result) = outcome { waiting = result.remaining }
        await refreshDeviceWaiting()

        if stopRequested {
            ending = .stopped
            record = record.applying(.stopped, of: kind, at: Date())
            if isLive { await endLive(nil) }
            return
        }
        let ended: SyncRecord.Outcome = switch outcome {
        case .success(let result):
            if let error = result.error {
                // Everything read is queued, and goes with the next sync.
                .interrupted(sent: result.sent,
                             problem: isResending ? "Not everything was sent again. \(message(for: error))" : message(for: error))
            } else {
                .finished(sent: result.sent, read: result.queued, leftOnRelay: leftOnRelay)
            }
        case .failure(let error):
            // What was read before the failure has already been sent or queued.
            .interrupted(sent: progress?.sent ?? 0, problem: isResending ? resendMessage(for: error) : message(for: error))
        }
        record = record.applying(ended, of: kind, at: Date())
        ending = switch outcome {
        case .success(let result): result.error == nil ? .done : .interrupted
        case .failure: .failed
        }
        if isLive {
            let error: (any Error)? = switch outcome {
            case .success(let result): result.error
            case .failure(let error): error
            }
            await endLive(livePhase(after: error))
        }
        let inFront = Self.appState == "active"
        let watching = inFront && ((range != nil && isLive) || comparisonDeferred)
        if inFront { comparisonDeferred = false }
        if !isResending, ending == .done, verifyLedger.awaiting != nil {
            await answerChecks(engine, watching: watching)
        }
        if !isResending, ending == .done {
            if Self.appState == "active" {
                asking?.cancel()
                asking = Task { await askDevices(wait: .seconds(10)) }
            } else if macHolds.isEmpty {
                await askDevices(wait: .seconds(3))
            }
        }
    }

    private static func lockedOut(by error: (any Error)?) -> Bool {
        (error as? HKError)?.code == .errorDatabaseInaccessible || !UIApplication.shared.isProtectedDataAvailable
    }

    // MARK: Carrying on after the lock

    nonisolated static let pausedNotificationID = "syncPaused"

    func askToNotify() {
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    /// One notification per interruption, replacing any earlier one. A background sync that meets a locked iPhone
    /// pauses nothing.
    private func notePause(after operation: PausedSync.Operation, kind: PhoneSync.Kind, ended: PhoneSync.Outcome,
                           progress: SyncEngine.Progress?, live: Bool, locked: Bool, stopped: Bool) {
        if let paused = PausedSync.after(operation.remaining(after: progress), live: live, locked: locked, stopped: stopped,
                                         finished: ended == .done) {
            pausedSync = paused
            let content = UNMutableNotificationContent()
            content.title = switch paused.operation {
            case .sync: "Sync paused"
            case .resend: "Send again paused"
            case .verify: "Verify paused"
            }
            content.body = "Your iPhone locked. Tap to carry on."
            let request = UNNotificationRequest(identifier: Self.pausedNotificationID, content: content, trigger: nil)
            Task { try? await UNUserNotificationCenter.current().add(request) }
        } else if pausedSync?.isCarriedOn(by: kind, outcome: ended) == true {
            pausedSync = nil
        }
    }

    private static func removePausedNotification() {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [pausedNotificationID])
        center.removePendingNotificationRequests(withIdentifiers: [pausedNotificationID])
    }

    func carryOn() {
        diagnostics.hold(DiagnosticsEntry(event: .wake, wake: .init(via: .carryOn, appState: Self.appState)))
        guard let paused = pausedSync else {
            diagnostics.write(.failure(CarryOnFailure.nothingPaused, in: "carry on"))
            return
        }
        // A tap that launches the app can come before its sync files open, as when the lock kept them shut.
        if engine == nil { makeEngine() }
        guard engine != nil else {
            diagnostics.write(.failure(CarryOnFailure.notReady, in: "carry on"))
            return
        }
        pausedSync = nil
        switch paused.operation {
        case .sync:
            personAsked = true
            sync(.carryOn)
        case .resend(let metrics, let period):
            Task { await performSync(live: true, resending: period, trigger: .carryOn) { (Set(metrics), []) } }
        case .verify(let range, let metrics):
            Task { await performSync(live: true, verifying: range, trigger: .carryOn) { (metrics.map(Set.init), []) } }
        }
    }

    private enum CarryOnFailure: Error { case nothingPaused, notReady }

    /// A resend doesn't carry on by itself, unlike a sync: its place isn't saved. What it read is sent or queued.
    private func resendMessage(for error: any Error) -> String {
        switch error {
        case is CancellationError: "Send again stopped in the background. Start it again to finish."
        case let error as HKError where error.code == .errorDatabaseInaccessible:
            "Send again stopped when your iPhone locked. Start it again to finish."
        default: "Send again stopped (\(error.localizedDescription)). Start it again to finish."
        }
    }

    private func message(for error: any Error) -> String {
        switch error {
        case let error as DeliveryIncomplete:
            {
                let names = devices.devices.filter { error.missing.contains($0.id) }.map(\.invitation.name)
                    .formatted(.list(type: .and))
                return "\(names) \(error.missing.count == 1 ? "isn't" : "aren't") reachable right now. Your other devices have everything; what's missing is saved and will send next time."
            }()
        case is CancellationError:
            "Paused while HealthPane was in the background. It carries on from where it stopped when you open it."
        case let error as HKError where error.code == .errorDatabaseInaccessible:
            "Your iPhone locked, and iOS doesn't let apps read Health data while it's locked. Open HealthPane to carry on."
        case is HKError:
            "Couldn't read Health data (\(error.localizedDescription)). Open HealthPane to try again."
        case DirectLink.Failure.unreachable:
            "Your Mac isn't reachable right now. Changes are saved and will send next time."
        case DirectLink.Failure.refused(let reason):
            "Your Mac refused the data: \(reason)"
        case DirectLink.Failure.unverifiedReceipt:
            "Something other than your Mac answered. Changes are saved and will send to your Mac next time."
        case RelayTransport.Failure.notAllowed:
            "The relay hasn't let this iPhone in yet. Open HealthPane on your Mac so it can register this iPhone."
        case RelayTransport.Failure.refused(let status, _):
            "Your Mac is out of reach and the relay turned the data away (error \(status)). Changes are saved and will send next time."
        case is URLError:
            "Neither your Mac nor the relay is reachable right now. Changes are saved and will send next time."
        default:
            "Sending stopped (\(error)). Changes are saved and will send next time."
        }
    }

    private func livePhase(after error: (any Error)?) -> SyncSnapshot.Phase {
        guard let error else { return .done(viaRelay: leftOnRelay) }
        let isLocked = (error as? HKError)?.code == .errorDatabaseInaccessible
        if let error = error as? DeliveryIncomplete { return livePhase(after: error.cause) }
        switch error {
        // A resend doesn't carry on when the app opens, so it isn't paused: it stopped.
        case _ where isResending && (error is CancellationError || isLocked): return .failed(resendMessage(for: error))
        case is CancellationError: return .paused(.inBackground)
        case _ where isLocked: return .paused(.locked)
        case DirectLink.Failure.unreachable, RelayTransport.Failure.refused, is URLError: return .paused(.macUnreachable)
        // Kept short: ActivityKit refuses content over about 4 KB, and an error's description can be long.
        default: return .failed(String(message(for: error).prefix(200)))
        }
    }

    private func makeEngine() {
        guard let identity, !devices.devices.isEmpty else { return }
        do {
            let (datasetID, key) = try dataset()
            let folder = try Self.folder()
            let route = try transport(to: devices.devices.map(\.invitation), signer: identity.signer)
            self.route = route
            engine = SyncEngine(
                source: source,
                outbox: try Outbox(directory: folder.appendingPathComponent("outbox")),
                state: try SyncState(file: folder.appendingPathComponent("state.json")),
                transport: route,
                sealer: EnvelopeSealer(datasetID: datasetID, key: key, signer: identity.signer)
            )
        } catch {
            diagnostics.write(.failure(error, in: "sync files"))
            problem = "HealthPane couldn't open its sync files (\(error))."
        }
    }

    private func transport(to devices: [PairingInvitation], signer: any EnvelopeSigner) throws -> any SyncTransport {
        if Self.isDemo {
            return DeviceFanout(routes: devices.map { .init(deviceID: $0.macID, direct: DemoMac(), usesRelay: false) }, relay: nil)
        }
        let relay = try relay()
        let routes = devices.map { device -> DeviceFanout.Route in
            // With a relay to take what the device doesn't, a device that is away is given up on sooner.
            let usesRelay = relay != nil && device.relayURL != nil
            var direct: any SyncTransport = DirectTransport(macID: device.macID, macKey: device.macSigningKey, signer: signer,
                                                            address: device.directAddress,
                                                            connectTimeout: usesRelay ? DirectTransport.connectTimeoutBesideRelay : nil)
            #if DEBUG
            // Lets an automated test prove the relay path with the Mac on the same network.
            // A bare flag, like -demoHealthData: UserDefaults would read "-relayOnly -pairWith …" as false.
            if relay != nil, ProcessInfo.processInfo.arguments.contains("-relayOnly") { direct = NoDirectRoute() }
            #endif
            return .init(deviceID: device.macID, direct: direct, usesRelay: device.relayURL != nil)
        }
        // Recorded straight to disk as each batch reaches the relay, before it leaves the outbox,
        // so a sync that iOS stops partway can't lose the fact that a device hasn't got it yet.
        // Read first, so a sync of thousands of batches through the relay saves it once, not once a batch.
        // And a copy of each is kept until those devices say they have it: the relay can lose it first (`KeptBatches`).
        let kept = try? Self.keptBatches()
        return DeviceFanout(routes: routes, relay: relay, marksFile: try Self.folder().appendingPathComponent("delivered.json"),
                            onRelay: { [relayBatches, relayBound] envelope, devices in
            try? kept?.keep(envelope)
            relayBatches.withLock { $0 += 1 }
            Self.updateRelayBound(relayBound) { bound in
                for device in devices { bound[device, default: LeftOnRelay()].left(envelope.header.sequence, of: envelope.header.streamID) }
            }
            if !PhoneModel.defaults.bool(forKey: Self.leftOnRelayKey) {
                PhoneModel.defaults.set(true, forKey: Self.leftOnRelayKey)
            }
            PhoneModel.defaults.set(Date(), forKey: "relayLastUsed")
        })
    }

    func refreshDeviceWaiting() async {
        guard let fanout = route as? DeviceFanout, let engine,
              let sequences = try? await engine.waitingSequences() else { return }
        let stream = await engine.lastBatch.stream
        let marks = await fanout.marks
        deviceWaiting = Dictionary(uniqueKeysWithValues: devices.devices.map { ($0.id, marks.waiting(for: $0.id, of: sequences, in: stream)) })
    }

    func reach(_ device: PairedDevices.Device) -> MacReach {
        let onRelay = relayBound.withLock { $0[device.id]?.isEmpty == false }
        var copying: MacReach.Copying?
        if device.copiesHistory && !device.copiedHistory {
            let progress = deviceCopying[device.id]
            copying = MacReach.Copying(from: progress.flatMap { from in devices.devices.first { $0.id == from.from }?.invitation.name },
                                       share: progress?.share)
        }
        return MacReach(lastSync: lastSync, waiting: deviceWaiting[device.id] ?? waiting, leftOnRelay: onRelay,
                        name: devices.devices.count == 1 ? "your Mac" : device.invitation.name, copying: copying)
    }

    var devicesReach: DevicesReach { DevicesReach(devices.devices.map(reach)) }

    func dataset() throws -> (UUID, DatasetKey) {
        let (id, keys) = try datasetKeys()
        guard let key = keys.last else { throw EnvelopeError.malformed("no dataset key") }
        return (id, key)
    }

    /// The dataset this iPhone writes and every key version it has used, oldest first: made once, then kept in the
    /// Keychain, one entry per version, with the newest version under `dataset.keyVersion` (1 when it isn't there).
    func datasetKeys() throws -> (UUID, [DatasetKey]) {
        if Self.isDemo { return (Self.demoDataset.id, [Self.demoDataset.key]) }
        let (id, _) = try datasetWithFirstKey()
        let latest = try Keychain.data(for: "dataset.keyVersion").flatMap { UInt32(String(decoding: $0, as: UTF8.self)) } ?? 1
        let keys = try (1...latest).compactMap { version in
            try Keychain.data(for: "dataset.key.\(version)").map { try DatasetKey(version: version, rawRepresentation: $0) }
        }
        return (id, keys)
    }

    /// A demo's dataset, made for the run and kept nowhere, so a demo never reads or writes the real dataset's keys.
    private static let demoDataset = (id: UUID(), key: DatasetKey.generate(version: 1))

    /// A new key version for every batch from now on. The earlier ones stay, for envelopes already sealed with them.
    private func rotateKey() throws {
        guard !Self.isDemo else { return }
        let (_, keys) = try datasetKeys()
        let next = DatasetKey.generate(version: (keys.last?.version ?? 1) + 1)
        try Keychain.set(next.rawRepresentation, for: "dataset.key.\(next.version)")
        try Keychain.set(Data(String(next.version).utf8), for: "dataset.keyVersion")
    }

    private func datasetWithFirstKey() throws -> (UUID, DatasetKey) {
        if let id = try Keychain.data(for: "dataset.id").flatMap({ UUID(uuidString: String(decoding: $0, as: UTF8.self)) }),
           let raw = try Keychain.data(for: "dataset.key.1") {
            return (id, try DatasetKey(version: 1, rawRepresentation: raw))
        }
        let id = UUID()
        let key = DatasetKey.generate(version: 1)
        try Keychain.set(key.rawRepresentation, for: "dataset.key.1")
        try Keychain.set(Data(id.uuidString.utf8), for: "dataset.id")
        return (id, key)
    }

    static var appState: String {
        switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }

    /// The sync files: state, anchors, outbox. A demo's are apart, so a demo cut short can't leave made-up batches in
    /// the real outbox, and its starting over can't delete the real ones.
    private static func folder() throws -> URL {
        if isDemo { return FileManager.default.temporaryDirectory.appendingPathComponent("HealthPane-demo") }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("HealthPane")
    }

    // MARK: User-initiated syncs

    // User-initiated syncs (initial history, Sync now, Send again, Verify) request an iOS 26+ continued-processing
    // task with the system progress UI. On earlier iOS or if submission is declined, they fall back to standard
    // background time with a Live Activity. See docs/background-sync.md.

    /// Requests an iOS 26+ continued-processing task with `.fail` strategy so the sync either continues immediately
    /// or falls back to standard background execution.
    private func continueInBackground() -> Bool {
        guard #available(iOS 26, *), continuedTaskRegistered else { return false }
        let request = BGContinuedProcessingTaskRequest(identifier: Self.continuedTaskID,
                                                       title: isResending ? "Sending again" : isVerifying ? "Verifying" : "Syncing",
                                                       subtitle: "Getting ready")
        request.strategy = .fail
        // Submission fails when the system is busy or Background App Refresh is disabled; fall back cleanly.
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            return false
        }
    }

    func continuedTaskStarted(_ task: BGTask) {
        // The sync was quick and already over.
        guard let liveSnapshot else {
            task.setTaskCompleted(success: true)
            return
        }
        continuedTask = task
        task.expirationHandler = {
            Task { @MainActor in await self.continuedTaskExpired() }
        }
        report(liveSnapshot, sent: progress?.sent ?? 0)
    }

    /// The system or the user ended the task. Saved anchors keep the progress.
    private func continuedTaskExpired() async {
        guard let task = continuedTask else { return }
        continuedTask = nil
        cancelSyncs()
        if let liveSnapshot { await activity.end(liveSnapshot.ending(livePhase(after: CancellationError()))) }
        task.setTaskCompleted(success: false)
    }

    private func showLive(_ update: SyncEngine.Progress) async {
        let samples = isResending ? update.samplesRead.values.reduce(0, +) : samplesRead.values.reduce(0, +)
        let snapshot = SyncSnapshot(update, samplesRead: samples)
        liveSnapshot = snapshot
        report(snapshot, sent: update.sent)
        await activity.show(snapshot)
    }

    /// Allocates `unitsPerKind` per metric so each read page advances progress even during large metrics
    /// (preventing iOS from expiring the task as stalled), plus one trailing slot for flushing remaining batches.
    private func report(_ snapshot: SyncSnapshot, sent: Int) {
        guard #available(iOS 26, *), let task = continuedTask as? BGContinuedProcessingTask else { return }
        // Until the engine first reports, the card keeps the request's "Getting ready".
        if progress != nil { task.updateTitle(snapshot.title, subtitle: Self.cardSubtitle(snapshot)) }
        if snapshot.kindsToRead > 0 {
            let unitsPerKind: Int64 = 1_000
            let kinds = Int64(snapshot.kindsToRead), read = Int64(snapshot.kindsRead)
            // One slot more than there are kinds, for sending what's still waiting once reading ends.
            task.progress.totalUnitCount = (kinds + 1) * unitsPerKind
            if let reading = progress?.reading {
                let pages = Int64(progress?.pagesRead[reading] ?? 0)
                task.progress.completedUnitCount = read * unitsPerKind + min(pages, unitsPerKind - 1)
            } else {
                // Moves with every batch sent, and reaches the end only when nothing waits.
                let share = sent + snapshot.waiting > 0 ? Double(sent) / Double(sent + snapshot.waiting) : 1
                task.progress.completedUnitCount = kinds * unitsPerKind + Int64(share * Double(unitsPerKind))
            }
        } else {
            task.progress.totalUnitCount = Int64(sent + snapshot.waiting)
            task.progress.completedUnitCount = Int64(sent)
        }
    }

    /// "16 of 36 · 17K samples" under the system card's title: kinds read, then samples read, each once known.
    private static func cardSubtitle(_ snapshot: SyncSnapshot) -> String {
        var parts: [String] = []
        if snapshot.kindsToRead > 0 { parts.append("\(snapshot.kindsRead) of \(snapshot.kindsToRead)") }
        if snapshot.samplesRead > 0 {
            parts.append("\(snapshot.samplesRead.formatted(.number.notation(.compactName))) samples")
        }
        return parts.joined(separator: " · ")
    }

    private func endLive(_ phase: SyncSnapshot.Phase?) async {
        let ended = phase.flatMap { liveSnapshot?.ending($0) }
        liveSnapshot = nil
        await activity.end(ended)
        if #available(iOS 26, *), let ended, let task = continuedTask as? BGContinuedProcessingTask {
            task.updateTitle(ended.title, subtitle: Self.cardSubtitle(ended))
        }
        let success = if case .done? = phase { true } else { false }
        continuedTask?.setTaskCompleted(success: success)
        continuedTask = nil
    }

    // MARK: Wake-ups

    /// Debug builds run from Xcode get tokens for Apple's sandbox push service. TestFlight and App Store
    /// builds are Release builds and get production tokens.
    #if DEBUG
    private static let pushEnvironment = RelayTransport.PushEnvironment.development
    #else
    private static let pushEnvironment = RelayTransport.PushEnvironment.production
    #endif

    /// Skipped on background launches to avoid redundant iCloud and relay requests; `becameActive()` registers
    /// any updated token the next time the app enters the foreground.
    func receivedPushToken(_ token: Data) {
        pushToken = token
        setUpWakeUpsIfNeeded()
    }

    private func setUpWakeUpsIfNeeded() {
        guard UIApplication.shared.applicationState != .background else { return }
        // A setup running now may do what this one would have, as at a launch in the foreground, where the
        // token and `becameActive()` both ask. So the rest of the policy is checked when this one's turn comes.
        wakeSetupQueue.request { [weak self] in
            guard let self else { return }
            let ready = Set(wakeSetup.filter { $0.value == Self.wakeReady }.keys)
            guard wakeSetupForced || WakeSetupPolicy.needsSetUp(inForeground: true, ready: ready, token: pushToken,
                                                                registeredToken: registeredToken) else { return }
            await setUpWakeUpsNow()
        }
    }

    /// iOS couldn't give a push token: a build without the push entitlement (unsigned, or the Simulator),
    /// or no network. Neither path can wake this iPhone then; syncing still works.
    func pushRegistrationFailed(_ error: any Error) {
        let reason = "iOS didn't give HealthPane a push token (\(error.localizedDescription))."
        wakeSetup = [.iCloud: reason, .relay: reason]
    }

    /// Failures only show under Wake-ups: syncing works without them. Waits for the push token on purpose: iOS has no
    /// public way to check the iCloud entitlement, and CloudKit traps without it; a token proves the push entitlement,
    /// which ships with the iCloud one.
    private func setUpWakeUps() {
        wakeSetupForced = true
        wakeSetupQueue.request { [weak self] in await self?.setUpWakeUpsNow() }
    }

    /// One setup, run by `wakeSetupQueue`. Reads the push token as it starts, so a setup that waited uses the latest.
    private func setUpWakeUpsNow() async {
        wakeSetupForced = false
        guard isReady, !Self.isDemo, let pushToken else { return }
        wakeSetup[.iCloud] = await readiness { try await CloudKitWake.prepareToBeWoken() }
        if let relay = try? relay() {
            wakeSetup[.relay] = await readiness {
                try await relay.registerPushToken(pushToken, environment: Self.pushEnvironment)
            }
            // The token this setup gave, not `self.pushToken`, which may have changed meanwhile.
            if wakeSetup[.relay] == Self.wakeReady { registeredToken = pushToken }
        } else {
            wakeSetup[.relay] = "No relay. Your Mac's pairing code didn't include one."
        }
        // iOS handed over a new token meanwhile, perhaps in the background, where nothing asks for a setup.
        // Without another, the relay would push to the old token until the app next opens.
        if self.pushToken != pushToken { setUpWakeUps() }
    }

    private static let wakeReady = "Ready"

    private func readiness(_ setUp: () async throws -> Void) async -> String {
        do {
            try await setUp()
            return Self.wakeReady
        } catch let error as CloudKitWake.Unavailable {
            return error.reason
        } catch RelayTransport.Failure.notAllowed {
            return "The relay hasn't let this iPhone in yet. Open HealthPane on your Mac so it can register this iPhone."
        } catch RelayTransport.Failure.pushNotConfigured {
            return "Your relay has no Apple push key, so it can't wake this iPhone."
        } catch {
            return "Couldn't set up (\(error.localizedDescription)). HealthPane tries again next launch."
        }
    }

    /// Answers within iOS's limit of about 30 seconds. A sync that needs longer carries on in its own background time
    /// (see `performSync`), and the log notes when it finishes.
    func wokenByPush(_ payload: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        let received = Date()
        let entry: WakeLog.Entry
        if let relayWake = WakeLog.relayEntry(from: payload, received: received) {
            entry = relayWake
        } else if CloudKitWake.isWake(payload) {
            entry = WakeLog.Entry(path: .iCloud, received: received)
        } else {
            return .noData
        }
        wakeLog.record(entry)
        diagnostics.hold(DiagnosticsEntry(event: .wake, wake: .init(via: entry.path == .iCloud ? .iCloud : .relay,
                                                                    sent: entry.sent, appState: Self.appState)))
        if entry.path == .iCloud {
            // CloudKit's push carries no fields, so the time the Mac asked is read from the record itself.
            Task {
                guard let sent = await CloudKitWake.requestedAt() else { return }
                wakeLog.update(entry.id) { $0.sent = sent }
            }
        }

        // The wake joins a sync already waiting, if there is one: `requestSync` coalesces them.
        let sync = Task {
            await syncInBackground(changed: nil, for: entry.path == .iCloud ? .iCloudWake : .relayWake)
            let outcome: WakeLog.Entry.Outcome =
                syncProblem != nil || (lastSync ?? .distantPast) < received ? .unfinished
                : leftOnRelay ? .sentToRelay
                : .synced
            wakeLog.update(entry.id) { $0.outcome = outcome }
        }
        // Whichever comes first. Cancelling the waiter doesn't stop the sync (see `waitUntilDone`).
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await waitUntilDone(sync) }
            group.addTask { try? await Task.sleep(for: .seconds(25)) }
            await group.next()
            group.cancelAll()
        }
        switch wakeLog.entries.first(where: { $0.id == entry.id })?.outcome {
        case .synced?, .sentToRelay?: return lastSent > 0 ? .newData : .noData
        case .unfinished?: return .failed
        // Still sending after 25 seconds, so there was data to send.
        case nil: return .newData
        }
    }
}

/// Awaiting `task.value` would keep a cancelled caller waiting; cancelling `task` would stop it for everyone.
func waitUntilDone(_ task: Task<Void, Never>) async {
    let (finished, signal) = AsyncStream.makeStream(of: Never.self)
    Task {
        await task.value
        signal.finish()
    }
    for await _ in finished {}
}

/// When it runs out, iOS's time is up for the whole app, so `onExpire` stops every sync.
/// It ends exactly once either way. On expiry it ends inside iOS's callback, as iOS requires, right
/// after `onExpire`, which mustn't wait on anything.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(onExpire: @escaping @MainActor () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: "HealthPane sync") { [self] in
            MainActor.assumeIsolated {
                onExpire()
                end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

#if DEBUG
/// A direct link that never connects, for `-relayOnly`.
private struct NoDirectRoute: SyncTransport {
    func push(_ envelope: SealedEnvelope) async throws { throw DirectLink.Failure.unreachable }
    func pull(after cursor: SyncCursor?) async throws -> PullResult { PullResult(envelopes: [], cursor: cursor, hasMore: false) }
}
#endif
