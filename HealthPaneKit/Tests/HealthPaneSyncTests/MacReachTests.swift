import Foundation
import Testing
@testable import HealthPaneSync

@Suite struct MacReachTests {
    @Test func onlyEverythingReceivedCountsAsHavingIt() {
        let now = Date()
        #expect(MacReach(lastSync: now, waiting: 0, leftOnRelay: false).hasEverything)
        #expect(!MacReach(lastSync: now, waiting: 3, leftOnRelay: false).hasEverything)
        #expect(!MacReach(lastSync: now, waiting: 0, leftOnRelay: true).hasEverything)
        #expect(!MacReach(lastSync: nil, waiting: 0, leftOnRelay: false).hasEverything)
    }

    @Test func theLineSaysWhereTheBatchesAre() {
        let now = Date()
        #expect(MacReach(lastSync: nil, waiting: 0, leftOnRelay: false).text == "Nothing sent yet")
        #expect(MacReach(lastSync: now, waiting: 0, leftOnRelay: true).text == "On your relay until your Mac collects it")
        #expect(MacReach(lastSync: now, waiting: 1, leftOnRelay: false).text == "1 batch waiting for your Mac")
        #expect(MacReach(lastSync: now, waiting: 3, leftOnRelay: false).text == "3 batches waiting for your Mac")
        #expect(MacReach(lastSync: now, waiting: 0, leftOnRelay: false).text == "Your Mac has everything sent")
    }

    /// "Synced" means every device has it (docs/devices.md): with two, one behind keeps the headline from saying so.
    @Test func severalDevicesAreSyncedOnlyWhenEveryOneHasEverything() {
        let now = Date()
        let mini = MacReach(lastSync: now, waiting: 0, leftOnRelay: false, name: "Mac mini")
        let air = MacReach(lastSync: now, waiting: 4, leftOnRelay: false, name: "MacBook Air")
        #expect(DevicesReach([mini, air]).headline == "Synced to 1 of 2 devices")
        #expect(!DevicesReach([mini, air]).hasEverything)
        #expect(DevicesReach([mini, air]).text == "4 batches waiting for MacBook Air")
        #expect(DevicesReach([mini, mini]).headline == "Synced")
        #expect(DevicesReach([mini, mini]).text == "Every device has everything sent")
        #expect(mini.text == "Mac mini has everything sent")
        // One device reads as it always did.
        #expect(DevicesReach([MacReach(lastSync: now, waiting: 0, leftOnRelay: true)]).headline == "Sent to your relay")
        #expect(!DevicesReach([]).hasEverything)
    }

    /// A device still copying the history from another isn't Synced, whatever reached it since it was paired.
    @Test func aDeviceCopyingTheHistoryIsNotSyncedYet() {
        let now = Date()
        let waiting = MacReach(lastSync: now, waiting: 0, leftOnRelay: false, name: "MacBook Air", copying: .init())
        #expect(!waiting.hasEverything)
        #expect(waiting.text == "Waiting to copy your history from your other devices")
        let copying = MacReach(lastSync: now, waiting: 0, leftOnRelay: false, name: "MacBook Air", copying: .init(from: "Mac mini", share: 0.41))
        #expect(copying.text == "Copying your history from Mac mini · 41%")
        let mini = MacReach(lastSync: now, waiting: 0, leftOnRelay: false, name: "Mac mini")
        #expect(DevicesReach([mini, copying]).headline == "Synced to 1 of 2 devices")
    }
}
