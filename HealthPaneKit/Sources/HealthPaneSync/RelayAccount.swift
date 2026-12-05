import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HealthPaneSecurity

/// The Mac signs up with the relay's setup token, then registers the paired phone's token hash.
/// The phone makes its own token during pairing and only ever sends its hash. See docs/relay.md.
public struct RelayAccount: Codable, Sendable, Equatable {
    public var url: URL
    public var datasetID: UUID
    public var deviceID: UUID
    /// Secret: keep it in the Keychain, never in a file.
    public var token: String

    public init(url: URL, datasetID: UUID, deviceID: UUID, token: String) {
        self.url = url
        self.datasetID = datasetID
        self.deviceID = deviceID
        self.token = token
    }

    public var transport: RelayTransport {
        RelayTransport(baseURL: url, datasetID: datasetID, token: token)
    }

    /// Running it again replaces this device's token, so it also recovers a lost one.
    public static func signUp(
        url: URL,
        setupToken: String,
        datasetID: UUID,
        deviceID: UUID,
        role: RelayTransport.DeviceRole,
        session: URLSession = .shared
    ) async throws -> RelayAccount {
        let token = RelayToken.generate()
        let setup = RelayTransport(baseURL: url, datasetID: datasetID, token: setupToken, session: session)
        try await setup.registerDevice(deviceID, role: role, tokenHash: RelayToken.hash(token))
        return RelayAccount(url: url, datasetID: datasetID, deviceID: deviceID, token: token)
    }
}

#if canImport(Security)
extension RelayAccount {
    static let keychainAccount = "relay.account"

    public static func load() throws -> RelayAccount? {
        try Keychain.data(for: keychainAccount).map { try JSONDecoder().decode(RelayAccount.self, from: $0) }
    }

    public func save() throws {
        try Keychain.set(JSONEncoder().encode(self), for: Self.keychainAccount)
    }

    public static func remove() throws {
        try Keychain.remove(keychainAccount)
    }
}
#endif
