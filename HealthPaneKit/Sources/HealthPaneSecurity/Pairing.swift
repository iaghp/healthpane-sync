#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// One-time QR code pairing between an iPhone and a Mac. See docs/pairing.md.

public enum PairingError: Error, Equatable {
    case malformed(String)
    case unsupportedVersion(UInt8)
    case expired
    case alreadyUsed
    case badCode
    case wrongMac
    case badSignature
    case keyUnsealFailed
    /// The device requires a delivery secret that is no longer stored on this iPhone. Pair again.
    case missingDeliverySecret(UUID)
    /// This Mac still trusts an iPhone from a different dataset.
    case differentDataset
    /// Created by an older version of HealthPane that cannot open keys sealed by this version.
    case outdatedCode
    /// The code advertises an ML-KEM key and this device supports it, but no public key was provided.
    case missingKEMKey
}

public enum DeviceKind: UInt8, Sendable, Codable {
    case mac = 1, windows = 2, linux = 3, web = 4
}

/// - Version 2 adds device name and kind (version 1 defaults to "Mac").
/// - Version 3 indicates the receiver retains the code's delivery secret.
/// - Version 4 appends the optional ML-KEM public key hash and a signature over the preceding bytes.
///   New pairings require version 4.
public struct PairingInvitation: Sendable, Equatable {
    static let magic = Data("HPPI".utf8)
    static let currentVersion: UInt8 = 4
    /// The longest name a code carries, in UTF-8 bytes. Longer names are cut at a character boundary.
    static let maxNameBytes = 64
    public static let lifetime: TimeInterval = 5 * 60

    /// The version the code was made with, kept so a device paired with an older code is still sent keys it can open.
    public let version: UInt8
    public internal(set) var macID: UUID
    public internal(set) var macSigningKey: P256.Signing.PublicKey
    public internal(set) var macAgreementKey: P256.KeyAgreement.PublicKey
    /// Where the iPhone can reach the Mac: its Bonjour name (the Mac's ID), then a relay URL if one is set.
    public internal(set) var endpoints: [String]

    /// Never one over plain `http` outside the local network (`RelayToken.allows`).
    public var relayURL: URL? {
        endpoints.lazy.compactMap(URL.init(string:)).first { RelayToken.allows($0) }
    }

    /// The hosts this code sends to beyond the local network: its direct address and its relay. What someone asked
    /// to pair from a link is shown, since a link can name any host.
    public var destinations: [String] {
        [directAddress?.host, relayURL?.host].compactMap { $0 }
    }
    /// One-use secret. Only someone who scanned the code knows it.
    public internal(set) var secret: Data

    /// Delivery secret used alongside `macAgreementKey` to seal dataset keys. `nil` for pre-v3 codes or after `withoutSecret`.
    public var deliverySecret: DeliverySecret? {
        version >= 3 && secret.contains { $0 != 0 } ? DeliverySecret(codeSecret: secret, deviceID: macID) : nil
    }

    /// Returns a copy with the one-use secret zeroed for persistent storage; the derived `deliverySecret` lives in the Keychain.
    public var withoutSecret: PairingInvitation {
        var copy = self
        copy.secret = Data(count: secret.count)
        return copy
    }
    public internal(set) var expiresAt: Date
    public internal(set) var name: String
    public internal(set) var kind: DeviceKind
    /// SHA-256 hash of the device's 1,216-byte ML-KEM public key, if supported. The full key is fetched on connect and verified against this hash.
    public let kemKeyHash: Data?
    let signature: Data?
    /// Whether the code, as it was read, carried a valid signature by the signing key it names. Settled as the code
    /// is read, which is why nothing outside this module can change a code's fields afterwards.
    /// Whatever carried a
    /// link (a message, a clipboard that syncs) can change it on the way: take the hash of the ML-KEM key out so the
    /// iPhone pairs without it, or add an address of its own. It can't sign the result as the device that made the
    /// code, so the iPhone seals nothing to a code that isn't authentic. A first pairing still rests on the code
    /// itself: someone who replaces the signing key as well is the device, as far as the iPhone can tell.
    public let isAuthentic: Bool
    /// SHA-256 of the raw unsigned bytes as parsed or created. Bound into `hpkeInfo` instead of
    /// re-encoded fields (which normalize names) and excluding the signature (to avoid ECDSA malleability).
    let digest: Data

