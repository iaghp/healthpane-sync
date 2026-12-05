import HealthPaneSync
import SwiftUI
import WidgetKit

/// The widget extension: only the sync's Live Activity. HealthPane has no Home Screen widgets.
@main
struct HealthPaneWidgets: WidgetBundle {
    var body: some Widget {
        SyncLiveActivity()
    }
}

struct SyncLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SyncActivityAttributes.self) { context in
            SyncActivityBanner(wholeHistory: context.attributes.wholeHistory,
                               snapshot: context.state.seen(isStale: context.isStale))
                .activityBackgroundTint(syncActivityBackground)
        } dynamicIsland: { context in
            let snapshot = context.state.seen(isStale: context.isStale)
            let spoken = snapshot.spoken(wholeHistory: context.attributes.wholeHistory)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    PhaseSymbol(snapshot: snapshot)
                        .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    KindsCount(snapshot: snapshot)
                        .padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.center) {
                    IslandTitle(snapshot: snapshot)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        SyncBar(snapshot: snapshot)
                        SyncFootnote(snapshot: snapshot)
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 6)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spoken)
                }
            } compactLeading: {
                Image(systemName: snapshot.symbol)
                    .foregroundStyle(snapshot.tint)
                    .accessibilityLabel(snapshot.title)
            } compactTrailing: {
                IslandCompactTrailing(snapshot: snapshot)
                    .accessibilityLabel(snapshot.kindsLine ?? snapshot.title)
            } minimal: {
                IslandMinimal(snapshot: snapshot)
                    .accessibilityLabel(spoken)
            }
            .keylineTint(snapshot.tint)
        }
    }
}

// MARK: Previews

extension SyncActivityAttributes {
    fileprivate static let preview = SyncActivityAttributes(wholeHistory: true)
}

extension SyncSnapshot {
    fileprivate static let reading = SyncSnapshot(phase: .reading(.heartRate), kindsRead: 87, kindsToRead: 191,
                                                  samplesRead: 4_213_000)
    fileprivate static let sending = SyncSnapshot(phase: .sending, samplesRead: 4_213_000)
    fileprivate static let locked = reading.ending(.paused(.locked))
    fileprivate static let unreachable = reading.ending(.paused(.macUnreachable))
    fileprivate static let synced = SyncSnapshot(phase: .done(viaRelay: false), kindsRead: 191, kindsToRead: 191,
                                                 samplesRead: 6_480_000)
    fileprivate static let failed = reading.ending(.failed("Your Mac refused the data: its disk is full."))
}

#Preview("Lock Screen", as: .content, using: SyncActivityAttributes.preview) {
    SyncLiveActivity()
} contentStates: {
    SyncSnapshot.reading
    SyncSnapshot.sending
    SyncSnapshot.locked
    SyncSnapshot.unreachable
    SyncSnapshot.synced
    SyncSnapshot.failed
}

#Preview("Expanded", as: .dynamicIsland(.expanded), using: SyncActivityAttributes.preview) {
    SyncLiveActivity()
} contentStates: {
    SyncSnapshot.reading
    SyncSnapshot.locked
    SyncSnapshot.synced
}

#Preview("Compact", as: .dynamicIsland(.compact), using: SyncActivityAttributes.preview) {
    SyncLiveActivity()
} contentStates: {
    SyncSnapshot.reading
    SyncSnapshot.locked
    SyncSnapshot.synced
}

#Preview("Minimal", as: .dynamicIsland(.minimal), using: SyncActivityAttributes.preview) {
    SyncLiveActivity()
} contentStates: {
    SyncSnapshot.reading
    SyncSnapshot.synced
}
