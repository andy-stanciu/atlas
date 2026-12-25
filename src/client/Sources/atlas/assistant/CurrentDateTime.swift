import Foundation

enum CurrentDateTime {
    /// What the LLM is told, e.g. {"current_datetime":{"date":"2026-08-03",
    /// "day_of_week":"Monday","time":"2:24 PM"}}.
    static func json(_ now: Date) -> String {
        let date = format(now, "yyyy-MM-dd")
        let day = format(now, "EEEE")
        let time = format(now, "h:mm a")
        return #"{"current_datetime":{"date":"\#(date)","day_of_week":"\#(day)","time":"\#(time)"}}"#
    }

    private static func format(_ now: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = Config.timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: now)
    }
}
