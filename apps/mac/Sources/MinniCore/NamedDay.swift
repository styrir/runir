import Foundation

/// A named calendar day, resolved on this Mac at request time.
///
/// Minni works out the bounds so agents never do date arithmetic. The day is a
/// calendar day in the chosen zone, not 24 hours: it runs from the prior local
/// midnight to the next local midnight, exclusive, which storage reads as an
/// inclusive range ending one millisecond earlier.
public struct NamedDayRange: Equatable, Sendable {
    public let start: Int64
    /// Inclusive last millisecond of the day.
    public let end: Int64
    public let timeZone: TimeZone
}

public enum NamedDay {
    public static let supportedDays = ["yesterday"]

    /// `timeZoneID` is a user-stated IANA zone and wins over `systemTimeZone`, the Mac's zone.
    public static func resolve(day: String, timeZoneID: String?, now: Int64, systemTimeZone: TimeZone) throws -> NamedDayRange {
        guard day == "yesterday" else { throw MinniError.invalid("day must be one of: \(supportedDays.joined(separator: ", "))") }
        let zone: TimeZone
        if let timeZoneID {
            // Only identifiers with a region path such as Europe/Paris; bare abbreviations and numeric offsets are refused.
            guard timeZoneID.contains("/"), let named = TimeZone(identifier: timeZoneID) else {
                throw MinniError.invalid("timezone must be an IANA zone such as Europe/Paris")
            }
            zone = named
        } else {
            zone = systemTimeZone
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(now) / 1000))
        // The start of the day holding the instant just before today began. Subtracting a
        // calendar day from today's start would land an hour late after a midnight DST jump.
        let yesterday = calendar.startOfDay(for: today.addingTimeInterval(-0.001))
        return NamedDayRange(start: Clock.milliseconds(yesterday), end: Clock.milliseconds(today) - 1, timeZone: zone)
    }

    /// Local wall-clock time, 24-hour, with no zone name or offset, for display.
    public static func localTime(_ ms: Int64, in zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// True when start..end (inclusive) is exactly one local calendar day in `zone`.
    public static func isCalendarDay(start: Int64, end: Int64, in zone: TimeZone) -> Bool {
        guard start <= end else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let startDate = Date(timeIntervalSince1970: Double(start) / 1000)
        let nextDate = Date(timeIntervalSince1970: Double(end + 1) / 1000)
        return Clock.milliseconds(calendar.startOfDay(for: startDate)) == start
            && Clock.milliseconds(calendar.startOfDay(for: nextDate)) == end + 1
            && calendar.isDate(Date(timeIntervalSince1970: Double(end) / 1000), inSameDayAs: startDate)
    }
}
