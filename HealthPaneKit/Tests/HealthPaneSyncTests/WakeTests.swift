import Foundation
@testable import HealthPaneSync
import Testing

@Suite struct WakeAttemptTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func attempt(_ outcome: WakeAttempt.Outcome, minutesAgo: Double) -> WakeAttempt {
        WakeAttempt(date: now.addingTimeInterval(-minutesAgo * 60), outcome: outcome)
    }

    @Test func aPathNeverTriedIsDue() {
        #expect(WakeAttempt.isDue(after: nil, now: now))
    }

    @Test func aSentWakeHoldsThePathForTenMinutes() {
        #expect(!WakeAttempt.isDue(after: attempt(.sent, minutesAgo: 0), now: now))
        #expect(!WakeAttempt.isDue(after: attempt(.sent, minutesAgo: 9.9), now: now))
        #expect(WakeAttempt.isDue(after: attempt(.sent, minutesAgo: 10), now: now))
    }

    @Test func aRelaySkipCountsAsAWake() {
        #expect(!WakeAttempt.isDue(after: attempt(.skipped, minutesAgo: 1), now: now))
    }

    @Test func attemptsThatSentNothingCanBeRetriedAtOnce() {
        #expect(WakeAttempt.isDue(after: attempt(.failed("offline"), minutesAgo: 1), now: now))
        #expect(WakeAttempt.isDue(after: attempt(.unavailable("no push key"), minutesAgo: 1), now: now))
    }

    @Test func aClockTurnedBackDoesNotBlockWaking() {
        #expect(WakeAttempt.isDue(after: attempt(.sent, minutesAgo: -60), now: now))
    }

    @Test func attemptsSurviveBeingSaved() throws {
        let attempts: [WakePath: WakeAttempt] = [.iCloud: attempt(.unavailable("no account"), minutesAgo: 2),
                                                 .relay: attempt(.sent, minutesAgo: 1)]
        let decoded = try JSONDecoder().decode([WakePath: WakeAttempt].self, from: JSONEncoder().encode(attempts))
        #expect(decoded == attempts)
    }
}

@Suite struct WakeLogTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func keepsTheNewestTwoHundred() {
        var log = WakeLog()
        #expect(WakeLog.capacity == 200)
        for second in 0..<205 {
            log.record(WakeLog.Entry(path: second.isMultiple(of: 2) ? .relay : .iCloud, received: now.addingTimeInterval(Double(second))))
        }
        #expect(log.entries.count == WakeLog.capacity)
        #expect(log.entries.first?.received == now.addingTimeInterval(204))
        #expect(log.entries.last?.received == now.addingTimeInterval(5))
        #expect(log.latest(.iCloud)?.received == now.addingTimeInterval(203))
        #expect(log.latest(.relay)?.received == now.addingTimeInterval(204))
    }

    @Test func updatesAnEntryByID() throws {
        var log = WakeLog()
        let entry = WakeLog.Entry(path: .iCloud, received: now)
        log.record(entry)
        log.record(WakeLog.Entry(path: .relay, received: now))
        log.update(entry.id) { $0.outcome = .synced }
        #expect(log.latest(.iCloud)?.outcome == .synced)
        #expect(log.latest(.relay)?.outcome == nil)
        let decoded = try JSONDecoder().decode(WakeLog.self, from: JSONEncoder().encode(log))
        #expect(decoded == log)
    }

    @Test func latencyIsKnownOnlyWithASendTimeAndNeverNegative() {
        #expect(WakeLog.Entry(path: .iCloud, received: now).latency == nil)
        #expect(WakeLog.Entry(path: .relay, received: now, sent: now.addingTimeInterval(-3)).latency == 3)
        #expect(WakeLog.Entry(path: .relay, received: now, sent: now.addingTimeInterval(2)).latency == 0)
    }

    @Test func readsTheRelaysPush() {
        let payload: [AnyHashable: Any] = ["aps": ["content-available": 1],
                                           "healthpane": ["source": "relay", "sentAt": 1_799_999_990]]
        let entry = WakeLog.relayEntry(from: payload, received: now)
        #expect(entry?.path == .relay)
        #expect(entry?.latency == 10)

        let fractional: [AnyHashable: Any] = ["healthpane": ["source": "relay", "sentAt": 1_799_999_998.5]]
        #expect(WakeLog.relayEntry(from: fractional, received: now)?.latency == 1.5)

        let undated: [AnyHashable: Any] = ["healthpane": ["source": "relay"]]
        #expect(WakeLog.relayEntry(from: undated, received: now)?.sent == nil)
    }

    @Test func ignoresOtherPushes() {
        #expect(WakeLog.relayEntry(from: ["aps": ["content-available": 1]], received: now) == nil)
        #expect(WakeLog.relayEntry(from: ["healthpane": ["source": "other"]], received: now) == nil)
    }
}

