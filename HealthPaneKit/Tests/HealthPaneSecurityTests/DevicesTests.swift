#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import HealthPaneSecurity

// Several devices receiving one iPhone's dataset (docs/devices.md): the code that names a device, keys sealed to each
// device, and the iPhone's list of devices.

/// A receiver as the iPhone and the receiver itself know it.
private struct Receiver {
    let signer = SoftwareSigner(deviceID: UUID())
    let agreementKey = P256.KeyAgreement.PrivateKey()
    var invitation: PairingInvitation {
        try! PairingSession(signer: signer, agreementKey: agreementKey, endpoints: [signer.deviceID.uuidString], name: "Mac mini").invitation
    }
}

@Test func aVersion2CodeNamesTheDevice() throws {
    let invitation = Receiver().invitation
    let scanned = try PairingInvitation(encoded: invitation.encoded)
    #expect(scanned.name == "Mac mini")
    #expect(scanned.kind == .mac)
    #expect(scanned == invitation)
}

@Test func aVersion1CodeStillReadsAsAMac() throws {
    var invitation = Receiver().invitation
    // Version 1: the same bytes without the name and kind at the end.
    let scanned = try olderCode(invitation, version: 1)
    #expect(scanned.name == "Mac")
    #expect(scanned.macID == invitation.macID)
    invitation.name = "Mac"
    #expect(scanned.endpoints == invitation.endpoints)
}

@Test func aLongNameIsCutWithoutSplittingACharacter() {
    let name = String(repeating: "é", count: 40) // 80 bytes
    let cut = PairingInvitation.shortened(name)
    #expect(cut.utf8.count <= PairingInvitation.maxNameBytes)
    #expect(cut == String(repeating: "é", count: 32))
}

/// Whoever writes a code chooses the name in it, so it is cleaned as the code is read, not only as HealthPane makes one.
@Test func aNameInAScannedCodeIsCutAndCleaned() throws {
    var crafted = Receiver().invitation
    crafted.name = "Mac\n\u{202E}inim" + String(repeating: "x", count: 60_000)
    let scanned = try PairingInvitation(encoded: crafted.encoded)
    #expect(scanned.name.utf8.count <= PairingInvitation.maxNameBytes)
    #expect(scanned.name.hasPrefix("Macinimx"))

    crafted.name = "\u{202E}\n"
    #expect(try PairingInvitation(encoded: crafted.encoded).name == "Mac", "nothing left of it: the name of a version 1 code")
}

@Test func aKeyGrantOpensOnlyForItsDevice() throws {
    let receiver = Receiver(), other = Receiver(), datasetID = UUID(), key = DatasetKey.generate(version: 3)
    let grant = try KeyGrant(sealing: key, to: receiver.agreementKey.publicKey, deviceID: receiver.signer.deviceID, datasetID: datasetID)
    #expect(try grant.open(with: receiver.agreementKey, deviceID: receiver.signer.deviceID, datasetID: datasetID).rawRepresentation
            == key.rawRepresentation)
    #expect(throws: (any Error).self) { try grant.open(with: other.agreementKey, deviceID: other.signer.deviceID, datasetID: datasetID) }
    // Moved to another dataset or device, it doesn't open either: both are bound into it.
    #expect(throws: (any Error).self) { try grant.open(with: receiver.agreementKey, deviceID: receiver.signer.deviceID, datasetID: UUID()) }
    #expect(throws: (any Error).self) { try grant.open(with: receiver.agreementKey, deviceID: UUID(), datasetID: datasetID) }
}

/// A key sent after pairing is sealed with the secret of the device's code as well, so breaking the agreement key
/// alone, as a quantum computer could, doesn't open it.
@Test func aKeyGrantSealedWithTheCodesSecretNeedsIt() throws {
    let receiver = Receiver(), datasetID = UUID(), key = DatasetKey.generate(version: 2), id = receiver.signer.deviceID
    let secret = try #require(receiver.invitation.deliverySecret)
    let grant = try KeyGrant(sealing: key, to: receiver.agreementKey.publicKey, deviceID: id, datasetID: datasetID, secret: secret)
    #expect(grant.secret == secret.id)
    #expect(try grant.open(with: receiver.agreementKey, deviceID: id, datasetID: datasetID, secrets: [secret]).rawRepresentation
            == key.rawRepresentation)
    // Without the secret, with another code's, and read as a grant that never had one.
    #expect(throws: (any Error).self) { try grant.open(with: receiver.agreementKey, deviceID: id, datasetID: datasetID) }
    let other = try #require(receiver.invitation.deliverySecret)
    #expect(throws: (any Error).self) { try grant.open(with: receiver.agreementKey, deviceID: id, datasetID: datasetID, secrets: [other]) }
    var stripped = grant
    stripped.secret = nil
    #expect(throws: (any Error).self) { try stripped.open(with: receiver.agreementKey, deviceID: id, datasetID: datasetID, secrets: [secret]) }
}

