import Foundation
import Testing

// Priority and formatting tests for ReceiverStatus.

private let now = Date()

@Test func aReceiverThatHasHeardNothingWaitsForTheIPhone() {
    let status = ReceiverStatus(.init(), now: now)
    #expect(status.label == "Waiting for your iPhone")
    #expect(status.tone == .idle)
    #expect(!status.isTurning)
}

/// Relative date formatted the same way as ReceiverStatus (capitalized first character).
private func ago(_ date: Date) -> String {
    let when = date.formatted(.relative(presentation: .named))
    return when.prefix(1).capitalized + when.dropFirst()
}

@Test func theCardSaysWhenDataLastArrivedAndHowFarItGoes() {
    let arrived = now.addingTimeInterval(-200)
    let status = ReceiverStatus(.init(lastReceived: arrived, dataUpTo: now.addingTimeInterval(-60)), now: now)
    #expect(status.label == "Received")
    #expect(status.tone == .good)
    #expect(status.title == ago(arrived))
    #expect(status.detail?.hasPrefix("Health data up to ") == true)
    // Omit the detail line when no samples are stored yet.
    #expect(ReceiverStatus(.init(lastReceived: arrived), now: now).detail == nil)
}

/// Clamps future-dated samples and receive timestamps to `now`.
@Test func nothingOnTheCardIsLaterThanNow() {
    let ahead = now.addingTimeInterval(2 * 86_400)
    let received = ReceiverStatus(.init(lastReceived: now.addingTimeInterval(-200), dataUpTo: ahead), now: now)
    #expect(received.detail == "Health data up to \(now.dayAndTime).")
    // Future receive timestamps should render as "Received" at `now`, not "Receiving" or a future time.
    let early = ReceiverStatus(.init(lastReceived: ahead), now: now)
    #expect(early.label == "Received")
    #expect(early.title == ago(now))
}

@Test func receivingLastsOnlyWhileBatchesArrive() {
    let receiving = ReceiverStatus(.init(lastReceived: now.addingTimeInterval(-2)), now: now)
    #expect(receiving.label == "Receiving")
    #expect(receiving.isTurning)
    let after = ReceiverStatus(.init(lastReceived: now.addingTimeInterval(-ReceiverStatus.receivingWindow)), now: now)
    #expect(after.label == "Received")
    #expect(!after.isTurning)
    // Opening and copying reuse the arrows symbol without spinning.
    #expect(!ReceiverStatus(.init(isOpening: true), now: now).isTurning)
    #expect(!ReceiverStatus(.init(copying: "Copying your history from Mac mini · 41%"), now: now).isTurning)
}

/// Higher-priority states override lower-priority ones.
@Test func theMostPressingStateIsTheOneShown() {
    var facts = ReceiverStatus.Facts(lastReceived: now, dataUpTo: now)
    facts.copying = "Copying your history from Mac mini · 41%"
    #expect(ReceiverStatus(facts, now: now).title == "Copying your history")
    #expect(ReceiverStatus(facts, now: now).detail == facts.copying)
    #expect(ReceiverStatus(facts, now: now).tone == .active)
    facts.copyingIsStuck = true
    #expect(ReceiverStatus(facts, now: now).tone == .warning)

    facts.isPaired = false
    #expect(ReceiverStatus(facts, now: now).label == "Not paired")
    // Remote removal takes precedence regardless of local pairing state.
    facts.removedByPhone = true
    #expect(ReceiverStatus(facts, now: now).label == "Removed by your iPhone")
    facts.isPaired = true
    #expect(ReceiverStatus(facts, now: now).label == "Removed by your iPhone")
    #expect(ReceiverStatus(facts, now: now).tone == .warning)

    facts.isOpening = true
    #expect(ReceiverStatus(facts, now: now).label == "Opening")
}

@Test func aProblemTakesTheCardOnlyWhileNothingIsOpen() {
    var facts = ReceiverStatus.Facts(problem: "Couldn't apply received data.", lastReceived: now.addingTimeInterval(-2))
    #expect(ReceiverStatus(facts, now: now).label == "Receiving")
    facts.isOpening = true
    let failed = ReceiverStatus(facts, now: now)
    #expect(failed.label == "Needs attention")
    #expect(failed.detail == facts.problem)
    #expect(failed.tone == .warning)
}
