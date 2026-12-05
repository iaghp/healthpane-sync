import Foundation
import Testing
import HealthPaneSync

/// Eastern Time: clocks go forward on 8 March 2026 and back on 1 November 2026.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    return calendar
}()

private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

private func hours(_ interval: DateInterval) -> Double { interval.duration / 3600 }

@Suite struct ResendPeriodTests {
    @Test func todayRunsFromMidnightUntilNow() {
        let now = at(2026, 11, 20, 15)
        #expect(ResendPeriod.today.interval(now: now, calendar: calendar) == DateInterval(start: at(2026, 11, 20), end: now))
    }

    @Test func todayHasAnHourMoreOnTheDayTheClocksGoBack() {
        let interval = ResendPeriod.today.interval(now: at(2026, 11, 1, 15), calendar: calendar)
        #expect(interval.start == at(2026, 11, 1))
        #expect(hours(interval) == 16)
    }

    @Test func yesterdayIsTheWholePreviousDay() {
        let interval = ResendPeriod.yesterday.interval(now: at(2026, 11, 20, 0), calendar: calendar)
        #expect(interval == DateInterval(start: at(2026, 11, 19), end: at(2026, 11, 20)))
    }

    @Test func yesterdayFollowsClockChanges() {
        // The clocks went back on 1 November: 25 hours. Forward on 8 March: 23.
        let autumn = ResendPeriod.yesterday.interval(now: at(2026, 11, 2, 10), calendar: calendar)
        #expect(autumn.start == at(2026, 11, 1))
        #expect(hours(autumn) == 25)
        #expect(hours(ResendPeriod.yesterday.interval(now: at(2026, 3, 9, 10), calendar: calendar)) == 23)
    }

    @Test func lastSevenAndThirtyDaysEndNowAtTheSameTimeOfDay() {
        let now = at(2026, 11, 5, 12)
        let week = ResendPeriod.lastWeek.interval(now: now, calendar: calendar)
        #expect(week == DateInterval(start: at(2026, 10, 29, 12), end: now))
        // Across the change: 7 calendar days are 169 hours.
        #expect(hours(week) == 7 * 24 + 1)
        #expect(ResendPeriod.lastMonth.interval(now: now, calendar: calendar) == DateInterval(start: at(2026, 10, 6, 12), end: now))
    }

    @Test func lastYearStartsOnTheSameDateAYearAgo() {
        let now = at(2026, 11, 20, 10)
        #expect(ResendPeriod.lastYear.interval(now: now, calendar: calendar) == DateInterval(start: at(2025, 11, 20, 10), end: now))
        // A leap day has no date a year before; the day before it stands in.
        #expect(ResendPeriod.lastYear.interval(now: at(2028, 2, 29, 10), calendar: calendar).start == at(2027, 2, 28, 10))
    }

    @Test func allTimeHasNoLowerBound() {
        let now = at(2026, 11, 20, 10)
        #expect(ResendPeriod.allTime.interval(now: now, calendar: calendar) == DateInterval(start: .distantPast, end: now))
    }

    @Test func customIncludesBothDaysInEitherOrder() {
        let expected = DateInterval(start: at(2025, 12, 10), end: at(2026, 11, 11))
        #expect(ResendPeriod.custom(from: at(2025, 12, 10, 18), to: at(2026, 11, 10, 9)).interval(calendar: calendar) == expected)
        #expect(ResendPeriod.custom(from: at(2026, 11, 10, 9), to: at(2025, 12, 10, 18)).interval(calendar: calendar) == expected)
    }

    @Test func aCustomDayTheClocksGoBackIsTwentyFiveHours() {
        let day = at(2026, 11, 1, 12)
        #expect(hours(ResendPeriod.custom(from: day, to: day).interval(calendar: calendar)) == 25)
    }
}
