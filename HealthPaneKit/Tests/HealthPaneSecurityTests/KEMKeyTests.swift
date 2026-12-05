#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import HealthPaneSecurity

// ML-KEM beside the pairing code's secret, where both devices have it (docs/security.md, "Against a quantum
// computer"). These need a system with ML-KEM: iOS 26, macOS 26, or swift-crypto on Linux.

private let start = Date(timeIntervalSince1970: 1_800_000_000)

/// A Mac with an ML-KEM key showing a code, and an iPhone that has scanned it.
private struct Setup {
    let mac = SoftwareSigner(deviceID: UUID())
    let phone = SoftwareSigner(deviceID: UUID())
    let agreementKey = P256.KeyAgreement.PrivateKey()
    let kemKey: KEMKey
    let datasetID = UUID()
    let key = DatasetKey.generate(version: 1)
    var session: PairingSession
    let scanned: PairingInvitation

    init() throws {
        kemKey = try KEMKey.generate()
        session = try PairingSession(signer: mac, agreementKey: agreementKey, kemKey: kemKey, endpoints: ["https://relay.example.com"],
                                 name: "Mac mini", now: start)
        scanned = try PairingInvitation(encoded: session.invitation.encoded)
    }
}

@Suite(.enabled(if: KEMKey.isAvailable)) struct KEMKeyTests {
    @Test func aSavedKeyComesBackTheSameAndAgreesWithItsPublicHalf() throws {
        let key = try KEMKey.generate()
        #expect(key.publicKey.count == 1216)
        let restored = try KEMKey(rawRepresentation: key.rawRepresentation)
        #expect(restored.publicKey == key.publicKey)

        let agreed = try KEMKey.encapsulate(to: key.publicKey)
        #expect(agreed.ciphertext.count == 1120)
        #expect(try restored.decapsulate(agreed.ciphertext) == agreed.secret)
        #expect(try KEMKey.generate().decapsulate(agreed.ciphertext) != agreed.secret, "another device's key agrees on nothing")
    }

    /// Sizes are checked before anything reaches the library: a ciphertext of another length must never be opened.
    @Test func aKeyOrCiphertextOfTheWrongSizeIsRefused() throws {
        let key = try KEMKey.generate()
        let agreed = try KEMKey.encapsulate(to: key.publicKey)
        for ciphertext in [Data(), agreed.ciphertext.dropLast(), agreed.ciphertext + [0]] {
            #expect(throws: KEMKey.Failure.malformed) { try key.decapsulate(Data(ciphertext)) }
        }
        for publicKey in [Data(), key.publicKey.dropLast(), key.publicKey + [0]] {
            #expect(throws: KEMKey.Failure.malformed) { try KEMKey.encapsulate(to: Data(publicKey)) }
        }
    }

    @Test func aCodeFromADeviceWithAKeyCarriesItsHashAndStaysSmall() throws {
        let setup = try Setup()
        #expect(setup.scanned.version == 4)
        #expect(setup.scanned.kemKeyHash == KEMKey.hash(of: setup.kemKey.publicKey))
        #expect(setup.scanned == setup.session.invitation)
        #expect(setup.scanned.withoutSecret.kemKeyHash == setup.scanned.kemKeyHash)
        #expect(setup.session.invitation.encoded.count < 300, "small enough for a QR code that scans quickly")
        // Without a key the code names none, as a device whose system has no ML-KEM shows.
        let plain = try PairingSession(signer: setup.mac, agreementKey: setup.agreementKey, endpoints: [], now: start).invitation
        #expect(plain.version == 4 && plain.kemKeyHash == nil && plain.isAuthentic)
        #expect(try PairingInvitation(encoded: plain.encoded) == plain)
    }

    @Test func pairsWithTheKeyAndOpensTheDatasetKey() throws {
        var setup = try Setup()
        let request = try PairingRequest(encoded: setup.scanned.makeRequest(
            datasetID: setup.datasetID, key: setup.key, signer: setup.phone, kemKey: setup.kemKey.publicKey).encoded)
        #expect(request.kemCiphertext.count == 1120)
        var keyring: Keyring?
        let confirmation = try setup.session.accept(request, into: &keyring, now: start)
        try setup.scanned.verify(confirmation, for: request)
        #expect(keyring?.datasetKeys[1]?.rawRepresentation == setup.key.rawRepresentation)
        // The Mac keeps the code's secret as the code made it; each later key brings its own ciphertext to mix in.
        #expect(keyring?.deliverySecrets.first?.key == setup.scanned.deliverySecret?.key)
    }

    /// Someone who saw the code and later breaks the P-256 key has the delivery secret and the agreement key. With
    /// ML-KEM in the sealing, that still opens nothing.
    @Test func theCodesSecretAndTheAgreementKeyAloneDoNotOpenIt() throws {
        let setup = try Setup()
        let request = try setup.scanned.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone,
                                                    kemKey: setup.kemKey.publicKey)
        let secret = try #require(setup.scanned.deliverySecret)
        #expect(throws: (any Error).self) {
            var recipient = try HPKE.Recipient(
                privateKey: setup.agreementKey, ciphersuite: PairingRequest.ciphersuite,
                info: PairingRequest.hpkeInfo(datasetID: setup.datasetID, code: setup.scanned),
                encapsulatedKey: request.encapsulatedKey, presharedKey: secret.key, presharedKeyIdentifier: secret.id)
            _ = try recipient.open(request.sealedKey)
        }
    }

    /// An iPhone that can use ML-KEM never pairs without it with a device that has it, and takes only the key the
    /// code names: something else on the network may have answered.
    @Test func anIPhoneWithMLKEMNeverPairsWithoutTheDevicesKey() throws {
        let setup = try Setup()
        #expect(throws: PairingError.missingKEMKey) {
            try setup.scanned.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone)
        }
        let another = try KEMKey.generate().publicKey
        #expect(throws: PairingError.badCode) {
            try setup.scanned.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone, kemKey: another)
        }
    }

    /// An iPhone before iOS 26 has no ML-KEM. It pairs with the code's secret and the P-256 key, as with a device
    /// that has no ML-KEM key, and the Mac takes it.
    @Test func anIPhoneWithoutMLKEMStillPairsWithTheCodesSecret() throws {
        var setup = try Setup()
        let request = try setup.scanned.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone,
                                                    relayTokenHash: nil, kemKey: nil, canUseKEM: false)
        #expect(request.kemCiphertext.isEmpty)
        var keyring: Keyring?
        _ = try setup.session.accept(PairingRequest(encoded: request.encoded), into: &keyring, now: start)
        #expect(keyring?.datasetKeys[1]?.rawRepresentation == setup.key.rawRepresentation)
    }

    /// A link can be changed on its way to the iPhone, by whatever carried it. With the hash of the Mac's key taken
    /// out, the iPhone would pair without ML-KEM, and the dataset key would leave it sealed with a secret the carrier
    /// has read. The code no longer matches the Mac's signature, so the iPhone makes no request at all.
    @Test func aCodeWithTheMLKEMHashTakenOutIsRefusedBeforeAnythingIsSealed() throws {
        let setup = try Setup()
        var stripped = setup.session.invitation.encoded
        stripped.removeSubrange((stripped.count - 64 - 32)..<(stripped.count - 64))
        stripped[stripped.count - 64 - 1] = 0 // the hash's length, now none
        let weakened = try PairingInvitation(encoded: stripped)
        #expect(weakened.kemKeyHash == nil && weakened.secret == setup.scanned.secret && !weakened.isAuthentic)
        #expect(throws: PairingError.badCode) {
            try weakened.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone, relayTokenHash: nil, kemKey: nil,
                                     canUseKEM: false)
        }
        // Nor made into an earlier version, which had no hash and no signature.
        #expect(throws: PairingError.outdatedCode) {
            try olderCode(setup.session.invitation, version: 3).makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone)
        }
    }

    /// The Mac gives its key only while its code can still be used: the key is the same for every code, so it would
    /// otherwise tell this Mac apart, for anyone who asks, for as long as an old code stayed on screen.
    @Test func theMacsKeyIsGivenOnlyWhileItsCodeCanBeUsed() throws {
        var setup = try Setup()
        #expect(setup.session.kemPublicKey(at: start) == setup.kemKey.publicKey)
        #expect(setup.session.kemPublicKey(at: start.addingTimeInterval(PairingInvitation.lifetime)) == nil)
        var keyring: Keyring?
        _ = try setup.session.accept(setup.scanned.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone,
                                                               kemKey: setup.kemKey.publicKey), into: &keyring, now: start)
        #expect(setup.session.kemPublicKey(at: start) == nil, "used")
    }

    /// A Mac without an ML-KEM key can't open a request sealed with one, and says so rather than guess.
    @Test func aRequestSealedWithMLKEMNeedsTheMacsKey() throws {
        let setup = try Setup()
        // A code naming the key, shown by a Mac that has lost it.
        var without = try PairingSession(signer: setup.mac, agreementKey: setup.agreementKey, endpoints: [], now: start)
        let code = try PairingInvitation(signer: setup.mac, macAgreementKey: setup.agreementKey.publicKey, endpoints: [],
                                         secret: without.invitation.secret, expiresAt: without.invitation.expiresAt,
                                         kemKeyHash: KEMKey.hash(of: setup.kemKey.publicKey))
        let request = try code.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone, kemKey: setup.kemKey.publicKey)
        var keyring: Keyring?
        #expect(throws: PairingError.keyUnsealFailed) { try without.accept(request, into: &keyring, now: start) }
        #expect(keyring == nil && !without.isUsed)
    }

    @Test func aKeyGrantSealedWithMLKEMNeedsTheDevicesKey() throws {
        let setup = try Setup(), id = setup.mac.deviceID, key = DatasetKey.generate(version: 2)
        let secret = try #require(setup.scanned.deliverySecret)
        let grant = try KeyGrant(sealing: key, to: setup.agreementKey.publicKey, deviceID: id, datasetID: setup.datasetID,
                                 secret: secret, kemKey: setup.kemKey.publicKey)
        #expect(grant.kem?.count == 1120)
        func open(_ grant: KeyGrant, kemKey: KEMKey?) throws -> Data {
            try grant.open(with: setup.agreementKey, deviceID: id, datasetID: setup.datasetID, secrets: [secret], kemKey: kemKey).rawRepresentation
        }
        #expect(try open(grant, kemKey: setup.kemKey) == key.rawRepresentation)
        // Without the key, with another device's, and read as a grant that never had a ciphertext.
        #expect(throws: (any Error).self) { try open(grant, kemKey: nil) }
        #expect(throws: (any Error).self) { try open(grant, kemKey: try KEMKey.generate()) }
        var stripped = grant
        stripped.kem = nil
        #expect(throws: (any Error).self) { try open(stripped, kemKey: setup.kemKey) }
        // The JSON a roster carries keeps the ciphertext.
        #expect(try JSONDecoder().decode(KeyGrant.self, from: JSONEncoder().encode(grant)) == grant)
    }

    /// The iPhone seals the list of devices with each device's ML-KEM key when it kept one at pairing, and refuses a
    /// kept key that isn't the one the device's code names.
    @Test func aRosterSealsWithADevicesMLKEMKeyWhenItHasOne() throws {
        let setup = try Setup(), id = setup.mac.deviceID, keys = [DatasetKey.generate(version: 1), .generate(version: 2)]
        let secret = try #require(setup.scanned.deliverySecret)
        let saved = setup.scanned.withoutSecret
        let roster = try Roster(revision: 1, datasetID: setup.datasetID, keys: keys, devices: [saved], removed: [],
                                secrets: [id: secret], kemKeys: [id: setup.kemKey.publicKey])
        #expect(roster.devices[0].keys.allSatisfy { $0.kem != nil && $0.secret == secret.id })

        var keyring = Keyring(datasetID: setup.datasetID, datasetKeys: [], trustedProducers: [:])
        keyring.deliverySecrets = [secret]
        #expect(throws: (any Error).self, "the Mac needs its ML-KEM key") {
            try keyring.add(keysFrom: roster, for: id, agreementKey: setup.agreementKey)
        }
        #expect(try keyring.add(keysFrom: roster, for: id, agreementKey: setup.agreementKey, kemKey: setup.kemKey))
        #expect(keyring.datasetKeys.count == 2)

        #expect(throws: PairingError.badCode) {
            try Roster(revision: 1, datasetID: setup.datasetID, keys: keys, devices: [saved], removed: [],
                       secrets: [id: secret], kemKeys: [id: try KEMKey.generate().publicKey])
        }
        // Without a kept key the device's keys are sealed with the code's secret alone, as before.
        let plain = try Roster(revision: 1, datasetID: setup.datasetID, keys: keys, devices: [saved], removed: [], secrets: [id: secret])
        #expect(plain.devices[0].keys.allSatisfy { $0.kem == nil && $0.secret == secret.id })
    }
}
