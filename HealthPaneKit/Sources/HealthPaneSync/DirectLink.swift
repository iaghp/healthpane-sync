#if canImport(Network)
import CryptoKit
import Foundation
import HealthPaneSecurity
import Network

/// The direct iPhone → Mac connection over the local network. See docs/direct-link.md.
/// The Mac advertises itself over Bonjour under its device ID, so the iPhone finds it by the ID
/// it scanned during pairing, whatever its IP address is today. Everything sent is already
/// sealed or authenticated, so the connection itself carries no secrets. The iPhone trusts
/// a reply only if it is signed by the Mac key it scanned.
public enum DirectLink {
    public static let serviceType = "_healthpane._tcp"

    public enum Failure: Error, Equatable {
        case unreachable
        case closed
        case refused(String)
        case unexpectedReply
        /// The answer said "stored" but wasn't signed by the paired Mac. The envelope stays queued.
        case unverifiedReceipt
    }
}

public struct DirectClient: Sendable {
    let endpoints: [NWEndpoint]
    let timeout: Duration
    /// The longest to wait for any way to connect, when that should be shorter than `timeout`. A Mac that is there
    /// connects in a second or so; one that isn't never says so, and waits out whatever time it is given.
    let connectTimeout: Duration?

    /// Whatever answers at `address` is trusted no more than anything on the local network: only a reply signed by
    /// the Mac's key counts.
    public init(macID: UUID, address: DirectAddress? = nil, timeout: Duration = .seconds(15), connectTimeout: Duration? = nil) {
        var endpoints: [NWEndpoint] = [.service(name: macID.uuidString, type: DirectLink.serviceType, domain: "local.", interface: nil)]
        if let address, let port = NWEndpoint.Port(rawValue: address.port) {
            endpoints.append(.hostPort(host: NWEndpoint.Host(address.host), port: port))
        }
        self.endpoints = endpoints
        self.timeout = timeout
        self.connectTimeout = connectTimeout
    }

    init(endpoints: [NWEndpoint], timeout: Duration, connectTimeout: Duration? = nil) {
        self.endpoints = endpoints
        self.timeout = timeout
        self.connectTimeout = connectTimeout
    }

    /// How long a way that lost the race gets to connect when the winner's answer wasn't the Mac's. A Mac that is
    /// there connects well within it, and one that isn't doesn't hold up a refusal the Mac really sent.
    static let secondTryTime: Duration = .seconds(3)

    /// Races all configured endpoints simultaneously so direct addresses do not wait on Bonjour discovery.
    /// If the first connected endpoint fails, stalls (capped at half the remaining timeout when alternates exist),
    /// or returns a reply rejected by `isAnswer`, remaining endpoints are tried sequentially. If none satisfy
    /// `isAnswer`, returns the first reply received or rethrows the first error.
    public func send(_ message: WireMessage, accepting isAnswer: @Sendable (WireMessage) -> Bool = { _ in true }) async throws -> WireMessage {
        let racing = endpoints.map { NWConnection(to: $0, using: .tcp) }
        // Made now, started only if needed, so the timeout and a cancellation reach them too.
        let spare = endpoints.map { NWConnection(to: $0, using: .tcp) }
        let queue = DispatchQueue(label: "HealthPane.DirectClient")
        let started = Date()
        let deadline = Deadline()
        // Set on `queue` once connections are canceled by the deadline or calling task.
        let stopped = Deadline()
        queue.asyncAfter(deadline: .now() + timeout.timeInterval) {
            deadline.pass()
            stopped.pass()
            for connection in racing + spare { connection.cancel() }
        }
        // Set, on the queue, as the first way connects, so the shorter wait below ends nothing that has begun.
        let connected = Deadline()
        if let connectTimeout {
            queue.asyncAfter(deadline: .now() + connectTimeout.timeInterval) {
                guard !connected.hasPassed else { return }
                deadline.pass()
                stopped.pass()
                for connection in racing + spare { connection.cancel() }
            }
        }
        defer { for connection in racing + spare { connection.cancel() } }
        do {
            return try await withTaskCancellationHandler {
                let winner = try await Self.firstReady(of: racing, on: queue, unless: stopped, marking: connected)
                let replied = Deadline()
                if racing.count > 1 {
                    let left = max(0, timeout.timeInterval - Date().timeIntervalSince(started))
                    queue.asyncAfter(deadline: .now() + left / 2) {
                        if !replied.hasPassed { winner.cancel() }
                    }
                }
                var outcome = await Self.exchange(message, over: winner)
                replied.pass()
                if case .success(let reply) = outcome, isAnswer(reply) { return reply }
                for (index, connection) in spare.enumerated() where racing[index] !== winner {
                    queue.asyncAfter(deadline: .now() + Self.secondTryTime.timeInterval) {
                        if connection.state != .ready { connection.cancel() }
                    }
                    guard let ready = try? await Self.firstReady(of: [connection], on: queue, unless: stopped) else { continue }
                    let second = await Self.exchange(message, over: ready)
                    if case .success(let reply) = second, isAnswer(reply) { return reply }
                    if case .failure = outcome, case .success = second { outcome = second }
                }
                return try outcome.get()
            } onCancel: {
                // Run on `queue` to match deadline cancellation, as `firstReady` relies on serialization.
                queue.async {
                    stopped.pass()
                    for connection in racing + spare { connection.cancel() }
                }
            }
        } catch where deadline.hasPassed {
            throw DirectLink.Failure.unreachable
        }
    }

