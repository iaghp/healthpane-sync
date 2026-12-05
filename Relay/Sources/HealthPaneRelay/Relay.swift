import Foundation
import HealthPaneSecurity
import Hummingbird

public struct RelayConfiguration: Sendable {
    /// Lets the first device of a new dataset register. After that, only registered devices can add others.
    public var setupToken: String
    public var databasePath: String?
    public var host = "0.0.0.0"
    public var port = 8080
    /// Envelopes not every Mac has acknowledged are deleted after this many days.
    public var retentionDays = 90
    /// A Mac that hasn't asked the relay anything for this many days stops holding envelopes back, while another is in use.
    public var absenceDays = 14
    /// The most envelope bytes kept for one dataset, so one dataset's uploads can't fill the disk. An upload beyond
    /// it is refused until a Mac collects, and the iPhone sends it again then. A first sync of several years of
    /// Health data is some hundreds of megabytes.
    public var maxDatasetBytes = RelayConfiguration.defaultMaxDatasetBytes
    public static let defaultMaxDatasetBytes = 2_000_000_000
    public var push: APNsConfiguration?

    public init(setupToken: String, databasePath: String?) {
        self.setupToken = setupToken
        self.databasePath = databasePath
    }
}

/// The relay stores and forwards sealed envelopes. It checks that each one parses and belongs to the
/// dataset in the URL, but it can't open them: it never has a dataset key or a device's signing key.
public enum Relay {
    static let defaultPageSize = 100
    static let maxPageSize = 500
    /// Rate limit for waking a dataset's phones (once per minute) to protect battery and avoid APNs throttling.
    static let wakeInterval: TimeInterval = 60
    /// Apple says not to assume a push token's size. Today's are 32 bytes; this leaves plenty of room.
    static let maxPushTokenBytes = 200
    /// A Verify report lists at most 200 differences, about 40 KB sealed.
    static let maxReportBytes = 256 * 1024

    public static func run(_ configuration: RelayConfiguration) async throws {
        let store = try await RelayStore.open(
            path: configuration.databasePath,
            retention: TimeInterval(configuration.retentionDays) * 24 * 60 * 60,
            absence: TimeInterval(configuration.absenceDays) * 24 * 60 * 60,
            maxDatasetBytes: configuration.maxDatasetBytes
        )
        let app = Application(
            router: router(store: store, setupToken: configuration.setupToken, sendPush: configuration.push.map { APNs($0).send }),
            configuration: .init(address: .hostname(configuration.host, port: configuration.port), serverName: "healthpane-relay")
        )
        do {
            try await app.runService()
        } catch {
            try? await store.close()
            throw error
        }
        try await store.close()
    }