    public static func == (a: Self, b: Self) -> Bool {
        a.encoded == b.encoded
    }

    public var encoded: Data {
        Self.unsigned(version: version, macID: macID, macSigningKey: macSigningKey, macAgreementKey: macAgreementKey,
                      secret: secret, expiresAt: expiresAt, endpoints: endpoints, name: name, kind: kind, kemKeyHash: kemKeyHash)
            + (signature ?? Data())
    }

    /// Everything in a code but the signature at its end, which covers exactly these bytes.
    private static func unsigned(version: UInt8, macID: UUID, macSigningKey: P256.Signing.PublicKey,
                                 macAgreementKey: P256.KeyAgreement.PublicKey, secret: Data, expiresAt: Date, endpoints: [String],
                                 name: String, kind: DeviceKind, kemKeyHash: Data?) -> Data {
        var bytes = magic
        bytes.append(version)
        bytes.append(uuid: macID)
        bytes.append(macSigningKey.compressedRepresentation)
        bytes.append(macAgreementKey.compressedRepresentation)
        bytes.append(secret)
        bytes.append(bigEndian: UInt64(max(0, expiresAt.timeIntervalSince1970)))
        bytes.append(UInt8(endpoints.count))
        for endpoint in endpoints {
            bytes.append(lengthPrefixed: Data(endpoint.utf8))
        }
        bytes.append(lengthPrefixed: Data(name.utf8))
        bytes.append(kind.rawValue)
        if version >= 4 { bytes.append(lengthPrefixed: kemKeyHash ?? Data()) }
        return bytes
    }