    private static func exchange(_ message: WireMessage, over connection: NWConnection) async -> Result<WireMessage, any Error> {
        do {
            try await connection.send(message.encoded)
            return .success(try await connection.readMessage())
        } catch {
            return .failure(error)
        }
    }

    /// Serializes `stopped` checks and connection starts on `queue` because a connection canceled before
    /// starting never emits state updates.
    private static func firstReady(of connections: [NWConnection], on queue: DispatchQueue, unless stopped: Deadline,
                                   marking connected: Deadline? = nil) async throws -> NWConnection {
        let race = Race(runners: connections.count)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !stopped.hasPassed else {
                    continuation.resume(throwing: DirectLink.Failure.unreachable)
                    return
                }
                race.continuation = continuation
                for connection in connections {
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            guard let continuation = race.finish() else { return }
                            connected?.pass()
                            for other in connections where other !== connection { other.cancel() }
                            continuation.resume(returning: connection)
                        case .failed, .cancelled:
                            race.dropOne()
                        default:
                            break
                        }
                    }
                    connection.start(queue: queue)
                }
            }
        }
    }

    /// Which connection got there first. Only touched on the connections' queue, hence `@unchecked Sendable`.
    private final class Race: @unchecked Sendable {
        let runners: Int
        var out = 0
        var continuation: CheckedContinuation<NWConnection, any Error>?

        init(runners: Int) { self.runners = runners }

        func dropOne() {
            out += 1
            if out == runners { finish()?.resume(throwing: DirectLink.Failure.unreachable) }
        }

        /// The continuation to resume, once: `nil` when the race is already decided.
        func finish() -> CheckedContinuation<NWConnection, any Error>? {
            defer { continuation = nil }
            return continuation
        }
    }
}

public struct DirectTransport: SyncTransport {
    /// How long to wait for a Mac to connect when a relay can take the envelope if it doesn't. iOS gives a background
    /// wake about 30 seconds, and a Mac that is away would otherwise use 15 of them before the relay was tried. A Mac
    /// on the local network connects in well under a second, and one at an address over a VPN in a few; one that
    /// misses this gets the envelope from the relay within a minute.
    public static let connectTimeoutBesideRelay: Duration = .seconds(4)

    let client: DirectClient
    /// Short-timeout client for fetching Verify reports so an unreachable Mac does not stall an empty sync.
    /// A Mac with a large database may take a second or two to rebuild its report (`reportTimeout`).
    let reportClient: DirectClient
    let macID: UUID
    let macKey: P256.Signing.PublicKey
    let signer: any EnvelopeSigner

    public init(macID: UUID, macKey: P256.Signing.PublicKey, signer: any EnvelopeSigner, address: DirectAddress? = nil,
                reportTimeout: Duration = .seconds(3), connectTimeout: Duration? = nil) {
        client = DirectClient(macID: macID, address: address, connectTimeout: connectTimeout)
        reportClient = DirectClient(macID: macID, address: address, timeout: reportTimeout)
        self.macID = macID
        self.macKey = macKey
        self.signer = signer
    }

    /// Returns only once the Mac has sent a valid receipt for this exact envelope.
    public func push(_ envelope: SealedEnvelope) async throws {
        let bytes = envelope.encoded
        // Only a receipt the Mac signed is its answer: anything else, and the other way to it is tried.
        let reply = try await client.send(.envelope(bytes)) { [macID, macKey] reply in
            if case .accepted(let receipt) = reply { return DeliveryReceipt.isValid(receipt, for: bytes, macID: macID, macKey: macKey) }
            return false
        }
        switch reply {
        case .accepted(let receipt):
            guard DeliveryReceipt.isValid(receipt, for: bytes, macID: macID, macKey: macKey) else {
                throw DirectLink.Failure.unverifiedReceipt
            }
        case .failed(let reason):
            throw DirectLink.Failure.refused(reason)
        default:
            throw DirectLink.Failure.unexpectedReply
        }
    }

