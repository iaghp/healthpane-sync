import ActivityKit
import HealthPaneSync

struct SyncActivityAttributes: ActivityAttributes {
    typealias ContentState = SyncSnapshot

    /// Whether this sync is sending the full Health history (`history == .pending`) rather than an incremental sync.
    /// Fixed for the lifetime of the activity.
    var wholeHistory: Bool
}
