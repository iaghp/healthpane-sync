#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
@testable import HealthPaneRelay
import HealthPaneSecurity
import Hummingbird
import HummingbirdTesting
import Testing

/// Stands in for Apple's push service: records each push and gives the same answer to all of them.
final class FakeAPNs: @unchecked Sendable {
    struct Push: Hashable {
        var token: String
        var environment: PushEnvironment
    }

    private let lock = NSLock()
    private var sent: [Push] = []
    private let reply: APNs.Reply

    init(reply: APNs.Reply = APNs.Reply(status: 200)) {
        self.reply = reply
    }

    var pushes: [Push] { lock.withLock { sent } }

    var send: APNs.Send {
        { token, environment in
            self.lock.withLock { self.sent.append(Push(token: token, environment: environment)) }
            return self.reply
        }
    }
}

let pushTokenA = String(repeating: "ab", count: 32)
let pushTokenB = String(repeating: "cd", count: 32)

extension TestClientProtocol {
    func putPushToken(_ f: Fixture, _ token: String, environment: String = "production", using bearerToken: String) async throws
        -> HTTPResponse.Status
    {
        try await execute(uri: "\(f.datasetPath)/push-token", method: .put, headers: bearer(bearerToken),
                          body: json(["token": token, "environment": environment])).status
    }

    func wake(_ f: Fixture, using bearerToken: String? = nil) async throws -> HTTPResponse.Status {
        try await execute(uri: "\(f.datasetPath)/wake", method: .post, headers: bearer(bearerToken ?? f.macToken)).status
    }

    /// Registers another phone in the fixture's dataset and returns its relay token.
    func registerSecondPhone(_ f: Fixture, id: UUID = UUID()) async throws -> String {
        let token = RelayToken.generate()
        try await register(f, device: id, role: "phone", tokenHash: RelayToken.hash(token), using: f.macToken)
        return token
    }
}

// MARK: Registering push tokens

@Test func onlyAPhoneRegistersAPushTokenAndOnlyForItself() async throws {
    let f = Fixture(), apns = FakeAPNs()
    try await withRelay(sendPush: apns.send) { client in
        try await client.registerPhoneAndMac(f)
        let secondPhone = try await client.registerSecondPhone(f)
        #expect(try await client.putPushToken(f, pushTokenA, using: f.macToken) == .forbidden)
        #expect(try await client.putPushToken(f, pushTokenA, using: setupToken) == .unauthorized)

        // Each phone's token is saved for that phone. A new one replaces only its own.
        #expect(try await client.putPushToken(f, pushTokenA, using: f.phoneToken) == .noContent)
        #expect(try await client.putPushToken(f, pushTokenB, environment: "development", using: secondPhone) == .noContent)
        let replacement = String(repeating: "ef", count: 32)
        #expect(try await client.putPushToken(f, replacement, using: f.phoneToken) == .noContent)

        #expect(try await client.wake(f) == .noContent)
        #expect(Set(apns.pushes) == [.init(token: replacement, environment: .production), .init(token: pushTokenB, environment: .development)])
    }
}

@Test func refusesPushTokensThatAreNotPlainHex() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        // The token goes into the path of the request to Apple.
        for token in ["", "abc", pushTokenA.uppercased(), "../../3/device/ab", String(repeating: "ab", count: 201)] {
            #expect(try await client.putPushToken(f, token, using: f.phoneToken) == .badRequest)
        }
        #expect(try await client.putPushToken(f, pushTokenA, environment: "staging", using: f.phoneToken) == .badRequest)
    }
}

// MARK: Waking

@Test func onlyAMacWakesThePhone() async throws {
    let f = Fixture(), apns = FakeAPNs()
    try await withRelay(sendPush: apns.send) { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.putPushToken(f, pushTokenA, using: f.phoneToken)
        #expect(try await client.wake(f, using: f.phoneToken) == .forbidden)
        #expect(try await client.wake(f, using: setupToken) == .unauthorized)
        #expect(apns.pushes.isEmpty)
    }
}

