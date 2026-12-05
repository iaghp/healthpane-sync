import Foundation
import HealthPaneSecurity

/// Some devices have an envelope and others don't yet. The sender keeps it queued for them and carries on: the transport
/// sends later envelopes only to the devices that are keeping up, so nothing overtakes what a device is missing.
public struct DeliveryIncomplete: Error, Sendable {
    public var missing: [UUID]
    public var cause: any Error
}

/// How far each device has got in the iPhone's stream: the highest batch it has, by its own signed receipt or because
/// the relay took it for a device that uses the relay. Sending is in sequence order per device, so one number each is
/// enough. Kept so a relaunch doesn't send a device again what it already has; losing it only means sending again,
/// which the receiving rules make harmless.
public struct DeliveryMarks: Codable, Sendable, Equatable {
    public struct Mark: Codable, Sendable, Equatable {
        public var stream: UUID
        public var sequence: UInt64
        public var at: Date?
    }

    public var marks: [UUID: Mark] = [:]

    public init() {}

    public func has(_ device: UUID, _ header: EnvelopeHeader) -> Bool {
        guard let mark = marks[device] else { return false }
        return mark.stream == header.streamID && mark.sequence >= header.sequence
    }

    public func waiting(for device: UUID, of sequences: [UInt64], in stream: UUID) -> Int {
        guard let mark = marks[device], mark.stream == stream else { return sequences.count }
        return sequences.filter { $0 > mark.sequence }.count
    }

    mutating func delivered(_ header: EnvelopeHeader, to device: UUID, at date: Date) {
        guard !has(device, header) else { return }
        marks[device] = Mark(stream: header.streamID, sequence: header.sequence, at: date)
    }

    /// `device` lacks batches from `sequence` on after all: a relay took them for it and no longer has them.
    /// Moves its mark back to just before, so what is queued from there goes to it again. Never forwards.
    mutating func lacks(_ device: UUID, from sequence: UInt64, of stream: UUID) {
        guard let mark = marks[device], mark.stream == stream, mark.sequence >= sequence else { return }
        marks[device]?.sequence = sequence - 1
    }
}

/// A device that fails is skipped for a minute, so a flush of many envelopes doesn't wait for it to time out on each,
/// and is given nothing after the envelope it failed on until it has that one, so its order is kept. The others carry on.
public actor DeviceFanout: SyncTransport {
    public struct Route: Sendable {
        public var deviceID: UUID
        public var direct: any SyncTransport
        /// Whether the device collects from the relay, so the relay taking an envelope counts as delivering it.
        public var usesRelay: Bool

        public init(deviceID: UUID, direct: any SyncTransport, usesRelay: Bool) {
            self.deviceID = deviceID
            self.direct = direct
            self.usesRelay = usesRelay
        }
    }

    private let routes: [Route]
    private let relay: (any SyncTransport)?
    private let marksFile: URL?
    private let retryAfter: TimeInterval
    private let now: @Sendable () -> Date
    private let onRelay: @Sendable (SealedEnvelope, [UUID]) -> Void
    public private(set) var marks: DeliveryMarks
    private var skipUntil: [UUID: Date] = [:]
    /// The envelope each device last failed on, and why. Nothing later goes to it until it has that one.
    private var failed: [UUID: (header: EnvelopeHeader, error: any Error)] = [:]

    /// `onRelay` is called with each envelope the relay takes, before `push` returns and so before the sender removes
    /// it from its outbox: recording it durably at this point means a crash can't lose it.
    public init(routes: [Route], relay: (any SyncTransport)?, marksFile: URL? = nil, retryAfter: TimeInterval = 60,
                now: @escaping @Sendable () -> Date = Date.init,
                onRelay: @escaping @Sendable (SealedEnvelope, [UUID]) -> Void = { _, _ in }) {
        self.routes = routes
        self.relay = relay
        self.marksFile = marksFile
        self.retryAfter = retryAfter
        self.now = now
        self.onRelay = onRelay
        marks = marksFile.flatMap { try? JSONDecoder().decode(DeliveryMarks.self, from: Data(contentsOf: $0)) } ?? DeliveryMarks()
    }

    /// Returns once every device has the envelope. Throws `DeliveryIncomplete` when some do and others don't, and the
    /// first device's error when none does (or the task was cancelled).
    public func push(_ envelope: SealedEnvelope) async throws {
        let header = envelope.header
        var missing: [UUID] = []
        var forRelay: [UUID] = []
        var firstError: (any Error)?
        let waiting = routes.filter { !marks.has($0.deviceID, header) }
        // Still missing an earlier one: sending this would let it overtake.
        let heldBack = waiting.filter { route in
            failed[route.deviceID].map { $0.header.streamID == header.streamID && $0.header.sequence < header.sequence } ?? false
        }.map(\.deviceID)
        let trying = waiting.filter { route in
            !heldBack.contains(route.deviceID) && (skipUntil[route.deviceID].map { now() >= $0 } ?? true)
        }
        // Every device is tried at the same time. One that is away takes its whole timeout to say so, and in turn two
        // of them would use up a background wake before the relay was reached.
        var errors: [UUID: any Error] = [:]
        await withTaskGroup(of: (UUID, (any Error)?).self) { group in
            for route in trying {
                group.addTask {
                    do {
                        try await route.direct.push(envelope)
                        return (route.deviceID, nil)
                    } catch {
                        return (route.deviceID, error)
                    }
                }
            }
            for await (id, error) in group { errors[id] = error }
        }
        // In the devices' order, so which error is reported doesn't depend on which answered first.
        for route in waiting {
            let id = route.deviceID
            if heldBack.contains(id), let earlier = failed[id] {
                missing.append(id)
                firstError = firstError ?? earlier.error
                continue
            }
            if trying.contains(where: { $0.deviceID == id }) {
                guard let error = errors[id] else {
                    delivered(header, to: [id])
                    skipUntil[id] = nil
                    continue
                }
                if error is CancellationError { throw CancellationError() }
                skipUntil[id] = now().addingTimeInterval(retryAfter)
                failed[id] = (header, error)
            }
            if route.usesRelay, relay != nil {
                forRelay.append(id)
            } else {
                missing.append(id)
                firstError = firstError ?? failed[id]?.error ?? Skipped()
            }
        }
        if let relay, !forRelay.isEmpty {
            do {
                try await relay.push(envelope)
                onRelay(envelope, forRelay)
                delivered(header, to: forRelay)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                for id in forRelay { failed[id] = (header, error) }
                missing += forRelay
                firstError = firstError ?? error
            }
        }
        save()
        guard let firstError, !missing.isEmpty else { return }
        if routes.contains(where: { marks.has($0.deviceID, header) }) {
            throw DeliveryIncomplete(missing: missing, cause: firstError)
        }
        throw firstError
    }

    /// Has `device` sent again the batches of `stream` from `sequence` on that are queued: ones a relay took for it and
    /// then lost (`KeptBatches`). Queue them first (`SyncEngine.sendAgain`). The other devices have them, by their
    /// marks, so they get nothing twice; the relay, if the device is still away, takes them once more.
    public func sendAgain(to device: UUID, from sequence: UInt64, of stream: UUID) {
        guard sequence > 0 else { return }
        marks.lacks(device, from: sequence, of: stream)
        failed[device] = nil
        save()
    }

    /// Not the direct link's skipping: a device the relay took it for is still out of reach directly.
    private func delivered(_ header: EnvelopeHeader, to devices: [UUID]) {
        for id in devices {
            marks.delivered(header, to: id, at: now())
            failed[id] = nil
        }
    }

    /// A device skipped with no failure of its own on record. Not expected: a skipped device without the relay always
    /// failed first. Here so a device can never be missing without an error to say so.
    struct Skipped: Error {}

    private func save() {
        guard let marksFile, let data = try? JSONEncoder().encode(marks) else { return }
        try? data.write(to: marksFile, options: .atomic)
    }

    /// The device's report straight from it, or else from the relay, where it leaves the same report. While sends are
    /// skipping its direct link, so does this, rather than wait for an unreachable device to time out.
    public func fetchReport(from deviceID: UUID) async throws -> Data? {
        if let route = routes.first(where: { $0.deviceID == deviceID }), skipUntil[deviceID].map({ now() >= $0 }) ?? true {
            do {
                if let report = try await route.direct.fetchReport(from: deviceID) { return report }
            } catch is CancellationError {
                throw CancellationError()
            } catch {}
        }
        return try await relay?.fetchReport(from: deviceID)
    }

    /// The iPhone only sends.
    public func pull(after cursor: SyncCursor?) async throws -> PullResult {
        PullResult(envelopes: [], cursor: cursor, hasMore: false)
    }
}

