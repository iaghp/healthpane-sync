import Foundation
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS)
import Security
#endif

// Scheduling and log state are pure Swift so they build and test on Linux; only `CloudKitWake` requires CloudKit.

public enum WakePath: String, Codable, CaseIterable, Sendable {
    case iCloud
    case relay

    public var title: String {
        switch self {
        case .iCloud: "iCloud"
        case .relay: "Relay"
        }
    }
}

public struct WakeAttempt: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        case sent
        /// The relay had sent a wake moments before (it answered 429), so it didn't send another.
        case skipped
        case unavailable(String)
        case failed(String)
    }

    public var date: Date
    public var outcome: Outcome

    public init(date: Date = Date(), outcome: Outcome) {
        self.date = date
        self.outcome = outcome
    }

    /// iOS gives each app a small, unpublished budget of silent pushes and quietly stops delivering them
    /// once it's spent. So each path wakes the iPhone at most once in this long, however often the Mac app
    /// comes to the front.
    public static let minimumInterval: TimeInterval = 10 * 60

    /// Only an attempt that may have spent a push counts: one that failed or found the path not set up is
    /// retried at the next chance. A `last` in the future (the clock was turned back) doesn't block waking.
    public static func isDue(after last: WakeAttempt?, now: Date = Date()) -> Bool {
        guard let last, last.outcome == .sent || last.outcome == .skipped else { return true }
        return !(0..<minimumInterval).contains(now.timeIntervalSince(last.date))
    }
}

public enum WakeSetupPolicy {
    /// Only in the foreground: most launches are HealthKit or a push waking the app in the background, and
    /// setting up is four network requests that change nothing once done. Then, when a path isn't ready yet,
    /// or the push token changed since the relay last took one (iOS can hand over a new token while the
    /// app is in the background, and the relay would go on pushing to the old one).
    public static func needsSetUp(inForeground: Bool, ready: Set<WakePath>, token: Data?, registeredToken: Data?) -> Bool {
        guard inForeground, token != nil else { return false }
        return ready != Set(WakePath.allCases) || token != registeredToken
    }
}

/// Runs the iPhone's wake setups one at a time. Two at once could reach the relay out of order: a setup
/// for an old push token finishing after the one for its replacement would leave the relay pushing to the
/// old token, and the screen saying Ready.
/// A request while one runs waits, and runs once it ends; further requests replace it, so a burst runs
/// one more setup, not a queue of them. Each setup reads the push token when it starts, so it uses the latest.
@MainActor public final class WakeSetupQueue {
    private var running = false
    private var waiting: (@MainActor () async -> Void)?

    public init() {}

    public func request(_ setUp: @escaping @MainActor () async -> Void) {
        waiting = setUp
        guard !running else { return }
        running = true
        Task {
            while let next = waiting {
                waiting = nil
                await next()
            }
            running = false
        }
    }
}

public struct WakeLog: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var id = UUID()
        public var path: WakePath
        public var received: Date
        /// When it was sent, if known: the relay says in its push; for iCloud it's when the Mac wrote the record.
        public var sent: Date?
        /// How the sync the wake started ended. `nil` while it runs, or if iOS stopped the app first.
        public var outcome: Outcome?

        public enum Outcome: String, Codable, Sendable {
            case synced
            /// Everything reached the relay, but the Mac hasn't collected it yet.
            case sentToRelay
            case unfinished
        }

        public init(path: WakePath, received: Date, sent: Date? = nil) {
            self.path = path
            self.received = received
            self.sent = sent
        }

        /// How long the push took to arrive. Never negative: the sender's clock can be a little ahead of the iPhone's.
        public var latency: TimeInterval? { sent.map { max(0, received.timeIntervalSince($0)) } }
    }

    public static let capacity = 200

    public private(set) var entries: [Entry] = []

    public init() {}

    public mutating func record(_ entry: Entry) {
        entries.insert(entry, at: 0)
        entries.removeLast(max(0, entries.count - Self.capacity))
    }

    public mutating func update(_ id: Entry.ID, _ change: (inout Entry) -> Void) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        change(&entries[index])
    }

    public func latest(_ path: WakePath) -> Entry? {
        entries.first { $0.path == path }
    }

    /// Reads the relay's push, `{"aps":{"content-available":1},"healthpane":{"source":"relay","sentAt":<unix seconds>}}`.
    /// `nil` when the push isn't the relay's.
    public static func relayEntry(from payload: [AnyHashable: Any], received: Date) -> Entry? {
        guard let info = payload["healthpane"] as? [String: Any], info["source"] as? String == "relay" else { return nil }
        let sentAt = info["sentAt"] as? Double ?? (info["sentAt"] as? Int).map(Double.init)
        return Entry(path: .relay, received: received, sent: sentAt.map(Date.init(timeIntervalSince1970:)))
    }
}

