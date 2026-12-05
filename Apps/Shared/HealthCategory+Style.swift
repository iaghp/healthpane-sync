import HealthPaneSync
import SwiftUI

extension HealthCategory {
    var symbol: String {
        switch self {
        case .activity: "flame.fill"
        case .bodyMeasurements: "figure"
        case .cycleTracking: "calendar.circle.fill"
        case .hearing: "ear"
        case .heart: "heart.fill"
        case .medications: "pills.fill"
        case .mentalWellbeing: "brain.head.profile"
        case .mobility: "figure.walk.motion"
        case .nutrition: "fork.knife"
        case .respiratory: "lungs.fill"
        case .sleep: "bed.double.fill"
        case .symptoms: "list.bullet.clipboard.fill"
        case .vitals: "stethoscope"
        case .other: "ellipsis.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .activity: .orange
        case .bodyMeasurements: .purple
        case .cycleTracking: .pink
        case .hearing: .blue
        case .heart, .vitals: .red
        case .medications: .teal
        case .mentalWellbeing: .mint
        case .mobility: .brown
        case .nutrition: .green
        case .respiratory: .cyan
        case .sleep: .indigo
        case .symptoms, .other: .gray
        }
    }
}
