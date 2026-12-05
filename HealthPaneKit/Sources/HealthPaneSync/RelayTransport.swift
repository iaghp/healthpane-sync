import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HealthPaneSecurity

/// Sends and receives sealed envelopes through a self-hosted HealthPane relay. See docs/relay.md.
/// The iPhone pushes; each Mac pulls and then acknowledges what it applied, so the relay can delete it.
/// The relay only ever sees sealed envelopes and this device's token.
public struct RelayTransport: SyncTransport {
    public enum Failure: Error, Equatable {
        /// The token is missing, wrong, or was revoked (401), or this device may not do that (403).
        case notAllowed
        /// The relay already has this batch ID with different bytes. A batch must be sealed only once.
        case conflictingEnvelope
        /// The Mac missed part of the history: envelopes after its cursor were deleted (it was away
        /// longer than the relay keeps them, or it was added after they were pruned), or its cursor is from
        /// another relay. Save `resumeAfter` as the cursor, call `requestResync()` so the phone sends
        /// everything again, and keep pulling.
        case historyUnavailable(resumeAfter: SyncCursor)
        /// The relay has no Apple push key, so it can't wake the phone (501). Waking through the relay
        /// is optional: treat this as "not set up", not as an error.
        case pushNotConfigured
        case refused(status: Int, message: String)
        case unexpectedReply
    }

    public enum DeviceRole: String, Codable, Sendable {
        case phone
        case mac
    }

    /// Which Apple push service a device token belongs to: builds run from Xcode use the sandbox
    /// (`development`); TestFlight and App Store builds use `production`.
    public enum PushEnvironment: String, Codable, Sendable {
        case development
        case production
    }

    public let baseURL: URL
    public let datasetID: UUID
    private let token: String
    private let session: URLSession

    public init(baseURL: URL, datasetID: UUID, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.datasetID = datasetID
        self.token = token
        self.session = session
    }

    // MARK: Envelopes

    public func push(_ envelope: SealedEnvelope) async throws {
        _ = try await request("POST", "envelopes", body: envelope.encoded, contentType: "application/octet-stream")
    }

    /// The cursor is the relay's position of the last envelope returned, in the relay's own arrival order.
    public func pull(after cursor: SyncCursor?) async throws -> PullResult {
        let after = cursor.flatMap { Int64(String(decoding: $0.token, as: UTF8.self)) } ?? 0
        let data = try await request("GET", "envelopes?after=\(after)")
        guard let page = try? JSONDecoder().decode(EnvelopePage.self, from: data) else { throw Failure.unexpectedReply }
        // Handed on as they are: the Inbox parses and checks each one.
        return PullResult(envelopes: page.envelopes.map(\.data), cursor: Self.cursor(page.next), hasMore: page.hasMore)
    }

    /// Tells the relay this Mac has everything up to `cursor` safely stored. Once every Mac in the
    /// dataset has, the relay deletes those envelopes. `RelayInbound` calls it.
    public func acknowledge(_ cursor: SyncCursor) async throws {
        guard let position = Int64(String(decoding: cursor.token, as: UTF8.self)) else { return }
        _ = try await request("POST", "acks", json: ["position": position])
    }

    // MARK: History

    public struct Status: Codable, Equatable, Sendable {
        /// The highest position the relay has deleted. A cursor before it has missed something.
        public var floor: Int64
        public var latest: Int64
        public var resyncRequested: Bool
        public var acknowledged: Int64?

        /// True when every Mac has acknowledged all stored envelopes (distinct from `floor`, which retention
        /// can advance). Relays that omit `acknowledged` report `false` so the phone keeps showing pending relay state.
        public var everythingCollected: Bool { (acknowledged ?? 0) >= latest }
    }

    public func status() async throws -> Status {
        let data = try await request("GET", "")
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { throw Failure.unexpectedReply }
        return status
    }

    /// A Mac that got `historyUnavailable` asks the phone to send everything again.
    public func requestResync() async throws {
        _ = try await request("POST", "resync")
    }

    /// The phone calls this once it has started sending everything again (a new stream from scratch).
    public func clearResync() async throws {
        _ = try await request("DELETE", "resync")
    }

    // MARK: Verify reports

    /// A Mac leaves its latest Verify report for the phone, replacing the last. `report` is sealed and signed by the Mac.
    public func leaveReport(_ report: Data) async throws {
        _ = try await request("PUT", "report", body: report, contentType: "application/octet-stream")
    }