    /// Does not reject invalid signatures here because saved invitations zero their secret;
    /// check `isAuthentic` or use `init(link:)` for freshly scanned codes.
    public init(encoded data: Data) throws(PairingError) {
        do {
            var reader = ByteReader(data)
            let found = try reader.expect(Self.magic, versions: 1...Self.currentVersion)
            // Normalize version 1 codes to version 2 ("Mac") for consistent re-encoding.
            version = max(found, 2)
            macID = try reader.readUUID()
            macSigningKey = try P256.Signing.PublicKey(compressedRepresentation: reader.read(count: 33))
            macAgreementKey = try P256.KeyAgreement.PublicKey(compressedRepresentation: reader.read(count: 33))
            secret = try reader.read(count: 32)
            expiresAt = Date(timeIntervalSince1970: TimeInterval(try reader.readUInt64()))
            endpoints = []
            for _ in 0..<(try reader.readByte()) {
                guard let endpoint = String(data: try reader.readLengthPrefixed(), encoding: .utf8) else {
                    throw PairingError.malformed("endpoint isn't text")
                }
                endpoints.append(endpoint)
            }
            name = "Mac"
            kind = .mac
            if found >= 2 {
                guard let text = String(data: try reader.readLengthPrefixed(), encoding: .utf8) else {
                    throw PairingError.malformed("name isn't text")
                }
                // Unknown device kinds from newer versions fall back to `.mac`.
                kind = DeviceKind(rawValue: try reader.readByte()) ?? .mac
                let cleaned = Self.shortened(text)
                if !cleaned.isEmpty { name = cleaned }
            }
            if found >= 4 {
                let hash = try reader.readLengthPrefixed()
                guard hash.isEmpty || hash.count == 32 else { throw PairingError.malformed("ML-KEM key hash isn't 32 bytes") }
                kemKeyHash = hash.isEmpty ? nil : hash
                // The signature covers the bytes as they arrived, not as this would write them again.
                let signed = data.prefix(reader.offset)
                let bytes = try reader.read(count: 64)
                signature = bytes
                if let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: bytes) {
                    isAuthentic = macSigningKey.isValidSignature(parsed, for: signed)
                } else {
                    isAuthentic = false
                }
                digest = Data(SHA256.hash(data: signed))
            } else {
                kemKeyHash = nil
                signature = nil
                isAuthentic = false
                digest = Data(SHA256.hash(data: data))
            }
            guard reader.isAtEnd else { throw PairingError.malformed("extra bytes") }
        } catch {
            throw PairingError(error)
        }
    }

    init(signer: any EnvelopeSigner, macAgreementKey: P256.KeyAgreement.PublicKey, endpoints: [String], secret: Data,
         expiresAt: Date, name: String = "Mac", kind: DeviceKind = .mac, kemKeyHash: Data? = nil) throws {
        version = Self.currentVersion
        self.kemKeyHash = kemKeyHash
        // Fall back to "Mac" if sanitization strips the entire name.
        let cleaned = Self.shortened(name)
        self.name = cleaned.isEmpty ? "Mac" : cleaned
        self.kind = kind
        macID = signer.deviceID
        macSigningKey = signer.publicKey
        self.macAgreementKey = macAgreementKey
        self.endpoints = endpoints
        self.secret = secret
        self.expiresAt = expiresAt
        let unsigned = Self.unsigned(version: version, macID: macID, macSigningKey: macSigningKey, macAgreementKey: macAgreementKey,
                                     secret: secret, expiresAt: expiresAt, endpoints: endpoints, name: self.name, kind: kind,
                                     kemKeyHash: kemKeyHash)
        let signature = try signer.signature(for: unsigned)
        self.signature = signature
        isAuthentic = true
        digest = Data(SHA256.hash(data: unsigned))
    }

    /// Applied on both creation and parsing since names are displayed across paired devices.
    static func shortened(_ name: String) -> String {
        var result = ""
        for character in name where !character.unicodeScalars.contains(where: isUnsafeInName)
            && result.utf8.count + String(character).utf8.count <= maxNameBytes {
            result.append(character)
        }
        return result
    }

    private static func isUnsafeInName(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        // Direction marks, embeddings, overrides and isolates: they can reorder the text shown beside the name.
        default: [0x061C, 0x200E, 0x200F].contains(scalar.value) || (0x202A...0x202E).contains(scalar.value)
            || (0x2066...0x2069).contains(scalar.value)
        }
    }

    /// Uses HPKE PSK mode with `macAgreementKey` and the code's `deliverySecret` (mixed with an
    /// ML-KEM shared secret when both devices support it). Requires an authentic version 4 invitation.
    public func makeRequest(datasetID: UUID, key: DatasetKey, signer: any EnvelopeSigner,
                            relayTokenHash: String? = nil, kemKey: Data? = nil) throws -> PairingRequest {
        try makeRequest(datasetID: datasetID, key: key, signer: signer, relayTokenHash: relayTokenHash, kemKey: kemKey,
                        canUseKEM: KEMKey.isAvailable)
    }

    /// Internal overload allowing tests to simulate a device without ML-KEM support.
    func makeRequest(datasetID: UUID, key: DatasetKey, signer: any EnvelopeSigner, relayTokenHash: String?, kemKey: Data?,
                     canUseKEM: Bool) throws -> PairingRequest {
        guard version >= 4 else { throw PairingError.outdatedCode }
        guard isAuthentic else { throw PairingError.badCode }
        // Reject invitations whose secret was zeroed or omitted.
        guard var deliverySecret else { throw PairingError.badCode }
        var kemCiphertext = Data()
        if let kemKeyHash, canUseKEM {
            guard let kemKey else { throw PairingError.missingKEMKey }
            guard KEMKey.hash(of: kemKey) == kemKeyHash else { throw PairingError.badCode }
            let agreed = try KEMKey.encapsulate(to: kemKey)
            deliverySecret = deliverySecret.mixed(with: agreed.secret, ciphertext: agreed.ciphertext)
            kemCiphertext = agreed.ciphertext
        }
        let info = PairingRequest.hpkeInfo(datasetID: datasetID, code: self)
        var sender = try HPKE.Sender(recipientKey: macAgreementKey, ciphersuite: PairingRequest.ciphersuite, info: info,
                                     presharedKey: deliverySecret.key, presharedKeyIdentifier: deliverySecret.id)
        let sealedKey = try sender.seal(key.rawRepresentation)

        var body = PairingRequest.magic
        body.append(PairingRequest.version)
        body.append(uuid: macID)
        body.append(uuid: signer.deviceID)
        body.append(signer.publicKey.compressedRepresentation)
        body.append(uuid: datasetID)
        body.append(bigEndian: key.version)
        body.append(lengthPrefixed: sender.encapsulatedKey)
        body.append(lengthPrefixed: sealedKey)
        body.append(lengthPrefixed: Data((relayTokenHash ?? "").utf8))
        body.append(lengthPrefixed: kemCiphertext)
        body.append(try signer.signature(for: body))
        let code = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: secret))
        return try PairingRequest(encoded: body + Data(code))
    }

    /// Checks the Mac's answer to `request`. Only a Mac holding the private key from the QR code can make it.
    public func verify(_ confirmation: PairingConfirmation, for request: PairingRequest) throws(PairingError) {
        guard confirmation.macID == macID, confirmation.phoneID == request.phoneID,
              confirmation.requestDigest == request.digest
        else { throw .wrongMac }
        guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: confirmation.signature),
              macSigningKey.isValidSignature(signature, for: confirmation.signedBytes)
        else { throw .badSignature }
    }
}