/// The iPhone says its data is on the Mac only once this is empty. Each batch is ticked off by its own number, from
/// the Mac's signed report (`VerifyReport.received`): a later batch that reached the Mac directly proves nothing
/// about an earlier one still on the relay.
public struct LeftOnRelay: Codable, Sendable, Equatable {
    public private(set) var stream: UUID?
    /// Lowest first, with no two touching.
    public private(set) var runs: [ClosedRange<UInt64>] = []

    public init() {}

    public var isEmpty: Bool { runs.isEmpty }

    /// Batch `sequence` of `stream` went to the relay. A new stream (the iPhone started over) replaces the old one's:
    /// its batches no longer matter.
    public mutating func left(_ sequence: UInt64, of stream: UUID) {
        if self.stream != stream {
            self.stream = stream
            runs = []
        }
        var joined: [ClosedRange<UInt64>] = []
        for run in (runs + [sequence...sequence]).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            // Overlapping, or next to each other. Written without `+ 1`, so it can't overflow.
            if let last = joined.last, run.lowerBound <= last.upperBound || run.lowerBound - last.upperBound == 1 {
                joined[joined.count - 1] = last.lowerBound...max(last.upperBound, run.upperBound)
            } else {
                joined.append(run)
            }
        }
        runs = joined
    }

    /// Ticks off every batch `report` says the Mac has applied. The report must already have checked out as the
    /// paired Mac's (`VerifyReport.init(opening:keyring:macID:)`).
    public mutating func confirm(with report: VerifyReport) {
        guard let stream, let listed = report.received?[stream.uuidString] else { return }
        let applied = listed.sorted { $0.lowerBound < $1.lowerBound }
        var remaining: [ClosedRange<UInt64>] = []
        for run in runs {
            var next: UInt64? = run.lowerBound
            for gone in applied {
                guard let from = next, gone.lowerBound <= run.upperBound else { break }
                if gone.upperBound < from { continue }
                if gone.lowerBound > from { remaining.append(from...(gone.lowerBound - 1)) }
                next = gone.upperBound < run.upperBound ? gone.upperBound + 1 : nil
            }
            if let next { remaining.append(next...run.upperBound) }
        }
        runs = remaining
    }
}
