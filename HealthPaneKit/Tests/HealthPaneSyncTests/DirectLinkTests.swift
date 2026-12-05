#if canImport(Network)
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import HealthPaneSecurity
import Network
import Testing
@testable import HealthPaneSync

/// The direct link over a real connection on this machine: the Mac's server on a port, the iPhone's client at an
/// address. Serialized, and each test on its own port, so they can't take each other's.
@Suite(.serialized) struct DirectLinkTests {
    /// Starts a server and waits until it listens (or gave up). Returns the port an address can use, if any.
    private func start(_ server: DirectServer) async -> UInt16? {
        await withCheckedContinuation { continuation in
            let once = Once()
            server.start { state, port in
                switch state {
                case .ready: if once.first() { continuation.resume(returning: port) }
                case .failed, .cancelled: if once.first() { continuation.resume(returning: nil) }
                default: break
                }
            }
        }
    }

    private func port() -> UInt16 { UInt16.random(in: 20_000..<60_000) }

    /// A Mac that isn't on this network (nothing advertises this ID) is still reached at its address.
    @Test func reachesTheMacAtItsAddress() async throws {
        let port = port()
        let server = try DirectServer(macID: UUID(), port: port) { message in
            message == .reportRequest(Data()) ? .report(Data("here".utf8)) : .failed("unexpected")
        }
        defer { server.stop() }
        #expect(await start(server) == port)

        let address = try #require(DirectAddress(host: "127.0.0.1", port: port))
        let client = DirectClient(macID: UUID(), address: address, timeout: .seconds(5))
        #expect(try await client.send(.reportRequest(Data())) == .report(Data("here".utf8)))
    }

    /// Explicit report fetches use a longer timeout to allow the Mac to rebuild its report after receiving data,
    /// while short timeouts still terminate promptly across multiple candidate endpoints.
    @Test func aSlowReportIsWaitedForWhenAsked() async throws {
        let port = port()
        let mac = SoftwareSigner(deviceID: UUID()), phone = SoftwareSigner(deviceID: UUID())
        let report = try sealedReport(by: mac)
        let server = try DirectServer(macID: mac.deviceID, port: port) { _ in
            try? await Task.sleep(for: .milliseconds(600))
            return .report(report)
        }
        defer { server.stop() }
        #expect(await start(server) == port)

        let address = try #require(DirectAddress(host: "127.0.0.1", port: port))
        let hurried = DirectTransport(macID: mac.deviceID, macKey: mac.publicKey, signer: phone, address: address,
                                      reportTimeout: .milliseconds(150))
        await #expect(throws: (any Error).self) { try await hurried.fetchReport(from: mac.deviceID) }
        let patient = DirectTransport(macID: mac.deviceID, macKey: mac.publicKey, signer: phone, address: address, reportTimeout: .seconds(5))
        #expect(try await patient.fetchReport(from: mac.deviceID) == report)
    }

    private func sealedReport(by mac: SoftwareSigner) throws -> Data {
        try EnvelopeSealer(datasetID: UUID(), key: .generate(version: 1), signer: mac)
            .seal(Data("report".utf8), streamID: mac.deviceID, sequence: 1, batchID: UUID()).encoded
    }

    /// The Mac hands its report only to an iPhone it is paired with, so the iPhone signs what it asks. And only a
    /// report the Mac signed is its answer: something else answering in its place with anything else gets no say, so
    /// the report the Mac left on the relay is still looked for.
    @Test func theReportIsAskedForSignedAndTakenOnlyFromTheMac() async throws {
        let port = port()
        let mac = SoftwareSigner(deviceID: UUID()), phone = SoftwareSigner(deviceID: UUID())
        let report = try sealedReport(by: mac), forged = try sealedReport(by: SoftwareSigner(deviceID: mac.deviceID))
        let answer = Answer(.report(Data("junk".utf8)))
        let server = try DirectServer(macID: mac.deviceID, port: port) { message in
            guard case .reportRequest(let bytes) = message, let request = try? ReportRequest(encoded: bytes),
                  request.isValid(askedOf: mac.deviceID, trusted: [phone.deviceID: phone.publicKey]) else { return .failed("unsigned") }
            return await answer.value
        }
        defer { server.stop() }
        #expect(await start(server) == port)

        let address = try #require(DirectAddress(host: "127.0.0.1", port: port))
        let transport = DirectTransport(macID: mac.deviceID, macKey: mac.publicKey, signer: phone, address: address, reportTimeout: .seconds(5))
        await #expect(throws: DirectLink.Failure.unexpectedReply) { try await transport.fetchReport(from: mac.deviceID) }
        await answer.set(.report(forged))
        await #expect(throws: DirectLink.Failure.unexpectedReply) { try await transport.fetchReport(from: mac.deviceID) }
        await answer.set(.report(report))
        #expect(try await transport.fetchReport(from: mac.deviceID) == report)
        await answer.set(.report(Data()))
        #expect(try await transport.fetchReport(from: mac.deviceID) == nil)
    }

    private actor Answer {
        var value: WireMessage
        init(_ value: WireMessage) { self.value = value }
        func set(_ value: WireMessage) { self.value = value }
    }