    public static func router(store: RelayStore, setupToken: String, sendPush: APNs.Send? = nil) -> Router<BasicRequestContext> {
        let router = Router()

        router.get("v1/health") { _, _ in "ok" }

        let datasets = router.group("v1/datasets/:dataset")

        datasets.post("envelopes") { request, context -> EditedResponse<PushReply> in
            let (dataset, _) = try await authenticate(request, context, store)
            let data = Data(try await request.body.collect(upTo: SealedEnvelope.maxByteCount).readableBytesView)
            guard let envelope = try? SealedEnvelope(encoded: data) else {
                throw HTTPError(.badRequest, message: "Not a valid HealthPane envelope.")
            }
            guard envelope.header.datasetID.uuidString == dataset else {
                throw HTTPError(.badRequest, message: "The envelope belongs to another dataset.")
            }
            switch try await store.push(dataset: dataset, batch: envelope.header.batchID.uuidString, data: data) {
            case .stored(let position):
                return EditedResponse(status: .created, response: PushReply(position: position))
            case .alreadyStored(let position):
                return EditedResponse(status: .ok, response: PushReply(position: position))
            case .conflict:
                throw HTTPError(.conflict, message: "This batch ID is already stored with different contents.")
            case .full:
                throw HTTPError(.init(code: 507, reasonPhrase: "Insufficient Storage"), message: "This relay is holding all it keeps for one dataset. Open HealthPane on your Mac to collect it.")
            }
        }

        // 410 when the reader can't catch up from that position: see RelayStore.PullOutcome.
        datasets.get("envelopes") { request, context -> Response in
            let (dataset, device) = try await authenticateDevice(request, context, store)
            let after = request.uri.queryParameters.get("after", as: Int64.self) ?? 0
            let limit = min(max(request.uri.queryParameters.get("limit", as: Int.self) ?? defaultPageSize, 1), maxPageSize)
            switch try await store.pull(dataset: dataset, device: device.id, after: after, limit: limit) {
            case .page(let envelopes, let next, let hasMore):
                let page = EnvelopePage(envelopes: envelopes.map { .init(position: $0.position, data: $0.data) }, next: next, hasMore: hasMore)
                return try json(page, status: .ok)
            case .historyUnavailable(let resumeAfter):
                return try json(HistoryGone(resumeAfter: resumeAfter), status: .gone)
            }
        }

        datasets.post("acks") { request, context -> HTTPResponse.Status in
            let (dataset, device) = try await authenticateDevice(request, context, store)
            guard device.role == .mac else { throw HTTPError(.forbidden, message: "Only a Mac acknowledges envelopes.") }
            let ack = try await request.decode(as: Ack.self, context: context)
            guard try await store.acknowledge(dataset: dataset, device: device.id, position: ack.position) else {
                throw HTTPError(.badRequest, message: "That position is beyond what this relay has sent this Mac.")
            }
            return .noContent
        }

        datasets.get { request, context -> RelayStore.DatasetStatus in
            let (dataset, _) = try await authenticateDevice(request, context, store)
            return try await store.status(dataset: dataset)
        }

        datasets.post("resync") { request, context -> HTTPResponse.Status in
            let (dataset, _) = try await authenticateDevice(request, context, store)
            try await store.setResyncRequested(dataset: dataset, true)
            return .noContent
        }

        datasets.delete("resync") { request, context -> HTTPResponse.Status in
            let (dataset, _) = try await authenticateDevice(request, context, store)
            try await store.setResyncRequested(dataset: dataset, false)
            return .noContent
        }

        // The relay can't open it; it only checks that it is an envelope of this dataset, from this Mac.
        datasets.put("report") { request, context -> HTTPResponse.Status in
            let (dataset, device) = try await authenticateDevice(request, context, store)
            guard device.role == .mac else { throw HTTPError(.forbidden, message: "Only a Mac leaves a report.") }
            let data = Data(try await request.body.collect(upTo: maxReportBytes).readableBytesView)
            guard let envelope = try? SealedEnvelope(encoded: data), envelope.header.datasetID.uuidString == dataset,
                  envelope.header.producerID.uuidString == device.id else {
                throw HTTPError(.badRequest, message: "Not a HealthPane envelope from this Mac for this dataset.")
            }
            try await store.setReport(dataset: dataset, device: device.id, data: data)
            return .noContent
        }

        datasets.get("report/:device") { request, context -> Response in
            let (dataset, _) = try await authenticateDevice(request, context, store)
            let mac = try uuid(context.parameters.require("device"))
            guard let data = try await store.report(dataset: dataset, device: mac) else {
                throw HTTPError(.notFound, message: "No report from that Mac.")
            }
            return Response(status: .ok, headers: [.contentType: "application/octet-stream"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }

        // Phone tokens are rejected so a compromised phone cannot replace a Mac token or forge acknowledgments.
        datasets.post("devices") { request, context -> HTTPResponse.Status in
            let (dataset, sender) = try await authenticate(request, context, store, allowSetup: setupToken)
            guard sender?.role != .phone else { throw HTTPError(.forbidden, message: "Only a Mac, or the setup token, registers devices.") }
            let registration = try await request.decode(as: Registration.self, context: context)
            guard isHexHash(registration.tokenHash) else {
                throw HTTPError(.badRequest, message: "tokenHash must be 64 lowercase hex characters.")
            }
            // The sender is checked again as the device is written: reading the body took time.
            let senderHash = sender == nil ? nil : request.headers[.authorization].map { RelayToken.hash(String($0.dropFirst("Bearer ".count))) }
            guard try await store.register(
                dataset: dataset,
                device: registration.deviceID.uuidString,
                role: registration.role,
                tokenHash: registration.tokenHash,
                by: senderHash
            ) else { throw HTTPError(.unauthorized, message: "Unknown or revoked token.") }
            return .noContent
        }

        datasets.delete("devices/:device") { request, context -> HTTPResponse.Status in
            let (dataset, sender) = try await authenticateDevice(request, context, store)
            guard sender.role == .mac else { throw HTTPError(.forbidden, message: "Only a Mac removes devices.") }
            let device = try uuid(context.parameters.require("device"))
            try await store.remove(dataset: dataset, device: device)
            return .noContent
        }

        // Store the caller's APNs device token even when no push key is configured yet, so wake works once configured.
        datasets.put("push-token") { request, context -> HTTPResponse.Status in
            let (dataset, device) = try await authenticateDevice(request, context, store)
            guard device.role == .phone else { throw HTTPError(.forbidden, message: "Only a phone registers a push token.") }
            let registration = try await request.decode(as: PushTokenRegistration.self, context: context)
            // The token goes into the path of the request to Apple, so it must be plain hex.
            guard isPushToken(registration.token) else {
                throw HTTPError(.badRequest, message: "token must be the push token in lowercase hex.")
            }
            guard try await store.setPushToken(dataset: dataset, device: device.id, token: registration.token,
                                               environment: registration.environment)
            else { throw HTTPError(.unauthorized, message: "This device was removed.") }
            return .noContent
        }

        // Sends each registered phone a silent wake push: 204 if APNs accepts at least one, 409 if no phone
        // is registered, and 502 if APNs rejects all attempts (releasing the 1-minute cooldown on failure).
        // APNs rejections are logged by device ID, never by push token.
        datasets.post("wake") { request, context -> HTTPResponse.Status in
            let (dataset, device) = try await authenticateDevice(request, context, store)
            guard device.role == .mac else { throw HTTPError(.forbidden, message: "Only a Mac wakes the phone.") }
            guard let sendPush else {
                throw HTTPError(.notImplemented, message: "This relay has no Apple push key, so it can't wake the phone.")
            }
            let phones = try await store.pushTokens(dataset: dataset)
            guard !phones.isEmpty else {
                throw HTTPError(.conflict, message: "No iPhone has registered for wake-ups with this relay yet.")
            }
            guard let claimedAt = try await store.claimWake(dataset: dataset, interval: wakeInterval) else {
                throw HTTPError(.tooManyRequests, message: "The phone was woken less than a minute ago.")
            }
            var accepted = 0
            for phone in phones {
                do {
                    let reply = try await sendPush(phone.token, phone.environment)
                    if reply.status == 200 { accepted += 1; continue }
                    context.logger.warning("Apple refused a wake push to device \(phone.device): \(reply.status) \(reply.reason ?? "")")
                    if reply.tokenIsDead { try await store.removePushToken(phone, dataset: dataset) }
                } catch {
                    context.logger.warning("Couldn't send a wake push to device \(phone.device): \(error)")
                }
            }
            guard accepted > 0 else {
                try await store.releaseWake(dataset: dataset, claimedAt: claimedAt)
                throw HTTPError(.badGateway, message: "Apple didn't accept the wake push. The relay's log says why.")
            }
            return .noContent
        }

        return router
    }

    // MARK: Helpers

    /// Returns the normalized dataset ID and the device, which is `nil` only when the setup token was used.
    private static func authenticate(
        _ request: Request,
        _ context: BasicRequestContext,
        _ store: RelayStore,
        allowSetup setupToken: String? = nil
    ) async throws -> (dataset: String, device: RelayStore.Device?) {
        let dataset = try uuid(context.parameters.require("dataset"))
        guard let header = request.headers[.authorization], header.hasPrefix("Bearer ") else {
            throw HTTPError(.unauthorized, message: "Missing bearer token.")
        }
        let token = String(header.dropFirst("Bearer ".count))
        if let device = try await store.device(dataset: dataset, tokenHash: RelayToken.hash(token)) {
            return (dataset, device)
        }
        if let setupToken, constantTimeEqual(token, setupToken) {
            return (dataset, nil)
        }
        throw HTTPError(.unauthorized, message: "Unknown or revoked token.")
    }

    private static func authenticateDevice(
        _ request: Request,
        _ context: BasicRequestContext,
        _ store: RelayStore
    ) async throws -> (dataset: String, device: RelayStore.Device) {
        let (dataset, device) = try await authenticate(request, context, store)
        guard let device else { throw HTTPError(.unauthorized) }
        return (dataset, device)
    }

    private static func json(_ value: some Encodable, status: HTTPResponse.Status) throws -> Response {
        Response(
            status: status,
            headers: [.contentType: "application/json"],
            body: .init(byteBuffer: ByteBuffer(bytes: try JSONEncoder().encode(value)))
        )
    }

    private static func uuid(_ text: String) throws -> String {
        guard let id = UUID(uuidString: text) else { throw HTTPError(.badRequest, message: "Not a valid ID: \(text)") }
        return id.uuidString
    }

    private static func isHexHash(_ text: String) -> Bool {
        text.utf8.count == 64 && isLowercaseHex(text)
    }

    private static func isPushToken(_ text: String) -> Bool {
        let count = text.utf8.count
        return count > 0 && count % 2 == 0 && count <= 2 * maxPushTokenBytes && isLowercaseHex(text)
    }

    private static func isLowercaseHex(_ text: String) -> Bool {
        text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

// MARK: Request and response bodies

struct PushReply: ResponseCodable {
    var position: Int64
}

struct EnvelopePage: Encodable {
    struct Entry: Codable {
        var position: Int64
        var data: Data
    }

    var envelopes: [Entry]
    var next: Int64
    var hasMore: Bool
}

struct HistoryGone: Encodable {
    var resumeAfter: Int64
}

struct Ack: Decodable {
    var position: Int64
}

struct Registration: Decodable {
    var deviceID: UUID
    var role: RelayStore.Role
    var tokenHash: String
}

struct PushTokenRegistration: Decodable {
    /// Lowercase hex, as Apple's push service expects it in the request path.
    var token: String
    var environment: PushEnvironment
}

extension RelayStore.DatasetStatus: ResponseEncodable {}
