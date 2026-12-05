#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import HealthPaneSecurity

private let start = Date(timeIntervalSince1970: 1_800_000_000)

/// A Mac showing a code and an iPhone that has scanned it.
private struct Setup {
    let mac = SoftwareSigner(deviceID: UUID())
    let phone = SoftwareSigner(deviceID: UUID())
    let datasetID = UUID()
    let key = DatasetKey.generate(version: 1)
    var session: PairingSession
    let scanned: PairingInvitation

    init() throws {
        session = try PairingSession(signer: mac, agreementKey: P256.KeyAgreement.PrivateKey(),
                                 endpoints: ["192.168.1.20:8443", "https://relay.example.com"], now: start)
        scanned = try PairingInvitation(encoded: session.invitation.encoded)
    }

    func request() throws -> PairingRequest {
        try scanned.makeRequest(datasetID: datasetID, key: key, signer: phone)
    }
}

@Test func pairsAndThenOpensThePhonesEnvelopes() throws {
    var setup = try Setup()
    let request = try PairingRequest(encoded: setup.request().encoded)
    var keyring: Keyring?

    let confirmation = try setup.session.accept(request, into: &keyring, now: start.addingTimeInterval(60))
    try setup.scanned.verify(PairingConfirmation(encoded: confirmation.encoded), for: request)

    let envelope = try EnvelopeSealer(datasetID: setup.datasetID, key: setup.key, signer: setup.phone)
        .seal(Data("first batch".utf8), streamID: UUID(), sequence: 1, batchID: UUID())
    let opener = try EnvelopeOpener(keyring: #require(keyring))
    #expect(try opener.open(envelope) == Data("first batch".utf8))
    #expect(setup.session.isUsed)
}

@Test func theQRCodeRoundTripsAndStaysSmall() throws {
    let invitation = try Setup().session.invitation
    let scanned = try PairingInvitation(encoded: invitation.encoded)
    #expect(scanned == invitation)
    #expect(scanned.endpoints == ["192.168.1.20:8443", "https://relay.example.com"])
    #expect(invitation.encoded.count < 300, "small enough for a QR code that scans quickly")
}

@Test func rejectsAnExpiredCode() throws {
    var setup = try Setup()
    var keyring: Keyring?
    #expect(throws: PairingError.expired) {
        try setup.session.accept(setup.request(), into: &keyring, now: start.addingTimeInterval(PairingInvitation.lifetime))
    }
    #expect(keyring == nil)
}

@Test func aCodeWorksOnlyOnce() throws {
    var setup = try Setup()
    var keyring: Keyring?
    _ = try setup.session.accept(setup.request(), into: &keyring, now: start)
    #expect(throws: PairingError.alreadyUsed) { try setup.session.accept(setup.request(), into: &keyring, now: start) }
}

@Test func rejectsARequestMadeWithoutTheCode() throws {
    var setup = try Setup()
    var guessed = setup.scanned
    guessed.secret = Data(repeating: 9, count: 32)
    var keyring: Keyring?
    #expect(throws: PairingError.badCode) {
        try setup.session.accept(guessed.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone),
                                 into: &keyring, now: start)
    }
    #expect(!setup.session.isUsed, "a bad attempt doesn't burn the code")
}

@Test func rejectsAChangedRequest() throws {
    var setup = try Setup()
    var bytes = try setup.request().encoded
    bytes[30] ^= 0x01  // inside the phone's ID
    var keyring: Keyring?
    #expect(throws: PairingError.badCode) { try setup.session.accept(PairingRequest(encoded: bytes), into: &keyring, now: start) }
}

@Test func rejectsARequestSignedWithAnotherKey() throws {
    var setup = try Setup()
    let impostor = SoftwareSigner(deviceID: setup.phone.deviceID)
    // Claims the real phone's key but signs with its own.
    let request = try setup.scanned.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: KeyClaimingSigner(claimed: setup.phone, actual: impostor))
    var keyring: Keyring?
    #expect(throws: PairingError.badSignature) { try setup.session.accept(request, into: &keyring, now: start) }
}

