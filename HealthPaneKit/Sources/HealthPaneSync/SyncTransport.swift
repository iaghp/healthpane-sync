import Foundation
import HealthPaneSecurity

/// A transport only ever sees sealed envelopes, so it never has to be trusted with Health data.
public protocol SyncTransport: Sendable {
    /// Stores an envelope. Pushing the same envelope twice must be harmless.
    func push(_ envelope: SealedEnvelope) async throws

    /// Envelopes come back as the bytes that were stored, unparsed: one written by a newer HealthPane
    /// must reach the `Inbox` to be held, rather than make the whole page fail.
    func pull(after cursor: SyncCursor?) async throws -> PullResult

    /// Called by the `Inbox` once everything up to `cursor` is applied and committed, so a transport that
    /// keeps copies on this device can delete them. Transports that don't do nothing.
    func discard(through cursor: SyncCursor) async throws

    /// The iPhone asks for the latest Verify report the Mac `macID` left, as the sealed bytes, or `nil` when there is
    /// none (docs/verify.md). Unopened: the caller checks it came from that Mac. Transports that can't carry one return `nil`.
    func fetchReport(from macID: UUID) async throws -> Data?
}

extension SyncTransport {
    public func discard(through cursor: SyncCursor) async throws {}
    public func fetchReport(from macID: UUID) async throws -> Data? { nil }
}

public struct SyncCursor: Codable, Sendable, Equatable {
    public var token: Data

    public init(token: Data) {
        self.token = token
    }
}

public struct PullResult: Sendable, Equatable {
    public var envelopes: [Data]
    public var cursor: SyncCursor?
    public var hasMore: Bool

    public init(envelopes: [Data], cursor: SyncCursor?, hasMore: Bool) {
        self.envelopes = envelopes
        self.cursor = cursor
        self.hasMore = hasMore
    }
}

public actor InMemoryTransport: SyncTransport {
    private var stored: [Data] = []
    private let pageSize: Int

    public init(pageSize: Int = 100) {
        self.pageSize = pageSize
    }

    public func push(_ envelope: SealedEnvelope) {
        guard !stored.contains(envelope.encoded) else { return }
        stored.append(envelope.encoded)
    }

    public func pull(after cursor: SyncCursor?) -> PullResult {
        let start = cursor.map { Self.index(from: $0) } ?? 0
        let end = min(start + pageSize, stored.count)
        let page = Array(stored[start..<end])
        return PullResult(envelopes: page, cursor: Self.cursor(for: end), hasMore: end < stored.count)
    }

    private static func cursor(for index: Int) -> SyncCursor {
        SyncCursor(token: Data(String(index).utf8))
    }

    private static func index(from cursor: SyncCursor) -> Int {
        Int(String(decoding: cursor.token, as: UTF8.self)) ?? 0
    }
}
