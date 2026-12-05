#if canImport(Security)
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Security

/// Items stay on this device (`ThisDeviceOnly`): they aren't synced through iCloud Keychain, and a backup can't
/// restore them onto another device. They are readable after the first unlock, so a background sync can send.
public enum Keychain {
    public struct Failure: Error, Equatable {
        public let status: OSStatus
    }

    /// HealthPane Receiver sets a distinct service name so its keys stay isolated from HealthPane for Mac
    /// in the shared macOS keychain.
    public static let service = service(in: Bundle.main.infoDictionary)

    static func service(in info: [String: Any]?) -> String {
        guard let name = info?["HealthPaneKeychainService"] as? String, !name.isEmpty else { return "HealthPane" }
        return name
    }

    public static func data(for account: String) throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return result as? Data
    }

    public static func set(_ data: Data, for account: String) throws {
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(baseQuery(account) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = baseQuery(account)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    public static func remove(_ account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }

    private static func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

public struct DeviceIdentity: Sendable {
    public let signer: SoftwareSigner
    public let agreementKey: P256.KeyAgreement.PrivateKey

    public var deviceID: UUID { signer.deviceID }

    /// An identity for one run, kept nowhere: what a demo uses, so it never opens the real keys.
    public static func ephemeral() -> DeviceIdentity {
        DeviceIdentity(signer: SoftwareSigner(deviceID: UUID()), agreementKey: P256.KeyAgreement.PrivateKey())
    }

    public static func loadOrCreate() throws -> DeviceIdentity {
        if let id = try Keychain.data(for: "device.id").flatMap({ UUID(uuidString: String(decoding: $0, as: UTF8.self)) }),
           let signing = try Keychain.data(for: "device.signing"),
           let agreement = try Keychain.data(for: "device.agreement") {
            return DeviceIdentity(
                signer: try SoftwareSigner(deviceID: id, rawRepresentation: signing),
                agreementKey: try P256.KeyAgreement.PrivateKey(rawRepresentation: agreement)
            )
        }
        let identity = DeviceIdentity(signer: SoftwareSigner(deviceID: UUID()), agreementKey: P256.KeyAgreement.PrivateKey())
        try Keychain.set(identity.signer.rawRepresentation, for: "device.signing")
        try Keychain.set(identity.agreementKey.rawRepresentation, for: "device.agreement")
        // The ID goes last: it is what marks the identity as complete.
        try Keychain.set(Data(identity.deviceID.uuidString.utf8), for: "device.id")
        return identity
    }
}

extension KEMKey {
    /// Stored separately from `DeviceIdentity` so only receiving devices create one and existing installs
    /// generate one on upgrade.
    public static func loadOrCreate() throws -> KEMKey? {
        guard isAvailable else { return nil }
        if let saved = try Keychain.data(for: "device.kem") { return try KEMKey(rawRepresentation: saved) }
        let key = try generate()
        try Keychain.set(key.rawRepresentation, for: "device.kem")
        return key
    }
}
#endif