@Test func refusesASecondDatasetWhileAnotherPhoneIsPaired() throws {
    var setup = try Setup()
    let other = Keyring(datasetID: UUID(), datasetKeys: [], trustedProducers: [UUID(): P256.Signing.PrivateKey().publicKey])
    var keyring: Keyring? = other
    #expect(throws: PairingError.differentDataset) { try setup.session.accept(setup.request(), into: &keyring, now: start) }
    #expect(keyring?.datasetID == other.datasetID && keyring?.trustedProducers.count == 1)
}

@Test func takesANewDatasetOnceEveryPhoneIsRemoved() throws {
    var setup = try Setup()
    var keyring: Keyring? = Keyring(datasetID: UUID(), datasetKeys: [], trustedProducers: [:])
    _ = try setup.session.accept(setup.request(), into: &keyring, now: start)
    #expect(keyring?.datasetID == setup.datasetID)
    #expect(keyring?.trustedProducers[setup.phone.deviceID] != nil)
}

@Test func aSecondPhoneJoinsTheSameKeyring() throws {
    var first = try Setup()
    var keyring: Keyring?
    _ = try first.session.accept(first.request(), into: &keyring, now: start)

    var second = try Setup()
    let newPhone = SoftwareSigner(deviceID: UUID())
    let request = try second.scanned.makeRequest(datasetID: first.datasetID, key: first.key, signer: newPhone)
    _ = try second.session.accept(request, into: &keyring, now: start)

    #expect(keyring?.trustedProducers.count == 2)
    #expect(keyring?.datasetKeys.count == 1)
}

/// A pairing code is on a screen and can be copied, and a dataset's ID is in every envelope's header. Whoever has
/// both must not join a dataset the Mac holds: it would take their batches and device lists, and hand them its history.
@Test func aStrangerWithTheCodeCannotJoinADatasetTheMacHolds() throws {
    var first = try Setup()
    var keyring: Keyring?
    _ = try first.session.accept(first.request(), into: &keyring, now: start)

    var second = try Setup()
    let stranger = SoftwareSigner(deviceID: UUID())
    let request = try second.scanned.makeRequest(datasetID: first.datasetID, key: .generate(version: 7), signer: stranger)
    #expect(throws: PairingError.differentDataset) { try second.session.accept(request, into: &keyring, now: start) }
    #expect(keyring?.trustedProducers.keys.map { $0 } == [first.phone.deviceID])
    #expect(keyring?.datasetKeys.keys.map { $0 } == [1])
    #expect(!second.session.isUsed)
}

@Test func aKeyTheMacHoldsIsNeverReplaced() throws {
    var first = try Setup()
    var keyring: Keyring?
    _ = try first.session.accept(first.request(), into: &keyring, now: start)

    for signer in [first.phone, SoftwareSigner(deviceID: UUID())] {
        var again = try Setup()
        let request = try again.scanned.makeRequest(datasetID: first.datasetID, key: .generate(version: 1), signer: signer)
        #expect(throws: PairingError.badCode) { try again.session.accept(request, into: &keyring, now: start) }
    }
    #expect(keyring?.datasetKeys[1]?.rawRepresentation == first.key.rawRepresentation)
    #expect(keyring?.trustedProducers.count == 1)
}

@Test func aPairedPhonesSigningKeyIsNeverReplaced() throws {
    var first = try Setup()
    var keyring: Keyring?
    _ = try first.session.accept(first.request(), into: &keyring, now: start)

    var again = try Setup()
    let impostor = SoftwareSigner(deviceID: first.phone.deviceID)
    let request = try again.scanned.makeRequest(datasetID: first.datasetID, key: first.key, signer: impostor)
    #expect(throws: PairingError.badCode) { try again.session.accept(request, into: &keyring, now: start) }
    #expect(keyring?.trustedProducers[first.phone.deviceID]?.rawRepresentation == first.phone.publicKey.rawRepresentation)
}

