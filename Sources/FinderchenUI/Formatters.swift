import Foundation

/// Fixed German formats for the list, independent of the system language.
enum Formatters {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }()

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.calendar = calendar
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }

    private static let time = formatter("HH:mm")
    private static let full = formatter("dd.MM.yy, HH:mm")
    private static let build = formatter("dd.MM.yyyy 'um' HH:mm")

    /// Start of yesterday, today and tomorrow for the day of the last `now`; the calendar is only
    /// asked again when `now` falls on another day.
    private struct Days {
        var yesterday = Date.distantFuture
        var today = Date.distantFuture
        var tomorrow = Date.distantPast
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var days = Days()

    private static func boundaries(around now: Date) -> Days {
        lock.lock()
        defer { lock.unlock() }
        if now >= days.today && now < days.tomorrow { return days }
        let today = calendar.startOfDay(for: now)
        days = Days(
            yesterday: calendar.date(byAdding: .day, value: -1, to: today) ?? today,
            today: today,
            tomorrow: calendar.date(byAdding: .day, value: 1, to: today) ?? today)
        return days
    }

    /// "Heute, 17:08", "Gestern, 14:30", otherwise "14.12.26, 22:27"; "–" for `distantPast`.
    static func date(_ date: Date, now: Date) -> String {
        if date == .distantPast { return Strings.noValue }
        let days = boundaries(around: now)
        if date >= days.today && date < days.tomorrow { return "\(Strings.today), \(time.string(from: date))" }
        if date >= days.yesterday && date < days.today { return "\(Strings.yesterday), \(time.string(from: date))" }
        return full.string(from: date)
    }

    /// "17.12.2026 um 08:34", for the about panel.
    static func buildTime(_ date: Date) -> String { build.string(from: date) }

    /// Decimal units like the Finder: "812 Byte", "182 KB", "18,4 MB", "128 GB"; "–" for nil.
    static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return Strings.noValue }
        if bytes < 1000 { return "\(max(bytes, 0)) \(Strings.byteUnit)" }
        let units = Strings.sizeUnits
        var value = Double(bytes) / 1000
        var unit = 0
        while true {
            let text = number(value, whole: unit == 0)
            if text.whole < 1000 || unit == units.count - 1 { return "\(text.text) \(units[unit])" }
            value /= 1000
            unit += 1
        }
    }

    /// KB always whole; larger units with one decimal below 100, whole from there on.
    private static func number(_ value: Double, whole: Bool) -> (text: String, whole: Double) {
        let rounded = value.rounded()
        if whole || rounded >= 100 {
            return (String(Int(rounded)), rounded)
        }
        let tenth = (value * 10).rounded() / 10
        return (String(format: "%.1f", tenth).replacingOccurrences(of: ".", with: ","), tenth)
    }
}