@Test func wakeAnswers501WithoutAPushKey() async throws {
    let f = Fixture()
    try await withRelay { client in
        try await client.registerPhoneAndMac(f)
        // The phone's token is still saved, ready for when the operator adds a key.
        #expect(try await client.putPushToken(f, pushTokenA, using: f.phoneToken) == .noContent)
        #expect(try await client.wake(f) == .notImplemented)
    }
}

@Test func wakeSendsEachPhoneWithATokenOnePush() async throws {
    let f = Fixture(), other = Fixture(), apns = FakeAPNs()
    try await withRelay(sendPush: apns.send) { client in
        try await client.registerPhoneAndMac(f)
        let secondPhone = try await client.registerSecondPhone(f)
        _ = try await client.registerSecondPhone(f)  // never registers a push token
        try await client.registerPhoneAndMac(other)
        _ = try await client.putPushToken(f, pushTokenA, environment: "production", using: f.phoneToken)
        _ = try await client.putPushToken(f, pushTokenB, environment: "development", using: secondPhone)
        _ = try await client.putPushToken(other, String(repeating: "99", count: 32), using: other.phoneToken)

        #expect(try await client.wake(f) == .noContent)
        #expect(apns.pushes.count == 2)
        #expect(Set(apns.pushes) == [.init(token: pushTokenA, environment: .production), .init(token: pushTokenB, environment: .development)])
    }
}

@Test func wakesAreLimitedToOneAMinutePerDataset() async throws {
    let f = Fixture(), other = Fixture(), apns = FakeAPNs(), clock = TestClock()
    try await withRelay(clock: clock, sendPush: apns.send) { client in
        try await client.registerPhoneAndMac(f)
        try await client.registerPhoneAndMac(other)
        _ = try await client.putPushToken(f, pushTokenA, using: f.phoneToken)
        _ = try await client.putPushToken(other, pushTokenB, using: other.phoneToken)

        #expect(try await client.wake(f) == .noContent)
        clock.advance(by: 59)
        #expect(try await client.wake(f) == .tooManyRequests)
        #expect(try await client.wake(other) == .noContent)
        clock.advance(by: 1)
        #expect(try await client.wake(f) == .noContent)
        #expect(apns.pushes.count == 3)
    }
}

@Test(arguments: [
    (410, "Unregistered", true),
    (410, "ExpiredToken", true),
    (400, "BadDeviceToken", true),
    // The relay's own topic or key is wrong, not the phone's token.
    (400, "DeviceTokenNotForTopic", false),
    (403, "InvalidProviderToken", false),
])
func deadPushTokensAreForgotten(status: Int, reason: String, forgotten: Bool) async throws {
    let f = Fixture(), apns = FakeAPNs(reply: .init(status: status, reason: reason)), clock = TestClock()
    try await withRelay(clock: clock, sendPush: apns.send) { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.putPushToken(f, pushTokenA, using: f.phoneToken)
        // Apple accepted nothing, so the Mac mustn't count it as sent.
        #expect(try await client.wake(f) == .badGateway)
        clock.advance(by: 60)
        #expect(try await client.wake(f) == (forgotten ? .conflict : .badGateway))
        #expect(apns.pushes.count == (forgotten ? 1 : 2))
    }
}