    public func fetchReport(from macID: UUID) async throws -> Data? {
        do {
            return try await request("GET", "report/\(macID.uuidString)")
        } catch Failure.refused(status: 404, _) {
            return nil
        }
    }

    // MARK: Devices

    public func registerDevice(_ deviceID: UUID, role: DeviceRole, tokenHash: String) async throws {
        let body = DeviceRegistration(deviceID: deviceID, role: role, tokenHash: tokenHash)
        _ = try await request("POST", "devices", body: try JSONEncoder().encode(body), contentType: "application/json")
    }

    public func removeDevice(_ deviceID: UUID) async throws {
        _ = try await request("DELETE", "devices/\(deviceID.uuidString)")
    }

    // MARK: Waking the phone

    /// Registers or updates this device's APNs push token on the relay; call on launch since tokens can rotate.
    public func registerPushToken(_ pushToken: Data, environment: PushEnvironment) async throws {
        let body = PushTokenRegistration(token: pushToken.map { String(format: "%02x", $0) }.joined(), environment: environment)
        _ = try await request("PUT", "push-token", body: try JSONEncoder().encode(body), contentType: "application/json")
    }

    /// Requests a silent push to all registered phones in the dataset (carries no Health data).
    /// Throws `pushNotConfigured` (501) or `refused(status: 429, …)` when rate-limited.
    public func wakePhones() async throws {
        _ = try await request("POST", "wake")
    }

    // MARK: HTTP

    private func request(_ method: String, _ path: String, json: [String: Int64]) async throws -> Data {
        try await request(method, path, body: try JSONEncoder().encode(json), contentType: "application/json")
    }

    private func request(_ method: String, _ path: String, body: Data? = nil, contentType: String? = nil) async throws -> Data {
        let dataset = "v1/datasets/\(datasetID.uuidString)"
        let url = URL(string: path.isEmpty ? dataset : "\(dataset)/\(path)", relativeTo: Self.directory(baseURL))!
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.httpBody = body
        return try await Self.send(request, session: session)
    }

    private static func send(_ request: URLRequest, session: URLSession) async throws -> Data {
        let running = RunningRequest()
        let (data, response): (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: Failure.unexpectedReply)
                    }
                }
                running.start(task)
            }
        } onCancel: {
            running.cancel()
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw Failure.unexpectedReply }
        switch status {
        case 200..<300: return data
        case 401, 403: throw Failure.notAllowed
        case 409: throw Failure.conflictingEnvelope
        case 501: throw Failure.pushNotConfigured
        case 410:
            guard let gone = try? JSONDecoder().decode(HistoryGone.self, from: data) else { throw Failure.unexpectedReply }
            throw Failure.historyUnavailable(resumeAfter: Self.cursor(gone.resumeAfter))
        default: throw Failure.refused(status: status, message: String(decoding: data, as: UTF8.self))
        }
    }

    /// The base URL with a trailing slash, so relative paths are added to it rather than replacing its last part.
    private static func directory(_ url: URL) -> URL {
        url.absoluteString.hasSuffix("/") ? url : URL(string: url.absoluteString + "/")!
    }

    public static func cursor(_ position: Int64) -> SyncCursor {
        SyncCursor(token: Data(String(position).utf8))
    }
}

struct EnvelopePage: Codable {
    struct Entry: Codable {
        var position: Int64
        /// The envelope's bytes (base64 in JSON).
        var data: Data
    }

    var envelopes: [Entry]
    /// Pass as `after` to continue.
    var next: Int64
    var hasMore: Bool
}

struct HistoryGone: Codable {
    var resumeAfter: Int64
}

/// `PUT …/push-token` body. `token` is the push token in lowercase hex, as Apple's push service expects it.
struct PushTokenRegistration: Codable {
    var token: String
    var environment: RelayTransport.PushEnvironment
}

struct DeviceRegistration: Codable {
    var deviceID: UUID
    var role: RelayTransport.DeviceRole
    var tokenHash: String
}

/// Carries a task's cancellation to its `URLSessionDataTask`, also when it comes before `resume()`.
private final class RunningRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var isCancelled = false

    func start(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        let cancelled = isCancelled
        lock.unlock()
        task.resume()
        if cancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }
}