    /// A saved address can go stale: the Mac lost its port and is found on the local network only, and something else
    /// answers at the address. Connecting there first mustn't end it: the reply that counts is the Mac's, by the other way.
    @Test func whenWhatAnswersFirstIsNotTheMacTheOtherWayIsTried() async throws {
        let stalePort = port(), macPort = port()
        let other = try DirectServer(macID: UUID(), port: stalePort) { _ in .failed("not your Mac") }
        let mac = try DirectServer(macID: UUID(), port: macPort) { _ in .report(Data("the Mac".utf8)) }
        defer { other.stop(); mac.stop() }
        #expect(await start(other) == stalePort)
        #expect(await start(mac) == macPort)

        func endpoint(_ port: UInt16) throws -> NWEndpoint { .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port))) }
        // Either may connect first; several tries make sure the other one did at least once.
        for _ in 0..<12 {
            let client = DirectClient(endpoints: [try endpoint(stalePort), try endpoint(macPort)], timeout: .seconds(5))
            let reply = try await client.send(.reportRequest(Data())) { if case .report = $0 { true } else { false } }
            #expect(reply == .report(Data("the Mac".utf8)))
        }
        // With no answer that counts anywhere, the reply there was comes back, for its reason to be shown.
        let alone = DirectClient(endpoints: [try endpoint(stalePort)], timeout: .seconds(5))
        #expect(try await alone.send(.reportRequest(Data())) { _ in false } == .failed("not your Mac"))
    }

    /// What answers at a stale address may also take the connection and then say nothing. It mustn't use up the whole
    /// time: the other way, where the Mac is, still gets its turn.
    @Test func whenWhatConnectsFirstSaysNothingTheOtherWayIsStillTried() async throws {
        let stalePort = port(), macPort = port()
        let silent = try DirectServer(macID: UUID(), port: stalePort) { _ in
            try? await Task.sleep(for: .seconds(20))
            return .failed("too late")
        }
        let mac = try DirectServer(macID: UUID(), port: macPort) { _ in .report(Data("the Mac".utf8)) }
        defer { silent.stop(); mac.stop() }
        #expect(await start(silent) == stalePort)
        #expect(await start(mac) == macPort)

        func endpoint(_ port: UInt16) throws -> NWEndpoint { .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port))) }
        // Either may connect first; several tries make sure the silent one did at least once.
        for _ in 0..<8 {
            let client = DirectClient(endpoints: [try endpoint(stalePort), try endpoint(macPort)], timeout: .seconds(1))
            let reply = try await client.send(.reportRequest(Data())) { if case .report = $0 { true } else { false } }
            #expect(reply == .report(Data("the Mac".utf8)))
        }
    }

    @Test func withoutAnAddressAMacOffTheNetworkIsUnreachable() async throws {
        let client = DirectClient(macID: UUID(), timeout: .milliseconds(500))
        await #expect(throws: DirectLink.Failure.unreachable) { try await client.send(.reportRequest(Data())) }
    }

    /// With a relay to take the envelope, a Mac that doesn't connect is given up on well before the whole time is up:
    /// it would otherwise use half of a background wake.
    @Test func aMacThatDoesNotConnectIsGivenUpOnSooner() async throws {
        let client = DirectClient(macID: UUID(), timeout: .seconds(10), connectTimeout: .milliseconds(300))
        let started = Date()
        await #expect(throws: DirectLink.Failure.unreachable) { try await client.send(.reportRequest(Data())) }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    /// The shorter wait is for connecting only. A Mac that connected and is slow to answer keeps the whole time.
    @Test func aMacThatConnectedKeepsTheWholeTimeToAnswer() async throws {
        let port = port()
        let slow = try DirectServer(macID: UUID(), port: port) { _ in
            try? await Task.sleep(for: .seconds(1))
            return .report(Data("here".utf8))
        }
        defer { slow.stop() }
        #expect(await start(slow) == port)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)))
        let client = DirectClient(endpoints: [endpoint], timeout: .seconds(5), connectTimeout: .milliseconds(300))
        #expect(try await client.send(.reportRequest(Data())) == .report(Data("here".utf8)))
    }

    /// Something else holds the port: the server still listens, for the local network, and says it has no port for
    /// an address, so the Mac doesn't put one in a pairing code.
    @Test func listensWithoutThePortWhenItIsTaken() async throws {
        let port = port()
        let first = try DirectServer(macID: UUID(), port: port) { _ in .failed("first") }
        defer { first.stop() }
        #expect(await start(first) == port)

        let second = try DirectServer(macID: UUID(), port: port) { _ in .failed("second") }
        defer { second.stop() }
        #expect(await start(second) == nil)
    }

    /// Anything that can reach the port can connect and stall. Past the limit a new connection is dropped at once,
    /// and the server serves again as soon as one ends.
    @Test func dropsConnectionsPastItsLimit() async throws {
        let port = port()
        let server = try DirectServer(macID: UUID(), port: port, maxConnections: 1) { _ in .report(Data()) }
        defer { server.stop() }
        #expect(await start(server) == port)
        let address = try #require(DirectAddress(host: "127.0.0.1", port: port))
        let client = DirectClient(macID: UUID(), address: address, timeout: .seconds(5))

        // One connection that sends nothing holds the only place.
        let idle = NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)), using: .tcp)
        let queue = DispatchQueue(label: "idle")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = Once()
            idle.stateUpdateHandler = { state in
                if case .ready = state, once.first() { continuation.resume() }
            }
            idle.start(queue: queue)
        }
        await #expect(throws: (any Error).self) { try await client.send(.reportRequest(Data())) }

        idle.cancel()
        // The server notices the idle connection closing a moment later.
        var served = false
        for _ in 0..<20 where !served {
            try await Task.sleep(for: .milliseconds(100))
            served = (try? await client.send(.reportRequest(Data()))) == .report(Data())
        }
        #expect(served)
    }
}

/// `true` the first time only, from any thread.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
#endif
