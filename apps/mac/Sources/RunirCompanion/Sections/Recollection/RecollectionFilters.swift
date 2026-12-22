import Foundation
import RunirSources

/// What the owner narrowed a search to.
struct RecollectionFilters: Equatable {
    enum Time: Hashable {
        case any, today, yesterday, last7Days, last30Days
        /// From the first day to the last, both included.
        case days(Date, Date)

        /// Whole local days, so that a search means the same all day long. Nil for any time.
        func range(now: Date = .now, calendar: Calendar = .current) -> Range<Date>? {
            let today = calendar.startOfDay(for: now)
            func day(_ offset: Int, from date: Date) -> Date { calendar.date(byAdding: .day, value: offset, to: date) ?? date }
            switch self {
            case .any: return nil
            case .today: return today..<day(1, from: today)
            case .yesterday: return day(-1, from: today)..<today
            case .last7Days: return day(-6, from: today)..<day(1, from: today)
            case .last30Days: return day(-29, from: today)..<day(1, from: today)
            case .days(let one, let other):
                return calendar.startOfDay(for: min(one, other))..<day(1, from: calendar.startOfDay(for: max(one, other)))
            }
        }
    }

    var time = Time.any
    var source: SourceID?
    var project: ActivityFilter.ProjectScope?
    var kind: ActivityKind?

    func activityFilter(now: Date = .now, calendar: Calendar = .current) -> ActivityFilter {
        ActivityFilter(
            timeMs: time.range(now: now, calendar: calendar).map { $0.lowerBound.milliseconds..<$0.upperBound.milliseconds },
            sources: source.map { [$0] }, kinds: kind.map { [$0] }, project: project)
    }

    /// Whether anything from the screen could get through. Capture has no projects.
    var includesCapture: Bool {
        (source == nil || source == "capture") && (kind == nil || [.screenText, .clipboard].contains(kind))
            && (project == nil || project == .unattributed)
    }
    /// Whether anything said to or by an agent could.
    var includesSessions: Bool { source != "capture" && (kind == nil || [.ownerTurn, .agentTurn].contains(kind)) }
}