public struct PairingRequest: Sendable, Equatable {
    static let magic = Data("HPPR".utf8)
    /// Version 2 adds PSK mode with the code's delivery secret; version 3 adds the optional ML-KEM ciphertext.
    static let version: UInt8 = 3
    static let ciphersuite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256

    public let macID: UUID
    public let phoneID: UUID
    public let phoneSigningKey: P256.Signing.PublicKey
    public let datasetID: UUID
    public let keyVersion: UInt32
    let encapsulatedKey: Data
    let sealedKey: Data
    /// The iPhone's relay token hash, for the Mac to register with the relay. `nil` when there is no relay.
    public let relayTokenHash: String?
    /// ML-KEM ciphertext mixed into the delivery secret, or empty when unused.
    let kemCiphertext: Data
    let signature: Data
    let code: Data
    /// Everything except the trailing HMAC.
    let authenticatedBytes: Data
    /// Everything except the signature and HMAC.
    let signedBytes: Data

    public var encoded: Data { authenticatedBytes + code }

    var digest: Data { Data(SHA256.hash(data: encoded)) }

    public static func == (a: Self, b: Self) -> Bool {
        a.encoded == b.encoded
    }

    /// Binds the sealed key to this Mac, dataset, and exact invitation digest to prevent replay or downgrade.
    static func hpkeInfo(datasetID: UUID, code: PairingInvitation) -> Data {
        var info = Data("HealthPane pairing v2".utf8)
        info.append(uuid: code.macID)
        info.append(uuid: datasetID)
        info.append(code.digest)
        return info
    }

    public init(encoded data: Data) throws(PairingError) {
        do {
            var reader = ByteReader(data)
            try reader.expect(Self.magic, version: Self.version)
            macID = try reader.readUUID()
            phoneID = try reader.readUUID()
            phoneSigningKey = try P256.Signing.PublicKey(compressedRepresentation: reader.read(count: 33))
            datasetID = try reader.readUUID()
            keyVersion = try reader.readUInt32()
            encapsulatedKey = try reader.readLengthPrefixed()
            sealedKey = try reader.readLengthPrefixed()
            let hash = String(decoding: try reader.readLengthPrefixed(), as: UTF8.self)
            relayTokenHash = hash.isEmpty ? nil : hash
            kemCiphertext = try reader.readLengthPrefixed()
            signedBytes = data.prefix(reader.offset)
            signature = try reader.read(count: 64)
            authenticatedBytes = data.prefix(reader.offset)
            code = try reader.read(count: 32)
            guard reader.isAtEnd else { throw PairingError.malformed("extra bytes") }
        } catch {
            throw PairingError(error)
        }
    }
}

