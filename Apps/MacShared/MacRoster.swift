import Foundation
import HealthPaneSecurity
import HealthPaneSync

extension MacModel {
    var otherDevices: [Roster.Device] {
        guard let roster, let identity else { return [] }
        return roster.devices.filter { $0.id != identity.deviceID }
    }

    var removedByPhone: Bool {
        guard let roster, let identity else { return false }
        return roster.removed.contains(identity.deviceID)
    }
}