/// A device paired with a version 2 code kept no secret, so its keys go on being sealed with its agreement key alone;
/// one paired with a version 3 code gets them sealed with its secret too. Each opens its own.
@Test func aRosterSealsWithEachDevicesSecretWhenItHasOne() throws {
    let older = Receiver(), newer = Receiver(), datasetID = UUID(), keys = [DatasetKey.generate(version: 1), .generate(version: 2)]
    let olderCode = try olderCode(older.invitation, version: 2), newerCode = newer.invitation
    let roster = try Roster(revision: 1, datasetID: datasetID, keys: keys, devices: [olderCode, newerCode], removed: [])
    #expect(roster.devices[0].keys.allSatisfy { $0.secret == nil })
    #expect(roster.devices[1].keys.allSatisfy { $0.secret == newerCode.deliverySecret?.id })
    let decoded = try JSONDecoder().decode(Roster.self, from: JSONEncoder().encode(roster))

    var olderKeyring = Keyring(datasetID: datasetID, datasetKeys: [], trustedProducers: [:])
    #expect(try olderKeyring.add(keysFrom: decoded, for: older.signer.deviceID, agreementKey: older.agreementKey))
    #expect(olderKeyring.datasetKeys.count == 2)

    var newerKeyring = Keyring(datasetID: datasetID, datasetKeys: [], trustedProducers: [:])
    #expect(throws: (any Error).self, "it holds no secret yet") {
        try newerKeyring.add(keysFrom: decoded, for: newer.signer.deviceID, agreementKey: newer.agreementKey)
    }
    newerKeyring.deliverySecrets = [try #require(newerCode.deliverySecret)]
    #expect(try newerKeyring.add(keysFrom: decoded, for: newer.signer.deviceID, agreementKey: newer.agreementKey))
    #expect(newerKeyring.datasetKeys[2]?.rawRepresentation == keys[1].rawRepresentation)
}

