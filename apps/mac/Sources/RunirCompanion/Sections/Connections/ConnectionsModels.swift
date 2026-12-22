import Foundation

/// How a reader's review time stands. Access stops at that exact time, so the check matches the
/// capture agent's own rule: a reader whose review time is not in the future (or cannot be read) is
/// expired. On the last day the count is in hours, because "1 day left" can mean a few minutes.
enum ReviewState: Equatable, Sendable {
    case ok(daysLeft: Int)
    case expiresSoon(daysLeft: Int)
    /// Less than a day left.
    case lastDay(hoursLeft: Int)
    case expired

    /// "Expires soon" covers this many days left or fewer.
    static let soonThresholdDays = 14

    /// Days are counted up to the next whole day and hours up to the next whole hour, so a reader
    /// with a minute left shows "1 hour left", never "0" while access still works.
    static func evaluate(reviewBy: Date?, now: Date) -> ReviewState {
        guard let reviewBy, reviewBy > now else { return .expired }
        let seconds = reviewBy.timeIntervalSince(now)
        if seconds <= 86_400 { return .lastDay(hoursLeft: Int((seconds / 3_600).rounded(.up))) }
        let daysLeft = Int((seconds / 86_400).rounded(.up))
        return daysLeft <= soonThresholdDays ? .expiresSoon(daysLeft: daysLeft) : .ok(daysLeft: daysLeft)
    }

    var daysLeft: Int? {
        switch self {
        case .ok(let days), .expiresSoon(let days): days
        case .lastDay, .expired: nil
        }
    }

    var label: String {
        switch self {
        case .ok(let days): Self.daysLeftText(days)
        case .expiresSoon(let days): "Expires soon · \(Self.daysLeftText(days))"
        case .lastDay(let hours): "Expires soon · \(hours == 1 ? "1 hour" : "\(hours) hours") left"
        case .expired: "Expired · access stopped"
        }
    }

    private static func daysLeftText(_ days: Int) -> String { days == 1 ? "1 day left" : "\(days) days left" }
}

/// One registered reader, ready to show. It holds no token and no token hash.
struct ReaderRow: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let runsOn: String
    let access: String
    let termsNote: String
    let approved: String?
    let reviewBy: String?
    let state: ReviewState

    var runsAndAccess: String { "\(runsOn) · \(access)" }
}

/// One entry in the access-history reader filter.
struct ReaderChoice: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    /// A reader that is no longer registered but still has reads in the log.
    let isRemoved: Bool
}

/// Names readers for the filter and for the history rows, telling apart readers whose names match.
enum ReaderLabels {
    /// Registered readers first, in registry order, then every other reader id found in the log.
    /// Two registered readers with the same name are told apart by their dates, and by a short id
    /// when even those match. Removed readers have no name to show, so they are "Removed reader",
    /// with a short id once there is more than one.
    /// `registryReadable` is false when the registry could not be read: no reader can then be called
    /// removed, because its name is simply unknown.
    static func make(readers: [ReaderRow], loggedIDs: [String], registryReadable: Bool = true) -> [ReaderChoice] {
        func short(_ id: String) -> String { String(id.replacingOccurrences(of: "-", with: "").prefix(8)) }
        var choices: [ReaderChoice] = []
        let registered = Set(readers.map(\.id))

        let byName = Dictionary(grouping: readers, by: { $0.name.lowercased() })
        for reader in readers {
            var label = reader.name
            if (byName[reader.name.lowercased()]?.count ?? 0) > 1 {
                let dates = [reader.approved.map { "approved \($0)" }, reader.reviewBy.map { "review by \($0)" }].compactMap { $0 }
                label += dates.isEmpty ? "" : " · " + dates.joined(separator: " · ")
                let same = (byName[reader.name.lowercased()] ?? []).filter { other in
                    other.approved == reader.approved && other.reviewBy == reader.reviewBy
                }
                if same.count > 1 { label += " · ID \(short(reader.id))" }
            }
            choices.append(ReaderChoice(id: reader.id, label: label, isRemoved: false))
        }

        let others = Set(loggedIDs).subtracting(registered).sorted()
        for id in others {
            if registryReadable {
                choices.append(ReaderChoice(id: id, label: others.count > 1 ? "Removed reader · ID \(short(id))" : "Removed reader", isRemoved: true))
            } else {
                choices.append(ReaderChoice(id: id, label: "Reader (name unavailable) · ID \(short(id))", isRemoved: false))
            }
        }
        return choices
    }
}

/// One read from the access log. The log keeps request metadata only.
struct AccessRow: Identifiable, Equatable, Sendable {
    let id: Int64
    let time: Date
    let readerID: String
    /// Name of the reader, or "Removed reader" once it is no longer registered.
    let readerName: String
    /// The reader's access level today; nil once it is no longer registered.
    let readerAccess: String?
    /// True when the reader list could not be read, so nothing is known about this reader, which is not
    /// the same as it being removed.
    var readerUnknown = false
    let tool: String
    let rangeStart: Date?
    let rangeEnd: Date?
    let itemCount: Int
    let withheldCount: Int

    /// "12 items", plus "· 2 local-only withheld" only when something was withheld.
    var countsText: String {
        let items = itemCount == 1 ? "1 item" : "\(itemCount) items"
        return withheldCount > 0 ? "\(items) · \(withheldCount) local-only withheld" : items
    }
}

