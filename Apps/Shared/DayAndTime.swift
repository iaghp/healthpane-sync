import Foundation

extension Date {
    var dayAndTime: String {
        let time = formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDateInToday(self) { return "today at \(time)" }
        if calendar.isDateInYesterday(self) { return "yesterday at \(time)" }
        return formatted(.dateTime.month().day().hour().minute())
    }
}
