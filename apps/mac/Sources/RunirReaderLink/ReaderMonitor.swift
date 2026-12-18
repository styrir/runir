import Foundation
import notify

/// A single observer's pending ping. A late read can prove work only as recently as the
/// baseline, never renew an old answer with the time at which we happened to look.
private struct Answers {
    var identity: UInt64?
    var pending: (beat: UInt16, sent: ContinuousClock.Instant)?
    var answered: ContinuousClock.Instant?

    mutating func observe(_ id: UInt64?, beat: UInt16?, ping: Bool, now: ContinuousClock.Instant) {
        if identity != id { self = Answers(identity: id) }
        guard let beat else { return }
        if let pending, pending.beat != beat {
            answered = pending.sent
            self.pending = nil
        }
        if ping { pending = (beat, now) }
    }
}

public actor ReaderMonitor {
    private let directory: URL
    private let onStatus: (@Sendable () -> Void)?
    private var words: (name: String, status: ReaderSubscription, login: ReaderSubscription)?
    private var worker = Answers()
    private var job = Answers()
    private var since = ContinuousClock.now
    /// What `since` is about, also while no look succeeds.
    private var watched: String?
    /// When a ping was last wanted.
    private var asked: ContinuousClock.Instant?

    public init(directory: URL, onStatus: (@Sendable () -> Void)? = nil) {
        self.directory = directory
        self.onStatus = onStatus
    }

    /// Ping every two seconds while visible. On a status post, read again without pinging.
    public func sample(ping: Bool = true) throws -> ReaderObservation { try sample(ping: ping, now: .now) }

    func sample(ping: Bool, now: ContinuousClock.Instant) throws -> ReaderObservation {
        if ping {
            // Nobody asked for so long: the window was out of sight or the Mac slept. The reader has not been silent.
            if let asked, asked.duration(to: now) > .seconds(10) { (worker, job, since) = (Answers(), Answers(), now) }
            asked = now
        }
        do {
            let link = try ReaderLink(directory: directory)
            if words?.name != link.name {
                words = (link.name, try ReaderSubscription(link.name + ".status", handler: onStatus),
                         try ReaderSubscription(link.name + ".login"))
                worker = Answers()
                job = Answers()
                if watched != nil, watched != link.name { since = now }
                watched = link.name
            }
            guard let words else { throw CocoaError(.fileReadUnknown) }
            let status = ReaderStatus(word: try words.status.read())
            let login = ReaderLogin(word: try words.login.read())
            let held = try link.held()
            let sent = ping && notify_post(link.name + ".ping") == 0
            let holder = held ? status : nil
            worker.observe(holder.map { UInt64($0.instance) << 2 | $0.origin.rawValue },
                           beat: holder?.beat, ping: sent, now: now)
            job.observe(login.map { UInt64($0.instance) << 32 | UInt64($0.programMark) },
                        beat: login?.beat, ping: sent, now: now)
            if let answered = worker.answered { since = answered }
            return ReaderObservation(held: held, status: holder, since: since, answered: worker.answered,
                                     login: login, loginAnswered: job.answered)
        } catch {
            words = nil
            throw error
        }
    }
}