public struct PairingConfirmation: Sendable, Equatable {
    static let magic = Data("HPPC".utf8)
    static let version: UInt8 = 1

    public let macID: UUID
    public let phoneID: UUID
    let requestDigest: Data
    let signature: Data

    var signedBytes: Data {
        Self.signedBytes(macID: macID, phoneID: phoneID, requestDigest: requestDigest)
    }

    public var encoded: Data { signedBytes + signature }

    private static func signedBytes(macID: UUID, phoneID: UUID, requestDigest: Data) -> Data {
        var bytes = magic
        bytes.append(version)
        bytes.append(uuid: macID)
        bytes.append(uuid: phoneID)
        bytes.append(requestDigest)
        return bytes
    }

    init(macID: UUID, phoneID: UUID, requestDigest: Data, signer: any EnvelopeSigner) throws {
        self.macID = macID
        self.phoneID = phoneID
        self.requestDigest = requestDigest
        signature = try signer.signature(for: Self.signedBytes(macID: macID, phoneID: phoneID, requestDigest: requestDigest))
    }

    public init(encoded data: Data) throws(PairingError) {
        do {
            var reader = ByteReader(data)
            try reader.expect(Self.magic, version: Self.version)
            macID = try reader.readUUID()
            phoneID = try reader.readUUID()
            requestDigest = try reader.read(count: 32)
            signature = try reader.read(count: 64)
            guard reader.isAtEnd else { throw PairingError.malformed("extra bytes") }
        } catch {
            throw PairingError(error)
        }
    }
}

/// One QR code's worth of pairing on the Mac. Make a new session for each code shown.
public struct PairingSession: Sendable {
    public let invitation: PairingInvitation
    private let signer: any EnvelopeSigner
    private let agreementKey: P256.KeyAgreement.PrivateKey
    private let kemKey: KEMKey?
    public private(set) var isUsed = false

    public init(signer: any EnvelopeSigner, agreementKey: P256.KeyAgreement.PrivateKey, kemKey: KEMKey? = nil,
                endpoints: [String], name: String = "Mac", kind: DeviceKind = .mac, now: Date = Date()) throws {
        self.signer = signer
        self.agreementKey = agreementKey
        self.kemKey = kemKey
        invitation = try PairingInvitation(
            signer: signer,
            macAgreementKey: agreementKey.publicKey,
            endpoints: endpoints,
            secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
            expiresAt: now.addingTimeInterval(PairingInvitation.lifetime),
            name: name,
            kind: kind,
            kemKeyHash: kemKey.map { KEMKey.hash(of: $0.publicKey) }
        )
    }

    /// The Mac's ML-KEM public key, which it gives an iPhone that asks while this code can still be used: not once
    /// it has been, nor after it expires. The key is the same for every code, so it tells this Mac apart from others.
    public func kemPublicKey(at now: Date = Date()) -> Data? {
        !isUsed && now < invitation.expiresAt ? kemKey?.publicKey : nil
    }

    /// Checks an iPhone's request. On success the code is used up, `keyring` trusts the iPhone and
    /// holds its dataset key, and the returned confirmation goes back to the iPhone.
    /// Any failure leaves the code unused and the keyring unchanged.
    public mutating func accept(_ request: PairingRequest, into keyring: inout Keyring?, now: Date = Date()) throws(PairingError) -> PairingConfirmation {
        guard !isUsed else { throw .alreadyUsed }
        guard now < invitation.expiresAt else { throw .expired }
        guard HMAC<SHA256>.isValidAuthenticationCode(request.code, authenticating: request.authenticatedBytes,
                                                     using: SymmetricKey(data: invitation.secret))
        else { throw .badCode }
        guard request.macID == invitation.macID else { throw .wrongMac }
        guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: request.signature),
              request.phoneSigningKey.isValidSignature(signature, for: request.signedBytes)
        else { throw .badSignature }
        // Reset the dataset binding once all paired iPhones have been removed so the Mac can pair again.
        let fresh = Keyring(datasetID: request.datasetID, datasetKeys: [], trustedProducers: [:])
        var updated = keyring ?? fresh
        if updated.datasetID != request.datasetID {
            guard updated.trustedProducers.isEmpty else { throw .differentDataset }
            updated = fresh
        }

