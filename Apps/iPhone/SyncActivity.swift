import ActivityKit
import Foundation
import HealthPaneSync

/// ActivityKit's `Activity` isn't Sendable, so it isn't kept here: each change finds it again by ID.
@MainActor
final class SyncActivity {
    private var id: String?
    private var shown: SyncSnapshot?
    private var shownAt = Date.distantPast

    /// Without an update for this long, iOS marks the activity stale and the extension shows the sync as
    /// paused. That covers iOS suspending or closing the app without warning, so it never shows a frozen
    /// "Reading". Updates keep pushing it back while the sync runs.
    private static let staleAfter: TimeInterval = 120
    /// Lock Screen retention for completed syncs. Interrupted syncs use the system default dismissal policy
    /// (~4 hours or manual dismissal) so the resume prompt stays visible.
    private static let keepFinished: TimeInterval = 15 * 60

    func start(wholeHistory: Bool, _ snapshot: SyncSnapshot) async {
        await Self.endAll()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // A refusal (the app just left the foreground, too many activities) only means no activity.
        id = try? Activity.request(attributes: SyncActivityAttributes(wholeHistory: wholeHistory),
                                   content: Self.running(snapshot)).id
        shown = snapshot
        shownAt = .now
    }

    /// Shows the sync's progress: at most once a second, as iOS rations updates and each one redraws the
    /// extension, and at least once a minute while it runs, so it doesn't go stale.
    func show(_ snapshot: SyncSnapshot) async {
        guard let id else { return }
        let elapsed = Date.now.timeIntervalSince(shownAt)
        guard elapsed >= (snapshot == shown ? 60 : 1) else { return }
        shown = snapshot
        shownAt = .now
        await Self.change(id, to: Self.running(snapshot), endingWith: nil)
    }

    func clearStopped() async {
        guard id == nil else { return }
        await Self.endAll()
    }

    func end(_ snapshot: SyncSnapshot?) async {
        guard let id else { return }
        self.id = nil
        guard let snapshot else {
            await Self.change(id, to: nil, endingWith: .immediate)
            return
        }
        let isDone = if case .done = snapshot.phase { true } else { false }
        await Self.change(id, to: ActivityContent(state: snapshot, staleDate: nil),
                          endingWith: isDone ? .after(.now + Self.keepFinished) : .default)
    }

    private static func running(_ snapshot: SyncSnapshot) -> ActivityContent<SyncSnapshot> {
        ActivityContent(state: snapshot, staleDate: .now + staleAfter)
    }

    private nonisolated static func change(_ id: String, to content: ActivityContent<SyncSnapshot>?,
                                           endingWith dismissal: ActivityUIDismissalPolicy?) async {
        guard let activity = Activity<SyncActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        if let dismissal {
            await activity.end(content, dismissalPolicy: dismissal)
        } else if let content {
            await activity.update(content)
        }
    }

    private nonisolated static func endAll() async {
        for activity in Activity<SyncActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