/// After the iPhone forgot this Mac it has a newer key, and pairing again brings it.
@Test func thePairedPhoneBringsANewerKey() throws {
    var first = try Setup()
    var keyring: Keyring?
    _ = try first.session.accept(first.request(), into: &keyring, now: start)

    var again = try Setup()
    let request = try again.scanned.makeRequest(datasetID: first.datasetID, key: .generate(version: 2), signer: first.phone)
    _ = try again.session.accept(request, into: &keyring, now: start)
    #expect(keyring?.datasetKeys.keys.sorted() == [1, 2])
    #expect(keyring?.datasetKeys[1]?.rawRepresentation == first.key.rawRepresentation)
}

/// With every iPhone removed, nothing vouches for a key the Mac doesn't hold. What it held is set aside, as for
/// another dataset, so whoever pairs gets none of it.
@Test func withNoPhoneLeftAKeyTheMacDoesNotHoldStartsAfresh() throws {
    var first = try Setup()
    var keyring: Keyring?
    _ = try first.session.accept(first.request(), into: &keyring, now: start)
    keyring?.trustedProducers = [:]

    var again = try Setup()
    let stranger = SoftwareSigner(deviceID: UUID())
    let request = try again.scanned.makeRequest(datasetID: first.datasetID, key: .generate(version: 9), signer: stranger)
    _ = try again.session.accept(request, into: &keyring, now: start)
    #expect(keyring?.datasetKeys.keys.map { $0 } == [9], "the earlier key is gone with what it sealed")
    #expect(keyring?.deliverySecrets.count == 1)
    #expect(keyring?.trustedProducers.keys.map { $0 } == [stranger.deviceID])
}

@Test func withNoPhoneLeftThePhoneThatHasTheKeyCarriesOn() throws {
    var first = try Setup()
    var keyring: Keyring?
    _ = try first.session.accept(first.request(), into: &keyring, now: start)
    keyring?.trustedProducers = [:]

    var again = try Setup()
    let request = try again.scanned.makeRequest(datasetID: first.datasetID, key: first.key, signer: first.phone)
    _ = try again.session.accept(request, into: &keyring, now: start)
    #expect(keyring?.datasetKeys.keys.map { $0 } == [1])
    #expect(keyring?.deliverySecrets.count == 2, "the earlier code's secret still opens what was sealed with it")
}

@Test func thePhoneRejectsAConfirmationFromAnotherMac() throws {
    var setup = try Setup()
    let request = try setup.request()
    var keyring: Keyring?
    _ = try setup.session.accept(request, into: &keyring, now: start)

    let forged = try PairingConfirmation(macID: setup.mac.deviceID, phoneID: setup.phone.deviceID,
                                         requestDigest: request.digest, signer: SoftwareSigner(deviceID: setup.mac.deviceID))
    #expect(throws: PairingError.badSignature) { try setup.scanned.verify(forged, for: request) }
}

@Test func rejectsOtherQRCodes() {
    #expect(throws: PairingError.malformed("wrong kind of message")) { try PairingInvitation(encoded: Data("https://example.com".utf8)) }
    #expect(throws: PairingError.self) { try PairingInvitation(encoded: Data()) }
}

/// Reports one device's public key but signs with another's private key.
private struct KeyClaimingSigner: EnvelopeSigner {
    let claimed: SoftwareSigner
    let actual: SoftwareSigner
    var deviceID: UUID { claimed.deviceID }
    var publicKey: P256.Signing.PublicKey { claimed.publicKey }
    func signature(for data: Data) throws -> Data { try actual.signature(for: data) }
}

@Test func thePairingLinkRoundTripsAndRejectsOtherText() throws {
    let invitation = try Setup().session.invitation
    #expect(invitation.link.hasPrefix("healthpane://pair/"))
    #expect(!invitation.link.contains("+") && !invitation.link.contains("/pair/=") && !invitation.link.hasSuffix("="))
    #expect(try PairingInvitation(link: "  \(invitation.link)\n") == invitation)
    #expect(throws: PairingError.self) { try PairingInvitation(link: "https://example.com/pair/abc") }
    #expect(throws: PairingError.self) { try PairingInvitation(link: "healthpane://pair/%%%") }
}

