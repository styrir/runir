import Foundation

/// The bound on a Forget that is finished after it was cut off: the moment the owner confirmed it.
struct LateForget: Sendable {
    let confirmedMs: Int64
    /// This Mac's clock, which also gave the moment of the confirmation and the dates of the lines.
    let now: @Sendable () -> Int64

    /// The last millisecond that comes before the confirmation.
    var lastMs: Int64 { max(confirmedMs, .min + 1) - 1 }

    /// While the clock is behind the confirmation, what is being recorded now looks as if it came before it.
    func checkClock() throws {
        guard now() >= confirmedMs else { throw ForgetNotFinished.clockBehind }
    }
}

/// Why an interrupted Forget is still not finished. Its mark is still there. Says nothing about what was to be forgotten.
enum ForgetNotFinished: Error, Equatable, CustomStringConvertible {
    case clockBehind
    /// The mark is one that this build does not know or cannot read. Only the owner can discard it.
    case unknownMark
    /// It was cut off before it began, when the owner could still have cancelled. Only the owner can say what now.
    case waitsForAnswer
    case otherCaptureFolder
    /// Each read after a removal brought more of what was to be forgotten.
    case moreArrived
    /// One of this window's own. What is left of it is for `WindowTurn.stage` to say.
    case unfinished

    var description: String {
        switch self {
        case .clockBehind: "This Mac’s clock is behind the time of a Forget that is not finished yet. Nothing more was removed. Check the date and time, then try again."
        case .unknownMark: "A Forget could not be finished."
        case .waitsForAnswer: "A Forget was interrupted before it began. Nothing was removed. It is waiting for your answer."
        case .otherCaptureFolder: "A Forget of captured activity is not finished yet, and its original capture folder is not there. Nothing more was removed, and no other folder is touched. Put the original folder back, then try again."
        case .moreArrived: "Older activity that it covers kept arriving. Try again."
        case .unfinished: "The Forget is not finished yet."
        }
    }
}

struct FinishedForget: Sendable {
    /// What it could not confirm, and whether the text is off the disk yet, is to be said as for any Forget.
    let removal: IngestCoordinator.Removal
    let confirmedMs: Int64
    /// Items that match but were recorded since the confirmation. Nil if they could not be counted.
    let kept: Int?

    var words: String {
        let confirmed = Date(timeIntervalSince1970: Double(confirmedMs) / 1000)
            .formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())
        let rest: String? = switch kept {
        case 0: nil
        case 1: "1 matching item recorded since then was kept."
        case let kept?: "\(kept.formatted()) matching items recorded since then were kept."
        case nil: "Matching items recorded since then were kept."
        }
        return ["Finished the Forget from \(confirmed).", rest].compactMap(\.self).joined(separator: " ")
    }

    /// The same with what it could not do.
    var notice: String {
        let problem = removal.problem.map { "Couldn’t confirm removal from all activity. " + $0 }
        return [words, problem, removal.erasure.explanation].compactMap(\.self).joined(separator: " ")
    }
}
