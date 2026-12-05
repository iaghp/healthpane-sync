#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A dataset key sealed to one device's agreement key, so only that device can open it. See docs/devices.md.
public struct KeyGrant: Codable, Sendable, Equatable {
    public var version: UInt32
    public var encapsulated: Data
    public var sealed: Data
    /// ID of the `DeliverySecret` used beside the agreement key. `nil` for a device paired before version 3 codes.
    public var secret: Data?
    /// ML-KEM ciphertext mixed into the delivery secret, or `nil` when ML-KEM was not used.
    public var kem: Data?

    /// Binds the grant to one device, dataset and key version, so it can't be moved to another of them.
    static func info(deviceID: UUID, datasetID: UUID, version: UInt32) -> Data {
        var info = Data("HealthPane key v1".utf8)
        info.append(uuid: deviceID)
        info.append(uuid: datasetID)
        info.append(bigEndian: version)
        return info
    }

    public init(sealing key: DatasetKey, to agreementKey: P256.KeyAgreement.PublicKey, deviceID: UUID, datasetID: UUID,
                secret: DeliverySecret? = nil, kemKey: Data? = nil) throws {
        let info = Self.info(deviceID: deviceID, datasetID: datasetID, version: key.version)
        var secret = secret
        if let plain = secret, let kemKey {
            let agreed = try KEMKey.encapsulate(to: kemKey)
            secret = plain.mixed(with: agreed.secret, ciphertext: agreed.ciphertext)
            kem = agreed.ciphertext
        }
        var sender = if let secret {
            try HPKE.Sender(recipientKey: agreementKey, ciphersuite: PairingRequest.ciphersuite, info: info,
                            presharedKey: secret.key, presharedKeyIdentifier: secret.id)
        } else {
            try HPKE.Sender(recipientKey: agreementKey, ciphersuite: PairingRequest.ciphersuite, info: info)
        }
        self.secret = secret?.id
        sealed = try sender.seal(key.rawRepresentation)
        encapsulated = sender.encapsulatedKey
        version = key.version
    }

    public func open(with agreementKey: P256.KeyAgreement.PrivateKey, deviceID: UUID, datasetID: UUID,
                     secrets: [DeliverySecret] = [], kemKey: KEMKey? = nil) throws -> DatasetKey {
        let info = Self.info(deviceID: deviceID, datasetID: datasetID, version: version)
        var recipient: HPKE.Recipient
        if let secret {
            guard var held = secrets.first(where: { $0.id == secret }) else { throw PairingError.keyUnsealFailed }
            if let kem {
                guard let kemKey else { throw PairingError.keyUnsealFailed }
                held = held.mixed(with: try kemKey.decapsulate(kem), ciphertext: kem)
            }
            recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: PairingRequest.ciphersuite, info: info,
                                           encapsulatedKey: encapsulated, presharedKey: held.key, presharedKeyIdentifier: held.id)
        } else {
            recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: PairingRequest.ciphersuite, info: info,
                                           encapsulatedKey: encapsulated)
        }
        return try DatasetKey(version: version, rawRepresentation: recipient.open(sealed))
    }
}

/// The iPhone's list of the devices that receive its dataset, sent to all of them whenever it changes.
/// It travels inside a batch, so it is sealed with the dataset key and signed by the iPhone. See docs/devices.md.
public struct Roster: Codable, Sendable, Equatable {
    public struct Device: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var kind: DeviceKind
        /// Compressed P-256 keys from the device's pairing code.
        public var signingKey: Data
        public var agreementKey: Data
        public var keys: [KeyGrant]
        /// Paired beside other devices, so it copies the history from them rather than the iPhone sending it all again.
        /// Left out of the JSON otherwise.
        public var copiesHistory: Bool?
    }

    /// Goes up by one with each change. A receiver applies only a roster newer than the one it holds.
    public var revision: UInt64
    /// The key the iPhone seals with from this roster on.
    public var keyVersion: UInt32
    public var devices: [Device]
    /// Every device that was forgotten, so receivers can revoke it on the relay.
    public var removed: [UUID]

    /// Throws `missingDeliverySecret` for a version 3+ device without its secret, rather than seal to the agreement key alone.
    public init(revision: UInt64, datasetID: UUID, keys: [DatasetKey], devices: [PairingInvitation], removed: [UUID],
                copying: Set<UUID> = [], secrets: [UUID: DeliverySecret] = [:], kemKeys: [UUID: Data] = [:]) throws {
        self.revision = revision
        keyVersion = keys.map(\.version).max() ?? 1
        self.removed = removed
        self.devices = try devices.map { device in
            let secret = secrets[device.macID] ?? device.deliverySecret
            guard secret != nil || device.version < 3 else { throw PairingError.missingDeliverySecret(device.macID) }
            let kemKey = kemKeys[device.macID]
            if let kemKey { guard KEMKey.hash(of: kemKey) == device.kemKeyHash else { throw PairingError.badCode } }
            return Device(id: device.macID, name: device.name, kind: device.kind,
                   signingKey: device.macSigningKey.compressedRepresentation,
                   agreementKey: device.macAgreementKey.compressedRepresentation,
                   keys: try keys.map {
                       try KeyGrant(sealing: $0, to: device.macAgreementKey, deviceID: device.macID, datasetID: datasetID,
                                    secret: secret, kemKey: kemKey)
                   },
                   copiesHistory: copying.contains(device.macID) ? true : nil)
        }
    }

    public func isNewer(than current: Roster?) -> Bool {
        revision > (current?.revision ?? 0)
    }

    public func keys(for deviceID: UUID, agreementKey: P256.KeyAgreement.PrivateKey, datasetID: UUID,
                     secrets: [DeliverySecret] = [], kemKey: KEMKey? = nil) throws -> [DatasetKey] {
        try (devices.first { $0.id == deviceID }?.keys ?? []).map {
            try $0.open(with: agreementKey, deviceID: deviceID, datasetID: datasetID, secrets: secrets, kemKey: kemKey)
        }
    }
}

extension Keyring {
    /// Adds the dataset keys `roster` holds for `deviceID`. Returns whether any was new. Keys are only ever added: an
    /// older roster can't take one away, and the newest key may still be needed for envelopes sealed before a rotation.
    public mutating func add(keysFrom roster: Roster, for deviceID: UUID, agreementKey: P256.KeyAgreement.PrivateKey,
                             kemKey: KEMKey? = nil) throws -> Bool {
        var added = false
        for key in try roster.keys(for: deviceID, agreementKey: agreementKey, datasetID: datasetID, secrets: deliverySecrets,
                                   kemKey: kemKey)
            where datasetKeys[key.version] == nil {
            datasetKeys[key.version] = key
            added = true
        }
        return added
    }
}