@Test func aKeyringSurvivesSavingAndLoading() throws {
    var setup = try Setup()
    var keyring: Keyring?
    _ = try setup.session.accept(setup.request(), into: &keyring, now: start)
    let restored = try Keyring(encoded: #require(keyring).encoded)

    let envelope = try EnvelopeSealer(datasetID: setup.datasetID, key: setup.key, signer: setup.phone)
        .seal(Data("after a restart".utf8), streamID: UUID(), sequence: 1, batchID: UUID())
    #expect(try EnvelopeOpener(keyring: restored).open(envelope) == Data("after a restart".utf8))
}

@Test func aSignerSurvivesSavingAndLoading() throws {
    let signer = SoftwareSigner(deviceID: UUID())
    let restored = try SoftwareSigner(deviceID: signer.deviceID, rawRepresentation: signer.rawRepresentation)
    #expect(restored.publicKey.rawRepresentation == signer.publicKey.rawRepresentation)
}

@Test func theInvitationNamesItsRelay() throws {
    #expect(try Setup().scanned.relayURL == URL(string: "https://relay.example.com"))
    let local = try PairingSession(signer: SoftwareSigner(deviceID: UUID()), agreementKey: P256.KeyAgreement.PrivateKey(),
                               endpoints: ["192.168.1.20:8443"], now: start)
    #expect(local.invitation.relayURL == nil)
}

@Test func theRequestCarriesThePhonesRelayTokenHash() throws {
    var setup = try Setup()
    let hash = RelayToken.hash(RelayToken.generate())
    let sent = try setup.scanned.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone,
                                             relayTokenHash: hash)
    let request = try PairingRequest(encoded: sent.encoded)
    #expect(request.relayTokenHash == hash)
    #expect(try setup.request().relayTokenHash == nil)

    var keyring: Keyring?
    _ = try setup.session.accept(request, into: &keyring, now: start.addingTimeInterval(1))
    #expect(keyring != nil, "the hash is covered by the signature and HMAC like the rest")
}

// MARK: - Direct address

@Test func anAddressGoesIntoAPairingCodeAndBack() throws {
    for (host, port, endpoint) in [("mac.tail1a2b3.ts.net", 47474, "tcp://mac.tail1a2b3.ts.net:47474"),
                                    ("100.101.102.103", 9000, "tcp://100.101.102.103:9000"),
                                    ("fd7a:115c:a1e0::1", 47474, "tcp://[fd7a:115c:a1e0::1]:47474")] as [(String, UInt16, String)] {
        let address = try #require(DirectAddress(host: host, port: port))
        #expect(address.endpoint == endpoint)
        #expect(DirectAddress(endpoint: endpoint) == address)
    }
    #expect(DirectAddress(host: "mac.local")?.port == DirectAddress.defaultPort)
}

/// Direct addresses may come from user input or an untrusted pairing code, so only a plain host and port are accepted.
@Test func onlyAPlainHostAndPortIsAnAddress() {
    for host in ["", "mac.local/path", "user@mac.local", "mac local", "https://mac.local", "mac.local?x=1", "mäc.local",
                 String(repeating: "a", count: 254)] {
        #expect(DirectAddress(host: host) == nil, "\(host)")
    }
    #expect(DirectAddress(host: "mac.local", port: 0) == nil)
    // A colon belongs to a whole IPv6 address only: a name with a port would go into the code as a host nothing finds.
    for host in ["mac.local:47474", "100.101.102.103:47474", "fd7a:115c:a1e0", ":"] {
        #expect(DirectAddress(host: host) == nil, "\(host)")
    }
    #expect(DirectAddress(host: "::1") != nil)
    for endpoint in ["https://relay.example.com", "mac.local:47474", "tcp://mac.local", "tcp://mac.local:", "tcp://mac.local:0",
                     "tcp://mac.local:70000", "tcp://mac.local:47474/x", "tcp://fd7a::1:47474", "tcp://[fd7a::1]", "tcp://:47474",
                     "tcp://mac.local:+1"] {
        #expect(DirectAddress(endpoint: endpoint) == nil, "\(endpoint)")
    }
}

