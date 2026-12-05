#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import HealthPaneSecurity

@Suite struct ReportRequestTests {
    let phone = SoftwareSigner(deviceID: UUID()), mac = UUID(), now = Date(timeIntervalSince1970: 1_700_000_000)

    /// The report's header names the dataset, so it is handed only to an iPhone the device is paired with.
    @Test func onlyAPairedPhonesFreshRequestToThisDeviceChecksOut() throws {
        let request = try ReportRequest(encoded: ReportRequest(asking: mac, signer: phone, now: now).encoded)
        let trusted = [phone.deviceID: phone.publicKey]
        #expect(request.requesterID == phone.deviceID)
        #expect(request.isValid(askedOf: mac, trusted: trusted, now: now.addingTimeInterval(60)))
        #expect(!request.isValid(askedOf: UUID(), trusted: trusted, now: now), "asked of another device")
        #expect(!request.isValid(askedOf: mac, trusted: [:], now: now), "from an iPhone this device isn't paired with")
        #expect(!request.isValid(askedOf: mac, trusted: [phone.deviceID: SoftwareSigner(deviceID: UUID()).publicKey], now: now),
                "under a paired iPhone's ID, signed by another key")
        #expect(!request.isValid(askedOf: mac, trusted: trusted, now: now.addingTimeInterval(600)), "recorded and sent again later")
    }

    @Test func whatIsNotARequestIsRefused() throws {
        // What anything on the network could send, and what an iPhone app from before requests were signed sends.
        #expect(throws: (any Error).self) { try ReportRequest(encoded: Data()) }
        let encoded = try ReportRequest(asking: mac, signer: phone, now: now).encoded
        #expect(throws: (any Error).self) { try ReportRequest(encoded: encoded + [0]) }
        var changed = encoded
        changed[10] ^= 1
        #expect(try !ReportRequest(encoded: changed).isValid(askedOf: mac, trusted: [phone.deviceID: phone.publicKey], now: now))
    }
}