#if canImport(CloudKit) && os(macOS)
@Suite struct CloudKitWakeTests {
    /// The test runner has no iCloud entitlement, like every unsigned build. Creating a container there
    /// stops the process with a trap, so reaching the `#expect` at all proves the guard ran first.
    @Test func anUnsignedBuildReportsICloudUnavailableInsteadOfCrashing() async {
        await #expect(throws: CloudKitWake.Unavailable.self) { try await CloudKitWake.wake() }
        await #expect(throws: CloudKitWake.Unavailable.self) { try await CloudKitWake.prepareToBeWoken() }
        #expect(await CloudKitWake.requestedAt() == nil)
    }

    @Test func otherPushesAreNotICloudWakes() {
        let relayPush: [AnyHashable: Any] = ["aps": ["content-available": 1], "healthpane": ["source": "relay"]]
        #expect(CloudKitWake.isWake(relayPush) == false)
    }

    @Test func theContainerComesFromTheAppsInfoPlist() {
        #expect(CloudKitWake.container(in: ["HealthPaneCloudContainer": "iCloud.com.example.HealthPane"]) == "iCloud.com.example.HealthPane")
        #expect(CloudKitWake.container(in: nil) == nil)
        #expect(CloudKitWake.container(in: [:]) == nil)
        #expect(CloudKitWake.container(in: ["HealthPaneCloudContainer": ""]) == nil)
        #expect(CloudKitWake.container(in: ["HealthPaneCloudContainer": "iCloud."]) == nil)
        #expect(CloudKitWake.container(in: ["HealthPaneCloudContainer": "com.example.HealthPane"]) == nil)
        #expect(CloudKitWake.container(in: ["HealthPaneCloudContainer": 1]) == nil)
    }

    /// The code reads the container's name from the Info.plist, and the entitlement is what grants it. Named
    /// differently, every wake would fail as a container the app may not use. Read from the files the apps are built with.
    @Test func eachAppNamesTheContainerItsEntitlementGrants() throws {
        let apps = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Apps")
        func plist(_ path: String) throws -> [String: Any] {
            let data = try Data(contentsOf: apps.appendingPathComponent(path))
            return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        }
        for (info, entitlements) in [("Receiver/Info.plist", "Receiver/HealthPaneReceiver.entitlements"),
                                     ("iPhone/Info.plist", "iPhone/HealthPane.entitlements")] {
            let named = try #require(CloudKitWake.container(in: try plist(info)), "\(info) names a container")
            let granted = try plist(entitlements)["com.apple.developer.icloud-container-identifiers"] as? [String]
            #expect(granted == [named], "\(info) and \(entitlements) name the same container")
        }
    }
}
#endif

@Test func wakeUpsAreSetUpOnlyInTheForegroundAndWhenSomethingChanged() {
    let token = Data([1, 2, 3]), newToken = Data([4, 5, 6])
    let all = Set(WakePath.allCases)
    // A launch in the background (HealthKit or a push) doesn't set up.
    #expect(!WakeSetupPolicy.needsSetUp(inForeground: false, ready: [], token: token, registeredToken: nil))
    // No token yet: nothing to set up with.
    #expect(!WakeSetupPolicy.needsSetUp(inForeground: true, ready: [], token: nil, registeredToken: nil))
    #expect(WakeSetupPolicy.needsSetUp(inForeground: true, ready: [], token: token, registeredToken: nil))
    #expect(WakeSetupPolicy.needsSetUp(inForeground: true, ready: [.iCloud], token: token, registeredToken: token))
    #expect(!WakeSetupPolicy.needsSetUp(inForeground: true, ready: all, token: token, registeredToken: token))
    // iOS changed the token while the app was in the background: the relay must get the new one.
    #expect(WakeSetupPolicy.needsSetUp(inForeground: true, ready: all, token: newToken, registeredToken: token))
}

/// A relay that holds the first registration until the test lets it go, standing in for a slow network.
@MainActor private final class SlowRelay {
    var token = Data([1])
    var registered: [Data] = []
    var heldFirst: CheckedContinuation<Void, Never>?

    func setUp() async {
        let token = token
        if registered.isEmpty, heldFirst == nil { await withCheckedContinuation { heldFirst = $0 } }
        registered.append(token)
    }
}

/// iOS hands over a new push token while the setup for the old one is still waiting on the network.
/// The new token must reach the relay after the old one, or the relay keeps pushing to the old one.
/// The time limit is there because the waits would hang, not fail, if the order broke.
@MainActor @Test(.timeLimit(.minutes(1))) func aSetUpRequestedWhileOneRunsRunsAfterItWithTheLatestToken() async {
    let queue = WakeSetupQueue(), relay = SlowRelay()
    queue.request(relay.setUp)
    while relay.heldFirst == nil { await Task.yield() }

    relay.token = Data([2])
    queue.request(relay.setUp)
    queue.request(relay.setUp)
    relay.heldFirst?.resume()

    while relay.registered.count < 2 { await Task.yield() }
    for _ in 0..<100 { await Task.yield() }
    // The two later requests ran as one setup, after the first.
    #expect(relay.registered == [Data([1]), Data([2])])
}