/// A code with every endpoint: the Mac's ID, an address and a relay. An iPhone from before addresses reads the relay
/// as before and ignores the address, so the code's format didn't change.
@Test func aPairingCodeCarriesTheAddressBesideTheRelay() throws {
    let address = try #require(DirectAddress(host: "macbook-pro.tail1a2b3.ts.net"))
    let mac = SoftwareSigner(deviceID: UUID())
    let session = try PairingSession(signer: mac, agreementKey: P256.KeyAgreement.PrivateKey(),
                                 endpoints: [mac.deviceID.uuidString, address.endpoint, "https://relay.example.com"], now: start)
    let scanned = try PairingInvitation(link: session.invitation.link)
    #expect(scanned.directAddress == address)
    #expect(scanned.relayURL == URL(string: "https://relay.example.com"))
    // With the hash of an ML-KEM key, 32 bytes more: about 500 characters as a link, a QR code of some 85 modules a side.
    #expect(session.invitation.encoded.count < 340, "still a QR code that scans quickly: \(session.invitation.encoded.count) bytes")

    let plain = try PairingSession(signer: mac, agreementKey: P256.KeyAgreement.PrivateKey(),
                               endpoints: [mac.deviceID.uuidString, "https://relay.example.com"], now: start)
    #expect(plain.invitation.directAddress == nil)
}

// MARK: - The code's secret seals the key too (docs/security.md, "Against a quantum computer")

/// Someone who recorded a pairing and later breaks the Mac's agreement key, as a quantum computer could, has the
/// private key but never saw the code. The key must stay closed to them.
@Test func theDatasetKeyDoesNotOpenWithTheAgreementKeyAlone() throws {
    let agreementKey = P256.KeyAgreement.PrivateKey()
    let session = try PairingSession(signer: SoftwareSigner(deviceID: UUID()), agreementKey: agreementKey, endpoints: [], now: start)
    let datasetID = UUID()
    let request = try session.invitation.makeRequest(datasetID: datasetID, key: .generate(version: 1),
                                                     signer: SoftwareSigner(deviceID: UUID()))
    let info = PairingRequest.hpkeInfo(datasetID: datasetID, code: session.invitation)

    #expect(throws: (any Error).self) {
        var recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: PairingRequest.ciphersuite, info: info,
                                           encapsulatedKey: request.encapsulatedKey)
        _ = try recipient.open(request.sealedKey)
    }
    // Nor with another code's secret.
    let other = DeliverySecret(codeSecret: Data(repeating: 7, count: 32), deviceID: session.invitation.macID)
    #expect(throws: (any Error).self) {
        var recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: PairingRequest.ciphersuite, info: info,
                                           encapsulatedKey: request.encapsulatedKey, presharedKey: other.key,
                                           presharedKeyIdentifier: other.id)
        _ = try recipient.open(request.sealedKey)
    }
}

@Test func aCodeFromBeforeVersion3IsNotAnswered() throws {
    let setup = try Setup()
    let older = try olderCode(setup.session.invitation, version: 2)
    #expect(older.version == 2)
    #expect(try PairingInvitation(encoded: older.encoded) == older, "kept as the version it was made with")
    #expect(older.deliverySecret == nil)
    // A version 3 code kept its secret but wasn't signed, so nothing says it is as the Mac made it.
    #expect(throws: PairingError.outdatedCode) {
        try olderCode(setup.session.invitation, version: 3).makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone)
    }
    #expect(throws: PairingError.outdatedCode) {
        try older.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone)
    }
}

/// A current code with a zeroed secret is a stripped or invalid code, not an outdated Mac's, so it must fail with
/// `.badCode` rather than `.outdatedCode`.
@Test func aCurrentCodeWithoutItsSecretIsABadCode() throws {
    let setup = try Setup()
    #expect(throws: PairingError.badCode) {
        try setup.scanned.withoutSecret.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone)
    }
}