/// Reads grouped under their calendar day, newest day first.
struct AccessDay: Identifiable, Equatable, Sendable {
    let day: Date
    let rows: [AccessRow]
    var id: Date { day }
}

/// The reads shown and their list, with a heading for each day. Grouped once for each page, off the main thread, and
/// not while drawing. A class, so that a redraw does not compare thousands of reads.
final class AccessHistory: Sendable {
    struct Item: Identifiable, Sendable {
        enum Kind: Sendable { case heading(Date), read(AccessRow) }
        /// A read's own number, or for a heading one below zero.
        let id: Int64
        let kind: Kind
    }

    let rows: [AccessRow]
    let items: [Item]

    init(_ rows: [AccessRow], format: ConnectionsFormat) {
        self.rows = rows
        var items: [Item] = []
        for (index, day) in format.group(rows).enumerated() {
            // The position, not the date, names a day: a Mac clock set back can put the same day in the list twice.
            items.append(Item(id: -Int64(index) - 1, kind: .heading(day.day)))
            items += day.rows.map { Item(id: $0.id, kind: .read($0)) }
        }
        self.items = items
    }
}

/// Text and date formatting. English, fixed pattern, so output does not depend
/// on the Mac's region; the time zone is a parameter so tests can pin it, and by default it follows
/// the Mac's current zone. Formatters are built once per pattern and zone: building one per call
/// made a page of 500 reads take over a second.
struct ConnectionsFormat: Sendable {
    var timeZone: TimeZone = .autoupdatingCurrent

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var formatters: [String: DateFormatter] = [:]

        func formatter(_ pattern: String, _ zone: TimeZone) -> DateFormatter {
            lock.withLock {
                let key = "\(zone.identifier)|\(pattern)"
                if let cached = formatters[key] { return cached }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_GB")
                formatter.timeZone = zone
                formatter.dateFormat = pattern
                formatters[key] = formatter
                return formatter
            }
        }
    }

    private static let cache = Cache()

    private func formatter(_ pattern: String) -> DateFormatter { Self.cache.formatter(pattern, timeZone) }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// "17 Dec 2026"
    func date(_ date: Date) -> String { formatter("d MMM yyyy").string(from: date) }

    /// "17 Dec 2026 at 09:00": a review time, to the minute, in the Mac's zone.
    func dateAndTime(_ date: Date) -> String { formatter("d MMM yyyy 'at' HH:mm").string(from: date) }

    /// "19:12"
    func time(_ date: Date) -> String { formatter("HH:mm").string(from: date) }

    /// "Monday, 14 December", with the year when it is not the current one.
    func dayHeading(_ day: Date, now: Date) -> String {
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        return formatter(sameYear ? "EEEE, d MMMM" : "EEEE, d MMMM yyyy").string(from: day)
    }

    /// "14 Dec · 18:00–19:10" within one day, "14 Dec 18:00 – 15 Dec 09:00" across
    /// days, "From …" or "Until …" when only one end was requested, nil when none. The year is
    /// added whenever an end is not in the current year or the two ends differ in year, so a
    /// request that spans a year or ten never reads as a few hours.
    func range(start: Date?, end: Date?, now: Date = Date()) -> String? {
        let currentYear = calendar.component(.year, from: now)
        let showYear = [start, end].compactMap { $0 }.contains { calendar.component(.year, from: $0) != currentYear }
        let day = formatter(showYear ? "d MMM yyyy" : "d MMM"), clock = formatter("HH:mm")
        switch (start, end) {
        case let (start?, end?):
            if calendar.isDate(start, inSameDayAs: end) {
                return "\(day.string(from: start)) · \(clock.string(from: start))–\(clock.string(from: end))"
            }
            return "\(day.string(from: start)) \(clock.string(from: start)) – \(day.string(from: end)) \(clock.string(from: end))"
        case let (start?, nil): return "From \(day.string(from: start)) \(clock.string(from: start))"
        case let (nil, end?): return "Until \(day.string(from: end)) \(clock.string(from: end))"
        case (nil, nil): return nil
        }
    }

    func group(_ rows: [AccessRow]) -> [AccessDay] {
        let calendar = calendar
        // The current day's rows are gathered in one array and pushed when the day changes. Looking at the
        // previous day through `last` would keep a second reference to its rows, and every append would
        // copy them all.
        var days: [AccessDay] = []
        var currentDay: Date?
        var currentRows: [AccessRow] = []
        for row in rows {
            let day = calendar.startOfDay(for: row.time)
            if day != currentDay {
                if let currentDay { days.append(AccessDay(day: currentDay, rows: currentRows)) }
                currentDay = day
                currentRows = []
            }
            currentRows.append(row)
        }
        if let currentDay { days.append(AccessDay(day: currentDay, rows: currentRows)) }
        return days
    }

    /// "claude-code" becomes "Claude Code"; two brand spellings are kept.
    static func displayName(_ raw: String) -> String {
        let brands = ["openai": "OpenAI", "xai": "xAI"]
        return raw.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " }).map { word in
            let lower = word.lowercased()
            return brands[lower] ?? (word.prefix(1).uppercased() + word.dropFirst())
        }.joined(separator: " ")
    }
}
