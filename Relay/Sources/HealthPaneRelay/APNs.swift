#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import AsyncHTTPClient
import Foundation

/// Which Apple push service a device token belongs to. Builds run from Xcode get `development` tokens;
/// TestFlight and App Store builds get `production` ones. Each works only with its own server.
public enum PushEnvironment: String, Codable, Sendable {
    case development
    case production

    var host: String {
        switch self {
        case .development: "api.sandbox.push.apple.com"
        case .production: "api.push.apple.com"
        }
    }
}

public struct APNsConfiguration: Sendable {
    public var key: P256.Signing.PrivateKey
    public var keyID: String
    public var teamID: String
    /// The iPhone app's bundle ID. It comes from the operator, never from a phone.
    public var topic: String

    public init(key: P256.Signing.PrivateKey, keyID: String, teamID: String, topic: String) {
        self.key = key
        self.keyID = keyID
        self.teamID = teamID
        self.topic = topic
    }

    static let variables = ["RELAY_APNS_KEY_FILE", "RELAY_APNS_KEY_ID", "RELAY_APNS_TEAM_ID", "RELAY_APNS_TOPIC"]

    /// Reads the four `RELAY_APNS_*` variables: all four turn waking on, none leaves it off. An empty
    /// value counts as unset, because Docker Compose passes unset ones on as empty. Some but not all is a
    /// mistake worth refusing to start over, and so is a key file that can't be read.
    public static func fromEnvironment(_ environment: [String: String]) throws -> APNsConfiguration? {
        func value(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
        switch (value(variables[0]), value(variables[1]), value(variables[2]), value(variables[3])) {
        case (nil, nil, nil, nil):
            return nil
        case let (path?, keyID?, teamID?, topic?):
            guard let pem = try? String(contentsOfFile: path, encoding: .utf8) else {
                throw ConfigurationError(
                    "Can't read the Apple push key at \(path). Check that RELAY_APNS_KEY_FILE (in .env, for Docker) is the full path to the .p8 file, and that the file is readable by everyone (chmod 644)."
                )
            }
            guard let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else {
                throw ConfigurationError("\(path) isn't an Apple push key. Use the .p8 file from the Apple Developer portal.")
            }
            return APNsConfiguration(key: key, keyID: keyID, teamID: teamID, topic: topic)
        default:
            let missing = variables.filter { value($0) == nil }
            throw ConfigurationError(
                "To wake the iPhone, set all four of \(variables.joined(separator: ", ")), or none. Missing: \(missing.joined(separator: ", "))."
            )
        }
    }
}

public struct ConfigurationError: Error, CustomStringConvertible {
    public var description: String

    init(_ description: String) {
        self.description = description
    }
}

/// A push says only "sync now". It never carries Health data, which the relay doesn't have anyway.
public struct APNs: Sendable {
    /// Sends one silent push to a device token and returns Apple's answer. `Relay.router` takes one of
    /// these rather than an `APNs`, so tests can run without the network.
    public typealias Send = @Sendable (_ deviceToken: String, _ environment: PushEnvironment) async throws -> Reply

    public struct Reply: Equatable, Sendable {
        public var status: Int
        public var reason: String?

        public init(status: Int, reason: String? = nil) {
            self.status = status
            self.reason = reason
        }

        /// The token will never work again, so the relay forgets it: the app was deleted or the token
        /// expired (410), or it isn't a token for this server (`BadDeviceToken`). The phone registers a
        /// fresh one on its next launch. Not on a 403 or `DeviceTokenNotForTopic`: those mean the relay's
        /// own key or topic is wrong, and forgetting would wipe every phone's token.
        var tokenIsDead: Bool {
            status == 410 || (status == 400 && reason == "BadDeviceToken")
        }
    }

    /// A wake that arrives later than this is no use, so Apple may drop it after.
    static let expiry: TimeInterval = 5 * 60

    let topic: String
    let providerToken: ProviderToken
    let now: @Sendable () -> Date

    public init(_ configuration: APNsConfiguration, now: @escaping @Sendable () -> Date = Date.init) {
        topic = configuration.topic
        providerToken = ProviderToken(key: configuration.key, keyID: configuration.keyID, teamID: configuration.teamID)
        self.now = now
    }

    public func send(deviceToken: String, environment: PushEnvironment) async throws -> Reply {
        // A short timeout, so an unreachable Apple doesn't keep the Mac's request hanging.
        let response = try await HTTPClient.shared.execute(
            try await request(deviceToken: deviceToken, environment: environment),
            timeout: .seconds(10)
        )
        let body = try await response.body.collect(upTo: 4096)
        let error = try? JSONDecoder().decode(ErrorBody.self, from: Data(body.readableBytesView))
        return Reply(status: Int(response.status.code), reason: error?.reason)
    }

    func request(deviceToken: String, environment: PushEnvironment) async throws -> HTTPClientRequest {
        let now = now()
        var request = HTTPClientRequest(url: "https://\(environment.host)/3/device/\(deviceToken)")
        request.method = .POST
        request.headers.add(name: "authorization", value: "bearer \(try await providerToken.token(at: now))")
        request.headers.add(name: "apns-push-type", value: "background")
        // Background pushes must use priority 5; 10 is an error.
        request.headers.add(name: "apns-priority", value: "5")
        request.headers.add(name: "apns-topic", value: topic)
        request.headers.add(name: "apns-expiration", value: String(Int(now.timeIntervalSince1970 + Self.expiry)))
        request.body = .bytes(Self.payload(sentAt: now))
        return request
    }

    /// `content-available` makes it silent: iOS wakes the app in the background without showing anything.
    static func payload(sentAt: Date) -> Data {
        Data(#"{"aps":{"content-available":1},"healthpane":{"source":"relay","sentAt":\#(Int(sentAt.timeIntervalSince1970))}}"#.utf8)
    }

    private struct ErrorBody: Decodable {
        var reason: String
    }
}

/// The signed token (a JWT) that authorizes each request to Apple. Apple rejects one older than an hour,
/// and throttles a provider that makes new ones more than every 20 minutes (`TooManyProviderTokenUpdates`),
/// so each is reused for 50 minutes.
actor ProviderToken {
    static let lifetime: TimeInterval = 50 * 60

    private let key: P256.Signing.PrivateKey
    private let keyID: String
    private let teamID: String
    private var cached: (token: String, issuedAt: Date)?

    init(key: P256.Signing.PrivateKey, keyID: String, teamID: String) {
        self.key = key
        self.keyID = keyID
        self.teamID = teamID
    }

    func token(at now: Date) throws -> String {
        if let cached, now.timeIntervalSince(cached.issuedAt) < Self.lifetime {
            return cached.token
        }
        let header = try JSONEncoder().encode(["alg": "ES256", "kid": keyID])
        let claims = try JSONEncoder().encode(Claims(iss: teamID, iat: Int(now.timeIntervalSince1970)))
        let signingInput = "\(Self.base64URL(header)).\(Self.base64URL(claims))"
        // JWTs carry the raw 64-byte r‖s form of the signature, not DER.
        let signature = try key.signature(for: Data(signingInput.utf8)).rawRepresentation
        let token = "\(signingInput).\(Self.base64URL(signature))"
        cached = (token, now)
        return token
    }

    private struct Claims: Encodable {
        var iss: String
        var iat: Int
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