    /// Asks the Mac for its Verify report. A Mac from before Verify drops the connection at a message it doesn't
    /// know, which throws like an unreachable one: either way, no report.
    ///
    /// Only a report the Mac signed is its answer, or none at all: anything else answering in its place would
    /// otherwise keep the report the Mac left on the relay from being looked for.
    public func fetchReport(from macID: UUID) async throws -> Data? {
        let request = try ReportRequest(asking: self.macID, signer: signer).encoded
        let isAnswer: @Sendable (WireMessage) -> Bool = { [macID = self.macID, macKey] reply in
            guard case .report(let data) = reply else { return false }
            if data.isEmpty { return true }
            guard let envelope = try? SealedEnvelope(encoded: data) else { return false }
            return envelope.header.producerID == macID && envelope.isSigned(by: macKey)
        }
        let reply = try await reportClient.send(.reportRequest(request), accepting: isAnswer)
        guard isAnswer(reply), case .report(let data) = reply else { throw DirectLink.Failure.unexpectedReply }
        return data.isEmpty ? nil : data
    }

    /// The iPhone only sends; the Mac reads from its own `EnvelopeFolder`.
    public func pull(after cursor: SyncCursor?) async throws -> PullResult {
        PullResult(envelopes: [], cursor: cursor, hasMore: false)
    }
}

/// `NWListener` is documented as safe to use from any thread, hence `@unchecked Sendable`.
public final class DirectServer: @unchecked Sendable {
    public typealias Handler = @Sendable (WireMessage) async -> WireMessage

    /// A peer that connects and then stalls is dropped after this long.
    static let connectionTimeout: Duration = .seconds(30)
    /// Connections served at once. Anything that can reach the port can connect, and each may hold a message of up
    /// to 2 MB for `connectionTimeout`, so beyond this a new one is dropped at once. An iPhone sends one message per
    /// connection, one at a time; a dropped one is sent again on its next sync.
    public static let maxConnections = 16

    private let macID: UUID
    private let handler: Handler
    private let maxConnections: Int
    private let queue = DispatchQueue(label: "HealthPane.DirectServer")
    // The three below are only touched on `queue` once the server is started.
    private var listener: NWListener
    /// The port asked for, while the listener holds it: `nil` when none was asked for or it was taken.
    private var fixedPort: UInt16?
    private var connections = 0

    /// When something else holds `port`, the server listens on any port instead and is found by Bonjour only.
    public init(macID: UUID, port: UInt16? = nil, maxConnections: Int = DirectServer.maxConnections,
                handler: @escaping Handler) throws {
        self.macID = macID
        self.handler = handler
        self.maxConnections = maxConnections
        fixedPort = port
        listener = try Self.listener(on: port)
    }

    private static func listener(on port: UInt16?) throws -> NWListener {
        guard let port, let port = NWEndpoint.Port(rawValue: port) else { return try NWListener(using: .tcp) }
        return try NWListener(using: .tcp, on: port)
    }

    public func start(onStateChange: @escaping @Sendable (NWListener.State, UInt16?) -> Void = { _, _ in }) {
        queue.async { self.listen(onStateChange) }
    }

    private func listen(_ onStateChange: @escaping @Sendable (NWListener.State, UInt16?) -> Void) {
        listener.service = NWListener.Service(name: macID.uuidString, type: DirectLink.serviceType)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            // The port is taken: carry on without it, since the local network doesn't need it.
            if case .failed = state, fixedPort != nil, let any = try? Self.listener(on: nil) {
                fixedPort = nil
                listener.cancel()
                listener = any
                listen(onStateChange)
                return
            }
            onStateChange(state, fixedPort)
        }
        listener.start(queue: queue)
    }

    private func serve(_ connection: NWConnection) {
        guard connections < maxConnections else {
            connection.cancel()
            return
        }
        connections += 1
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + DirectServer.connectionTimeout.timeInterval) { connection.cancel() }
        let handler = handler, queue = queue
        Task {
            defer {
                connection.cancel()
                queue.async { self.connections -= 1 }
            }
            do {
                let request = try await connection.readMessage()
                try await connection.send(handler(request).encoded)
            } catch {
                // A peer that sends garbage, stalls or hangs up just loses its connection.
            }
        }
    }

    public func stop() {
        queue.async { self.listener.cancel() }
    }
}

extension NWConnection {
    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receive(exactly count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: DirectLink.Failure.closed)
                }
            }
        }
    }

    func readMessage() async throws -> WireMessage {
        let (type, length) = try WireMessage.header(try await receive(exactly: WireMessage.headerBytes))
        return try WireMessage(type: type, body: try await receive(exactly: length))
    }
}

/// Remembers whether a moment has come, such as a timeout firing, so the error it causes can be reported as a timeout.
private final class Deadline: @unchecked Sendable {
    private let lock = NSLock()
    private var passed = false

    func pass() { lock.withLock { passed = true } }
    var hasPassed: Bool { lock.withLock { passed } }
}

extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
#endif