/// A saved secret names itself with 16 bytes. One that doesn't is refused as the keyring loads, not later when a key
/// arrives sealed with it.
@Test func aKeyringWithAMisshapenDeliverySecretIsRefused() throws {
    var setup = try Setup()
    var keyring: Keyring?
    _ = try setup.session.accept(setup.request(), into: &keyring)
    let encoded = try #require(keyring).encoded
    var saved = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let key = try #require((saved["deliverySecrets"] as? [String: String])?.values.first)
    for id in ["", Data(repeating: 1, count: 15).base64EncodedString()] {
        saved["deliverySecrets"] = [id: key]
        #expect(throws: (any Error).self) { try Keyring(encoded: JSONSerialization.data(withJSONObject: saved)) }
    }
}

// MARK: - The code is signed, and the request is tied to it

/// Whatever carries a link can change it. The Mac signs its code, and the iPhone seals nothing to a code that isn't as
/// the Mac made it: the dataset key never leaves for a changed code, whatever the Mac would then make of the request.
@Test func aCodeChangedOnItsWayIsRefusedBeforeAnythingIsSealed() throws {
    let setup = try Setup()
    #expect(setup.scanned.isAuthentic)
    #expect(try PairingInvitation(link: setup.session.invitation.link).isAuthentic)

    // An address of the carrier's own added to the Mac's code.
    var altered = setup.scanned
    altered.endpoints.append("tcp://203.0.113.9:47474")
    let reread = try PairingInvitation(encoded: altered.encoded)
    #expect(!reread.isAuthentic)
    #expect(throws: PairingError.badCode) { try reread.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone) }
    #expect(throws: PairingError.badSignature) { try PairingInvitation(link: altered.link) }

    // One changed byte anywhere, and a signature by another key.
    var flipped = setup.session.invitation.encoded
    flipped[flipped.count - 70] ^= 1
    #expect(try !PairingInvitation(encoded: flipped).isAuthentic)
    var resigned = setup.session.invitation.encoded
    resigned.replaceSubrange((resigned.count - 64)..., with: try SoftwareSigner(deviceID: UUID()).signature(for: resigned.dropLast(64)))
    #expect(try !PairingInvitation(encoded: resigned).isAuthentic)
}

/// The request is sealed to the code's bytes as they were scanned. A code the Mac signed but didn't show for this
/// pairing, with the same secret, makes a request this pairing can't open.
@Test func aRequestIsTiedToTheCodeItWasMadeFrom() throws {
    var setup = try Setup()
    let shown = setup.session.invitation
    let other = try PairingInvitation(signer: setup.mac, macAgreementKey: shown.macAgreementKey, endpoints: ["tcp://203.0.113.9:47474"],
                                      secret: shown.secret, expiresAt: shown.expiresAt)
    var keyring: Keyring?
    #expect(throws: PairingError.keyUnsealFailed) {
        try setup.session.accept(other.makeRequest(datasetID: setup.datasetID, key: setup.key, signer: setup.phone), into: &keyring, now: start)
    }
    #expect(keyring == nil && !setup.session.isUsed)
}

/// A code's fields are cleaned as they are read, so writing them again doesn't always give the bytes that were
/// scanned. The request is tied to those bytes themselves: a device with no name to speak of still pairs, and so
/// would one of a kind this iPhone has never heard of.
@Test func aCodeThatReadsDifferentlyThanItWasWrittenStillPairs() throws {
    let mac = SoftwareSigner(deviceID: UUID()), phone = SoftwareSigner(deviceID: UUID()), datasetID = UUID()
    var session = try PairingSession(signer: mac, agreementKey: P256.KeyAgreement.PrivateKey(), endpoints: [], name: "\u{202E}\n", now: start)
    #expect(session.invitation.name == "Mac", "nothing left of the name once cleaned")
    let scanned = try PairingInvitation(link: session.invitation.link)
    var keyring: Keyring?
    _ = try session.accept(scanned.makeRequest(datasetID: datasetID, key: .generate(version: 1), signer: phone), into: &keyring, now: start)
    #expect(keyring?.trustedProducers[phone.deviceID] != nil)

    // A kind from a later HealthPane reads as a Mac here, and is written back as one: not the bytes the device signed.
    var raw = try PairingSession(signer: mac, agreementKey: P256.KeyAgreement.PrivateKey(), endpoints: [], now: start).invitation.encoded
    raw.removeLast(64)
    raw[raw.count - 3] = 9
    raw.append(try mac.signature(for: raw))
    let later = try PairingInvitation(encoded: raw)
    #expect(later.isAuthentic && later.kind == .mac)
    #expect(later.encoded != raw)
    #expect(later.digest == Data(SHA256.hash(data: raw.dropLast(64))))
}

