import Foundation

/// A period of Health data to send again, as the iPhone offers them. Samples that overlap it are sent,
/// so a night that began the evening before the first day still goes.
public enum ResendPeriod: Hashable, Sendable {
    case today
    case yesterday
    /// The last 7 days ending now: from this time of day, 7 calendar days ago.
    case lastWeek
    case lastMonth
    /// From this time on the same date a year ago (28 February for 29 February) until now.
    case lastYear
    case allTime
    case custom(from: Date, to: Date)

    public static let presets: [ResendPeriod] = [.today, .yesterday, .lastWeek, .lastMonth, .lastYear, .allTime]

    public var title: String {
        switch self {
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .lastWeek: "7 days"
        case .lastMonth: "30 days"
        case .lastYear: "1 year"
        case .allTime: "All time"
        case .custom: "Custom"
        }
    }

    /// The period as times. Days follow `calendar`, so a day the clocks change is 23 or 25 hours long.
    /// All time starts at `distantPast`: no lower bound.
    public func interval(now: Date = Date(), calendar: Calendar = .current) -> DateInterval {
        func ago(_ component: Calendar.Component, _ count: Int) -> DateInterval {
            DateInterval(start: calendar.date(byAdding: component, value: -count, to: now)!, end: now)
        }
        switch self {
        case .today:
            return DateInterval(start: calendar.startOfDay(for: now), end: now)
        case .yesterday:
            // Resolve yesterday via the instant before today's start to handle midnight DST transitions safely.
            return calendar.dateInterval(of: .day, for: calendar.startOfDay(for: now).addingTimeInterval(-1))!
        case .lastWeek:
            return ago(.day, 7)
        case .lastMonth:
            return ago(.day, 30)
        case .lastYear:
            return ago(.year, 1)
        case .allTime:
            return DateInterval(start: .distantPast, end: now)
        case .custom(let from, let to):
            let first = calendar.startOfDay(for: min(from, to))
            return DateInterval(start: first, end: calendar.dateInterval(of: .day, for: max(from, to))!.end)
        }
    }
}
