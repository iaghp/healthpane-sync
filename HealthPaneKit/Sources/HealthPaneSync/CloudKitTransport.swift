#if canImport(CloudKit)
import CloudKit
import Foundation
import HealthPaneSecurity

/// Sends sealed batches through the user's private iCloud database. Optional, not the default:
/// see the CloudKit note in `docs/sync-format.md`.
/// Each envelope is one record in a custom zone, so the Mac can ask CloudKit for
/// "everything since my last token" instead of searching.
/// `CKDatabase` is documented as safe to use from any thread, hence `@unchecked Sendable`.
public final class CloudKitTransport: SyncTransport, @unchecked Sendable {
    public enum TransportError: Error {
        case batchTooLarge(bytes: Int)
        /// A record came back without its payload. The pull stops so the cursor doesn't skip it.
        case missingPayload(CKRecord.ID)
    }

    static let zoneID = CKRecordZone.ID(zoneName: "HealthPane", ownerName: CKCurrentUserDefaultName)
    static let recordType = "ChangeBatch"
    static let maxPayloadBytes = 900_000

    private let database: CKDatabase

    public init(containerIdentifier: String) {
        database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
    }

    public func prepare() async throws {
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zoneID)], deleting: [])
    }

    public func push(_ envelope: SealedEnvelope) async throws {
        let payload = envelope.encoded
        guard payload.count <= Self.maxPayloadBytes else {
            throw TransportError.batchTooLarge(bytes: payload.count)
        }
        // The record is named after the batch, so pushing it again overwrites instead of duplicating.
        let record = CKRecord(
            recordType: Self.recordType,
            recordID: CKRecord.ID(recordName: envelope.header.batchID.uuidString, zoneID: Self.zoneID)
        )
        record["sequence"] = Int64(clamping: envelope.header.sequence)
        record.encryptedValues["payload"] = payload
        _ = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
    }

    public func pull(after cursor: SyncCursor?) async throws -> PullResult {
        let token = try cursor.flatMap {
            try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0.token)
        }
        let changes: (
            modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, any Error>],
            deletions: [CKDatabase.RecordZoneChange.Deletion],
            changeToken: CKServerChangeToken,
            moreComing: Bool
        )
        do {
            changes = try await database.recordZoneChanges(inZoneWith: Self.zoneID, since: token)
        } catch let error as CKError where error.code == .zoneNotFound {
            return PullResult(envelopes: [], cursor: cursor, hasMore: false)
        }

        // Any failure here throws before a new token is returned, so the next pull retries the same changes.
        let envelopes = try changes.modificationResultsByID.values
            .map { try $0.get().record }
            .filter { $0.recordType == Self.recordType }
            .map { record in
                guard let payload = record.encryptedValues["payload"] as? Data else {
                    throw TransportError.missingPayload(record.recordID)
                }
                return (sequence: record["sequence"] as? Int64 ?? 0, payload: payload)
            }
            // CloudKit returns changes in no particular order. Receivers must not rely on order
            // anyway (see docs/sync-format.md), but sorting keeps things readable.
            .sorted { $0.sequence < $1.sequence }
            .map(\.payload)
        let newToken = try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
        return PullResult(envelopes: envelopes, cursor: SyncCursor(token: newToken), hasMore: changes.moreComing)
    }
}
#endif