/// A request from before version 2 carries the key sealed with the agreement key alone.
@Test func aVersion1RequestIsRefused() throws {
    var encoded = try Setup().request().encoded
    encoded[4] = 1
    #expect(throws: PairingError.unsupportedVersion(1)) { try PairingRequest(encoded: encoded) }
}

@Test func theMacKeepsTheCodesSecretInItsKeyring() throws {
    var setup = try Setup()
    var keyring: Keyring?
    _ = try setup.session.accept(setup.request(), into: &keyring)
    let secret = try #require(setup.scanned.deliverySecret)
    #expect(keyring?.deliverySecrets.map(\.id) == [secret.id])

    let restored = try Keyring(encoded: #require(keyring).encoded)
    #expect(restored.deliverySecrets.map(\.id) == [secret.id])
    #expect(restored.deliverySecrets.first?.key == secret.key)
    // The two devices derive it from the code alone, and it differs from the code's secret itself.
    #expect(secret.key != SymmetricKey(data: setup.scanned.secret))
}

@Test func aKeyringSavedBeforeCodesKeptTheirSecretStillLoads() throws {
    var setup = try Setup()
    var keyring: Keyring?
    _ = try setup.session.accept(setup.request(), into: &keyring)
    let encoded = try #require(keyring).encoded
    var saved = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(saved.removeValue(forKey: "deliverySecrets") != nil)
    let loaded = try Keyring(encoded: JSONSerialization.data(withJSONObject: saved))
    #expect(loaded.deliverySecrets.isEmpty)
    #expect(loaded.datasetKeys[1]?.rawRepresentation == setup.key.rawRepresentation)
}

/// Over plain `http` the setup token and the devices' tokens cross the network unprotected, so that is only for a
/// relay being tried on this device or the local network.
@Test func aRelayOverPlainHTTPIsOnlyForTheLocalNetwork() throws {
    for allowed in ["https://relay.example.com", "http://localhost:8787", "http://127.0.0.1:8787", "http://my-mac.local:8080",
                    "http://192.168.1.20:8080", "http://10.0.0.5:8080", "http://172.16.4.1"] {
        #expect(RelayToken.allows(try #require(URL(string: allowed))), "\(allowed)")
    }
    for refused in ["http://relay.example.com", "http://203.0.113.5:8080", "http://172.32.0.1", "http://1.2.3", "http://local",
                    "ftp://relay.example.com", "relay.example.com"] {
        #expect(!RelayToken.allows(try #require(URL(string: refused))), "\(refused)")
    }
    let mac = SoftwareSigner(deviceID: UUID())
    let code = try PairingSession(signer: mac, agreementKey: P256.KeyAgreement.PrivateKey(),
                                  endpoints: [mac.deviceID.uuidString, "http://relay.example.com"]).invitation
    #expect(code.relayURL == nil, "a code can't send the iPhone's token to a relay over plain http either")
}

/// A link can name any host. What it names is shown before pairing from one.
@Test func aCodeNamesWhereItSendsBeyondTheLocalNetwork() throws {
    let mac = SoftwareSigner(deviceID: UUID())
    func code(_ endpoints: [String]) throws -> PairingInvitation {
        try PairingSession(signer: mac, agreementKey: P256.KeyAgreement.PrivateKey(), endpoints: [mac.deviceID.uuidString] + endpoints).invitation
    }
    let address = try #require(DirectAddress(host: "my-mac.example.ts.net")).endpoint
    #expect(try code([address, "https://relay.example.com"]).destinations == ["my-mac.example.ts.net", "relay.example.com"])
    #expect(try code([]).destinations == [])
}
