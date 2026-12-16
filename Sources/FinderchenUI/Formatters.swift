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

    /// "Heute, 17:08", "Gestern, 14:30", otherwise "14.12.26, 22:27"; "–" for `distantPast`.
    static func date(_ date: Date, now: Date) -> String {
        if date == .distantPast { return Strings.noValue }
        let startOfToday = calendar.startOfDay(for: now)
        if date >= startOfToday, let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday), date < tomorrow {
            return "\(Strings.today), \(time.string(from: date))"
        }
        if date < startOfToday, let yesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday), date >= yesterday {
            return "\(Strings.yesterday), \(time.string(from: date))"
        }
        return full.string(from: date)
    }

    /// Decimal units like the Finder: "812 Byte", "182 KB", "18,4 MB", "128 GB"; "–" for nil.
    static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return Strings.noValue }
        if bytes < 1000 { return "\(max(bytes, 0)) \(Strings.byteUnit)" }
        let units = ["KB", "MB", "GB", "TB"]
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