@Test func revokingAPhoneForgetsItsPushToken() async throws {
    let f = Fixture(), apns = FakeAPNs()
    try await withRelay(sendPush: apns.send) { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.putPushToken(f, pushTokenA, using: f.phoneToken)
        try await client.execute(uri: "\(f.datasetPath)/devices/\(f.phone.deviceID.uuidString)", method: .delete,
                                 headers: bearer(f.macToken)) { #expect($0.status == .noContent) }
        // Even if the same phone comes back, its old token is gone.
        try await client.register(f, device: f.phone.deviceID, role: "phone", tokenHash: RelayToken.hash(f.phoneToken), using: f.macToken)
        #expect(try await client.wake(f) == .conflict)
        #expect(apns.pushes.isEmpty)
    }
}

// MARK: Apple's push service

let keyID = "KEYID12345"
let teamID = "TEAMID1234"

@Test func providerTokenIsReusedForFiftyMinutesThenRenewed() async throws {
    let key = P256.Signing.PrivateKey()
    let provider = ProviderToken(key: key, keyID: keyID, teamID: teamID)
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    let first = try await provider.token(at: start)
    #expect(try await provider.token(at: start + 49 * 60) == first)
    let renewed = try await provider.token(at: start + 50 * 60)
    #expect(renewed != first)
    #expect(try await provider.token(at: start + 99 * 60) == renewed)

    // Each is a JWT in Apple's format, signed with the key.
    for (token, issuedAt) in [(first, start), (renewed, start + 50 * 60)] {
        let parts = token.split(separator: ".").map(String.init)
        try #require(parts.count == 3)
        #expect(try JSONDecoder().decode([String: String].self, from: base64URLDecoded(parts[0])) == ["alg": "ES256", "kid": keyID])
        #expect(try JSONDecoder().decode(Claims.self, from: base64URLDecoded(parts[1])) == Claims(iss: teamID, iat: Int(issuedAt.timeIntervalSince1970)))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: base64URLDecoded(parts[2]))
        #expect(key.publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
    }
}

@Test(arguments: [(PushEnvironment.development, "api.sandbox.push.apple.com"), (.production, "api.push.apple.com")])
func pushRequestFollowsApplesFormat(environment: PushEnvironment, host: String) async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let configuration = APNsConfiguration(key: P256.Signing.PrivateKey(), keyID: keyID, teamID: teamID, topic: "com.example.HealthPane.iPhone")
    let request = try await APNs(configuration, now: { now }).request(deviceToken: pushTokenA, environment: environment)

    #expect(request.url == "https://\(host)/3/device/\(pushTokenA)")
    #expect(request.method == .POST)
    #expect(request.headers["apns-push-type"] == ["background"])
    #expect(request.headers["apns-priority"] == ["5"])
    #expect(request.headers["apns-topic"] == ["com.example.HealthPane.iPhone"])
    #expect(request.headers["apns-expiration"] == ["1800000300"])
    #expect(request.headers["authorization"].first?.hasPrefix("bearer ey") == true)

    var body = Data()
    for try await buffer in try #require(request.body) { body.append(contentsOf: buffer.readableBytesView) }
    let payload = try #require(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
    #expect(payload == ["aps": ["content-available": 1], "healthpane": ["source": "relay", "sentAt": 1_800_000_000]] as NSDictionary)
}

@Test func pushKeyNeedsAllFourSettingsOrNone() throws {
    let key = P256.Signing.PrivateKey()
    let keyFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).p8")
    try key.pemRepresentation.write(to: keyFile, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: keyFile) }
    let all = ["RELAY_APNS_KEY_FILE": keyFile.path, "RELAY_APNS_KEY_ID": keyID, "RELAY_APNS_TEAM_ID": teamID, "RELAY_APNS_TOPIC": "com.example.app"]

    #expect(try APNsConfiguration.fromEnvironment([:]) == nil)
    // Docker Compose passes unset variables on as empty.
    #expect(try APNsConfiguration.fromEnvironment(all.mapValues { _ in "" }) == nil)

    let loaded = try #require(try APNsConfiguration.fromEnvironment(all))
    #expect(loaded.key.publicKey.rawRepresentation == key.publicKey.rawRepresentation)
    #expect([loaded.keyID, loaded.teamID, loaded.topic] == [keyID, teamID, "com.example.app"])

    let partial = #expect(throws: ConfigurationError.self) {
        try APNsConfiguration.fromEnvironment(all.merging(["RELAY_APNS_KEY_FILE": "", "RELAY_APNS_TEAM_ID": ""]) { $1 })
    }
    #expect(partial?.description.hasSuffix("Missing: RELAY_APNS_KEY_FILE, RELAY_APNS_TEAM_ID.") == true)
    #expect(throws: ConfigurationError.self) {
        try APNsConfiguration.fromEnvironment(all.merging(["RELAY_APNS_KEY_FILE": "/nonexistent/key.p8"]) { $1 })
    }
    try "not a key".write(to: keyFile, atomically: true, encoding: .utf8)
    #expect(throws: ConfigurationError.self) { try APNsConfiguration.fromEnvironment(all) }
}