        let key: DatasetKey
        // Store the base delivery secret; subsequent key grants supply their own ML-KEM ciphertext.
        let deliverySecret = DeliverySecret(codeSecret: invitation.secret, deviceID: invitation.macID)
        do {
            var sealedWith = deliverySecret
            if !request.kemCiphertext.isEmpty {
                guard let kemKey else { throw PairingError.keyUnsealFailed }
                sealedWith = deliverySecret.mixed(with: try kemKey.decapsulate(request.kemCiphertext), ciphertext: request.kemCiphertext)
            }
            var recipient = try HPKE.Recipient(
                privateKey: agreementKey,
                ciphersuite: PairingRequest.ciphersuite,
                info: PairingRequest.hpkeInfo(datasetID: request.datasetID, code: invitation),
                encapsulatedKey: request.encapsulatedKey,
                presharedKey: sealedWith.key,
                presharedKeyIdentifier: sealedWith.id
            )
            key = try DatasetKey(version: request.keyVersion, rawRepresentation: recipient.open(request.sealedKey))
        } catch {
            throw .keyUnsealFailed
        }

        let confirmation: PairingConfirmation
        do {
            confirmation = try PairingConfirmation(macID: invitation.macID, phoneID: request.phoneID,
                                                   requestDigest: request.digest, signer: signer)
        } catch {
            throw .badSignature
        }

        // A code is on a screen and can be copied, and a dataset's ID is in every envelope's header, so having both
        // isn't enough to join a dataset this device holds: the request must come with a key the device holds, or
        // from an iPhone it trusts. Otherwise whoever got a code could have this device take their batches and
        // device lists, and hand them its history.
        let trusted = updated.trustedProducers[request.phoneID]
        if let trusted, trusted.rawRepresentation != request.phoneSigningKey.rawRepresentation { throw .badCode }
        if let held = updated.datasetKeys[key.version] {
            // `SymmetricKey` compares in constant time: the requester chose one side.
            guard held.key == key.key else { throw .badCode }
        } else if !updated.datasetKeys.isEmpty, trusted == nil {
            guard updated.trustedProducers.isEmpty else { throw .differentDataset }
            // No iPhone is left to vouch for a key this device doesn't hold: what it held is set aside, as for
            // another dataset, so whoever is pairing gets none of it.
            updated = fresh
        }

        updated.datasetKeys[key.version] = key
        updated.trustedProducers[request.phoneID] = request.phoneSigningKey
        // Retain previous delivery secrets so grants sealed before a re-pairing confirmation arrives still open.
        updated.deliverySecrets.append(deliverySecret)
        keyring = updated
        isUsed = true
        return confirmation
    }
}

extension PairingError {
    init(_ error: any Error) {
        switch error {
        case let error as PairingError: self = error
        case EnvelopeError.unsupportedVersion(let version): self = .unsupportedVersion(version)
        case EnvelopeError.malformed(let reason): self = .malformed(reason)
        default: self = .malformed("unreadable key")
        }
    }
}

extension PairingInvitation {
    static let linkPrefix = "healthpane://pair/"

    public var link: String {
        Self.linkPrefix + encoded.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public init(link: String) throws(PairingError) {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.linkPrefix) else { throw .malformed("not a HealthPane pairing code") }
        var base64 = String(trimmed.dropFirst(Self.linkPrefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { throw .malformed("not a HealthPane pairing code") }
        try self.init(encoded: data)
        // An earlier version has no signature to check, and is refused when a request is made from it.
        guard version < 4 || isAuthentic else { throw .badSignature }
    }
}