/// The iPhone saves a code without its secret and keeps what it made from it in the Keychain. The list of devices is
/// then sealed with the kept secret, and never falls back to the agreement key alone when it is gone.
@Test func aRosterForASavedCodeNeedsTheKeptSecret() throws {
    let receiver = Receiver(), datasetID = UUID(), key = DatasetKey.generate(version: 1), id = receiver.signer.deviceID
    let scanned = receiver.invitation
    let kept = try DeliverySecret(rawRepresentation: #require(scanned.deliverySecret).rawRepresentation)
    let saved = try PairingInvitation(encoded: scanned.withoutSecret.encoded)
    #expect(saved.version == 4)
    #expect(saved.deliverySecret == nil, "nothing to make it from")
    #expect(!saved.encoded.contains(scanned.secret))

    #expect(throws: PairingError.missingDeliverySecret(id)) {
        try Roster(revision: 1, datasetID: datasetID, keys: [key], devices: [saved], removed: [])
    }
    let roster = try Roster(revision: 1, datasetID: datasetID, keys: [key], devices: [saved], removed: [], secrets: [id: kept])
    #expect(roster.devices[0].keys[0].secret == kept.id)
    var keyring = Keyring(datasetID: datasetID, datasetKeys: [], trustedProducers: [:])
    keyring.deliverySecrets = [try #require(scanned.deliverySecret)]
    #expect(try keyring.add(keysFrom: roster, for: id, agreementKey: receiver.agreementKey))
}

@Test func aRosterGivesEachDeviceEveryKeyVersionAndNothingElse() throws {
    let mini = Receiver(), air = Receiver(), datasetID = UUID()
    let keys = [DatasetKey.generate(version: 1), .generate(version: 2)]
    let miniCode = mini.invitation
    let roster = try Roster(revision: 2, datasetID: datasetID, keys: keys, devices: [miniCode, air.invitation], removed: [UUID()])
    #expect(roster.keyVersion == 2)
    let decoded = try JSONDecoder().decode(Roster.self, from: JSONEncoder().encode(roster))
    #expect(decoded == roster)

    var keyring = Keyring(datasetID: datasetID, datasetKeys: [keys[0]], trustedProducers: [:])
    keyring.deliverySecrets = [try #require(miniCode.deliverySecret)]
    #expect(try keyring.add(keysFrom: decoded, for: mini.signer.deviceID, agreementKey: mini.agreementKey))
    #expect(keyring.datasetKeys[2]?.rawRepresentation == keys[1].rawRepresentation)
    #expect(try !keyring.add(keysFrom: decoded, for: mini.signer.deviceID, agreementKey: mini.agreementKey), "nothing new the second time")
    // A device the roster doesn't list gets nothing from it.
    var removed = Keyring(datasetID: datasetID, datasetKeys: [keys[0]], trustedProducers: [:])
    let gone = Receiver()
    #expect(try !removed.add(keysFrom: decoded, for: gone.signer.deviceID, agreementKey: gone.agreementKey))
    #expect(removed.datasetKeys[2] == nil)
    // Another receiver's signing key is listed for checking its seeds, and never becomes a trusted producer.
    #expect(keyring.trustedProducers.isEmpty)
}

/// A device serving the history answers only a device the roster lists. It asks again right before sealing a page,
/// with the roster as it is then: one that forgot the requester meanwhile must end the copy.
@Test func aSeedRequestIsAnsweredOnlyWhileTheRosterListsTheRequester() throws {
    let donor = Receiver(), asking = Receiver(), datasetID = UUID()
    let request = try SeedRequest(asking: donor.signer.deviceID, datasetID: datasetID, after: nil, signer: asking.signer)
    let listed = try Roster(revision: 1, datasetID: datasetID, keys: [.generate(version: 1)],
                            devices: [donor.invitation, asking.invitation], removed: [])
    #expect(request.isAllowed(by: listed, askedOf: donor.signer.deviceID, datasetID: datasetID))
    // Forgotten while the page was being made: the next roster no longer lists it.
    let forgotten = try Roster(revision: 2, datasetID: datasetID, keys: [.generate(version: 1), .generate(version: 2)],
                               devices: [donor.invitation], removed: [asking.signer.deviceID])
    #expect(!request.isAllowed(by: forgotten, askedOf: donor.signer.deviceID, datasetID: datasetID))
    // Nor for another dataset, nor a request a device makes of itself.
    #expect(!request.isAllowed(by: listed, askedOf: donor.signer.deviceID, datasetID: UUID()))
    let own = try SeedRequest(asking: donor.signer.deviceID, datasetID: datasetID, after: nil, signer: donor.signer)
    #expect(!own.isAllowed(by: listed, askedOf: donor.signer.deviceID, datasetID: datasetID))
}

@Test func onlyANewerRosterReplacesTheOneHeld() throws {
    let datasetID = UUID(), devices = [Receiver().invitation]
    let older = try Roster(revision: 3, datasetID: datasetID, keys: [.generate(version: 1)], devices: devices, removed: [])
    let newer = try Roster(revision: 4, datasetID: datasetID, keys: [.generate(version: 1)], devices: devices, removed: [])
    #expect(older.isNewer(than: nil))
    #expect(newer.isNewer(than: older))
    #expect(!older.isNewer(than: newer), "a replayed old roster changes nothing")
    #expect(!newer.isNewer(than: newer))
}

#if canImport(Security)
/// An app names its own Keychain service in its Info.plist; without one, the service every install has used so far.
@Test func anAppKeepsItsKeysUnderTheServiceItsInfoPlistNames() {
    #expect(Keychain.service(in: nil) == "HealthPane")
    #expect(Keychain.service(in: ["CFBundleName": "HealthPane"]) == "HealthPane")
    #expect(Keychain.service(in: ["HealthPaneKeychainService": "HealthPane Receiver"]) == "HealthPane Receiver")
    // Empty, or not text: the usual service rather than items nothing can find again.
    #expect(Keychain.service(in: ["HealthPaneKeychainService": ""]) == "HealthPane")
    #expect(Keychain.service(in: ["HealthPaneKeychainService": 1]) == "HealthPane")
}

/// HealthPane Receiver is a device of its own only because its Info.plist names its own service. Without the key it
/// would open HealthPane for Mac's keys; with it, the other apps would lose theirs. Read from the plists the apps
/// are built with.
@Test func onlyTheReceiverNamesItsOwnKeychainService() throws {
    let apps = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Apps")
    func service(of app: String) throws -> String {
        let plist = try Data(contentsOf: apps.appendingPathComponent("\(app)/Info.plist"))
        return Keychain.service(in: try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
    }
    #expect(try service(of: "Receiver") == "HealthPane Receiver")
    #expect(try service(of: "iPhone") == "HealthPane")
}
#endif
