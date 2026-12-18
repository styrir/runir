import Foundation

public enum ReaderOrigin: UInt64, Sendable { case login, window, test }
public enum ReaderPhase: UInt64, Sendable {
    case starting, reading, current, standingAside, longStep, standingBy, stopping
}

public struct ReaderFlags: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let diskFull = Self(rawValue: 1 << 0)
    public static let cannotWrite = Self(rawValue: 1 << 1)
    public static let newerStore = Self(rawValue: 1 << 2)
    public static let olderWindow = Self(rawValue: 1 << 3)
    public static let sourceStalled = Self(rawValue: 1 << 4)
    public static let checksNotAllowed = Self(rawValue: 1 << 5)
    public static let programReplaced = Self(rawValue: 1 << 6)
}

public struct ReaderStatus: Sendable {
    public let instance: UInt16
    public let origin: ReaderOrigin
    public let phase: ReaderPhase
    public let flags: ReaderFlags
    public let beat: UInt16
}

public struct ReaderObservation: Sendable {
    public let held: Bool
    public let status: ReaderStatus?
    /// The start of the watch or the last proof of work, even if the holder has since left.
    public let since: ContinuousClock.Instant
    /// The last answered ping for this holder. A standing word alone leaves this nil.
    public let answered: ContinuousClock.Instant?
    public let login: ReaderLogin?
    public let loginAnswered: ContinuousClock.Instant?
}

public enum ReaderHealth: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case stopped, noAnswer, flags(ReaderFlags)
        /// The window's mark is still there though its change is over, and the reader stands aside for it. The judge
        /// does not know whose mark it is, so the window says this.
        case unfinishedChange
    }

    /// With `upToDateExcept` everything that can be read has been. That many files cannot, which lasts as long as they
    /// are so. Which days they can hold is for the coverage to say.
    case upToDate, upToDateExcept(unreadable: Int), reading(filesLeft: Int), checking
    case notUpdating(Reason, newestRecord: Date? = nil)

    public static func judge(_ sample: ReaderObservation, now: ContinuousClock.Instant,
                             markPresent: Bool, filesLeft: Int?, unreadable: Int,
                             startsInFiveMinutes: Int, newestRecord: Date? = nil) -> Self {
        let silence = (sample.answered ?? sample.since).duration(to: now)
        guard sample.held else {
            if startsInFiveMinutes >= 3 { return .notUpdating(.stopped, newestRecord: newestRecord) }
            return silence >= .seconds(30) ? .notUpdating(.noAnswer, newestRecord: newestRecord) : .checking
        }
        // Not being allowed to look at projects is the owner's choice. Everything else a reader flags is a fault.
        if let faults = sample.status?.flags.subtracting(.checksNotAllowed), !faults.isEmpty { return .notUpdating(.flags(faults)) }
        let deadline = sample.status?.phase == .longStep ? 120 : 30
        if silence >= .seconds(deadline) { return .notUpdating(.noAnswer) }
        guard sample.answered != nil, silence >= .zero, let filesLeft, filesLeft >= 0 else { return .checking }
        if sample.status?.phase == .reading { return .reading(filesLeft: filesLeft) }
        guard sample.status?.phase == .current, silence < .seconds(5), !markPresent,
              filesLeft == 0 else { return .checking }
        return unreadable == 0 ? .upToDate : .upToDateExcept(unreadable: unreadable)
    }
}
