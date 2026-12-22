import Observation

/// Sees to it that nothing asked of the store before a hiding is shown after it, however late the answer comes.
///
/// Each question gets a ticket. Hiding takes all of them away and cancels the work, and an answer is delivered only
/// for a ticket that is still there. Showing again gives none back: what was in hand may hold what a Forget removed
/// meanwhile, so it has to be asked again.
///
/// One for all surfaces that show recorded activity. What a surface already shows it must drop itself while
/// `isHidden`.
@MainActor @Observable final class LateAnswers {
    /// Counted, so that the end of one Forget does not show what a second, confirmed meanwhile, is to hide.
    private var hidings = 0
    @ObservationIgnored private var tickets: [Int: @Sendable () -> Void] = [:]
    @ObservationIgnored private var last = 0

    var isHidden: Bool { hidings > 0 }
    /// How many questions are waiting for their answer.
    var open: Int { tickets.count }

    func hide() {
        hidings += 1
        let cancels = tickets.values
        tickets = [:]
        for cancel in cancels { cancel() }
    }

    /// Once for each `hide`.
    func show() {
        precondition(hidings > 0)
        hidings -= 1
    }

    /// Runs `work` off the main actor and hands over its answer. Throws `CancellationError`, and delivers nothing, if
    /// recorded activity is hidden now or was at any moment since, or if the task that asks is cancelled. Nothing
    /// can come between the last look at the ticket and `deliver`, so keep the answer there and not after the call.
    /// `work` is cancelled too, but has to notice by itself.
    func ask<T: Sendable>(_ work: @escaping @Sendable @concurrent () async throws -> T, deliver: (T) -> Void) async throws {
        try Task.checkCancellation()
        guard !isHidden else { throw CancellationError() }
        let question = Task { try await work() }
        last += 1
        let ticket = last
        tickets[ticket] = { question.cancel() }
        let answer = await withTaskCancellationHandler { await question.result } onCancel: { question.cancel() }
        guard tickets.removeValue(forKey: ticket) != nil, !Task.isCancelled else {
            giveBackOffMain(answer)
            throw CancellationError()
        }
        deliver(try answer.get())
    }
}