#if canImport(CloudKit)
/// The iPhone subscribes to changes to one record; the Mac overwrites that record, and CloudKit sends the
/// iPhone a silent push. Both devices must be signed in to the same Apple Account. The record holds only
/// the time of the request, never Health data.
/// The container is made inside each call, never at launch: `CKContainer(identifier:)` stops the app
/// with a trap, not an error, when the build lacks the iCloud entitlement, as every unsigned build does
/// (CI, `CODE_SIGNING_ALLOWED=NO`, the demo).
public enum CloudKitWake {
    /// The iCloud container the apps share, named in each app's Info.plist (`HealthPaneCloudContainer`, set in
    /// project.yml beside the entitlement that grants it). `nil` in a build that names none.
    public static let containerIdentifier = container(in: Bundle.main.infoDictionary)

    static func container(in info: [String: Any]?) -> String? {
        guard let name = info?["HealthPaneCloudContainer"] as? String, name.hasPrefix("iCloud."), name.count > 7 else { return nil }
        return name
    }

    public struct Unavailable: Error, Equatable, Sendable {
        public var reason: String
    }

    /// A zone of its own. The private database's default zone never fires database subscriptions, and
    /// keeping wake requests apart from `CloudKitTransport`'s zone keeps the two easy to tell apart.
    static let zoneID = CKRecordZone.ID(zoneName: "Wake", ownerName: CKCurrentUserDefaultName)
    static let recordType = "WakeRequest"
    static let recordID = CKRecord.ID(recordName: "wake", zoneID: zoneID)
    static let subscriptionID = "wake"

    /// The iPhone's side: makes the zone, the record and the subscription. Safe to repeat, since each save
    /// replaces what's there, so running it every launch also repairs a subscription iCloud has dropped.
    /// iOS has no public way for an app to read its own entitlements, so call this only after iOS has
    /// handed over a push token: that needs the push entitlement, which the app ships with the iCloud one.
    public static func prepareToBeWoken() async throws {
        try await withPrivateDatabase { database in
            _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
                .saveResults[zoneID]?.get()
            // The record before the subscription, so its type exists in the development schema before the
            // subscription names it. Only when missing: rewriting it every launch would overwrite the Mac's
            // `requestedAt` and could wake this iPhone.
            do {
                _ = try await database.record(for: recordID)
            } catch let error as CKError where error.code == .unknownItem {
                try await saveRequest(in: database)
            }
            let subscription = CKDatabaseSubscription(subscriptionID: subscriptionID)
            // A database subscription fires for every custom zone, `CloudKitTransport`'s included.
            // The record type limits it to wake requests.
            subscription.recordType = recordType
            let notification = CKSubscription.NotificationInfo()
            // Silent: no alert, badge or sound, so it needs no notification permission.
            notification.shouldSendContentAvailable = true
            subscription.notificationInfo = notification
            _ = try await database.modifySubscriptions(saving: [subscription], deleting: [])
                .saveResults[subscriptionID]?.get()
        }
    }

    public static func wake() async throws {
        try await withPrivateDatabase { try await saveRequest(in: $0) }
    }

    /// When the Mac last asked, for the wake log. CloudKit's push names the subscription but carries no
    /// field values, so the iPhone reads the record. `nil` if it can't.
    public static func requestedAt() async -> Date? {
        try? await withPrivateDatabase { try await $0.record(for: recordID)["requestedAt"] as? Date }
    }

    public static func isWake(_ payload: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: payload)?.subscriptionID == subscriptionID
    }

    /// Whether this build carries the CloudKit entitlement. Only macOS lets an app read its own
    /// entitlements; on iOS, see `prepareToBeWoken()`.
    static var isEntitled: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
                as? [String] else { return false }
        return services.contains("CloudKit")
        #else
        return true
        #endif
    }

    /// `.allKeys` overwrites the server's copy without comparing change tags, so a record made fresh here
    /// replaces it without fetching it first.
    private static func saveRequest(in database: CKDatabase) async throws {
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record["requestedAt"] = Date()
        _ = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
            .saveResults[recordID]?.get()
    }

    private static func withPrivateDatabase<T>(_ work: (CKDatabase) async throws -> T) async throws -> T {
        guard isEntitled else { throw unavailable("this copy of HealthPane isn't signed with iCloud") }
        guard let containerIdentifier else { throw unavailable("this copy of HealthPane names no iCloud container") }
        let container = CKContainer(identifier: containerIdentifier)
        do {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount: throw unavailable("this device isn't signed in to iCloud")
            case .restricted: throw unavailable("iCloud is restricted on this device, by Screen Time or a device profile")
            case .temporarilyUnavailable: throw unavailable("your Apple Account needs attention in Settings")
            default: throw unavailable("couldn't check the iCloud account")
            }
            return try await work(container.privateCloudDatabase)
        } catch let error as CKError {
            switch error.code {
            case .notAuthenticated: throw unavailable("this device isn't signed in to iCloud, or iCloud is off for HealthPane")
            case .missingEntitlement, .badContainer: throw unavailable("this copy of HealthPane isn't set up for its iCloud container")
            case .zoneNotFound, .userDeletedZone:
                throw Unavailable(reason: "Your iPhone hasn't set up iCloud wake-ups yet. Open HealthPane on it.")
            default: throw error
            }
        }
    }

    private static func unavailable(_ reason: String) -> Unavailable {
        Unavailable(reason: "iCloud isn't available: \(reason).")
    }
}
#endif