private struct Claims: Decodable, Equatable {
    var iss: String
    var iat: Int
}

private func base64URLDecoded(_ text: String) throws -> Data {
    var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    return try #require(Data(base64Encoded: base64))
}

/// Apple's "dead token" answer can arrive after the phone has already sent a new token. Only the dead one goes.
@Test func forgettingADeadTokenKeepsANewerOne() async throws {
    let store = try await RelayStore.open(path: nil, retention: 86_400)
    let dataset = UUID().uuidString, phone = UUID().uuidString
    try await store.register(dataset: dataset, device: phone, role: .phone, tokenHash: "hash")
    _ = try await store.setPushToken(dataset: dataset, device: phone, token: pushTokenA, environment: .production)
    let dead = try #require(try await store.pushTokens(dataset: dataset).first)
    _ = try await store.setPushToken(dataset: dataset, device: phone, token: pushTokenB, environment: .production)
    try await store.removePushToken(dead, dataset: dataset)
    #expect(try await store.pushTokens(dataset: dataset).map(\.token) == [pushTokenB])
    try await store.close()
}

/// A phone removed between authenticating its push-token request and the write leaves nothing behind,
/// and a token row without a registered phone is never woken.
@Test func pushTokensBelongOnlyToRegisteredPhones() async throws {
    let store = try await RelayStore.open(path: nil, retention: 86_400)
    let dataset = UUID().uuidString, phone = UUID().uuidString
    #expect(try await store.setPushToken(dataset: dataset, device: phone, token: pushTokenA, environment: .production) == false)
    try await store.register(dataset: dataset, device: phone, role: .phone, tokenHash: "hash")
    #expect(try await store.setPushToken(dataset: dataset, device: phone, token: pushTokenA, environment: .production))
    #expect(try await store.pushTokens(dataset: dataset).count == 1)
    try await store.remove(dataset: dataset, device: phone)
    #expect(try await store.setPushToken(dataset: dataset, device: phone, token: pushTokenB, environment: .production) == false)
    #expect(try await store.pushTokens(dataset: dataset).isEmpty)
    try await store.close()
}

/// With no phone signed up there's nothing to send, and the attempt doesn't use up the minute.
@Test func wakingWithNoPhoneAnswers409AndDoesNotWait() async throws {
    let f = Fixture(), apns = FakeAPNs()
    try await withRelay(sendPush: apns.send) { client in
        try await client.registerPhoneAndMac(f)
        #expect(try await client.wake(f) == .conflict)
        _ = try await client.putPushToken(f, pushTokenA, using: f.phoneToken)
        #expect(try await client.wake(f) == .noContent)
        #expect(apns.pushes.count == 1)
    }
}

/// A wake Apple refused spent no push, so it mustn't hold the next one back; an accepted one still does.
@Test func onlyAnAcceptedWakeHoldsTheNextOneBack() async throws {
    let f = Fixture(), refusing = FakeAPNs(reply: .init(status: 500, reason: "InternalServerError")), clock = TestClock()
    try await withRelay(clock: clock, sendPush: refusing.send) { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.putPushToken(f, pushTokenA, using: f.phoneToken)
        #expect(try await client.wake(f) == .badGateway)
        clock.advance(by: 5)
        #expect(try await client.wake(f) == .badGateway, "retried at once, not 429")
        #expect(refusing.pushes.count == 2)
    }
    let accepting = FakeAPNs()
    try await withRelay(clock: clock, sendPush: accepting.send) { client in
        try await client.registerPhoneAndMac(f)
        _ = try await client.putPushToken(f, pushTokenA, using: f.phoneToken)
        #expect(try await client.wake(f) == .noContent)
        clock.advance(by: 5)
        #expect(try await client.wake(f) == .tooManyRequests)
    }
}
