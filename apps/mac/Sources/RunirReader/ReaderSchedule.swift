import CoreServices
import Foundation
import os
import RunirSources

/// When the next pass is due. A pass is always a whole one, so nothing here says what changed. By `ContinuousClock`,
/// which goes on while the Mac sleeps: what was due during a sleep is due at its end.
struct ReaderSchedule {
    /// Everything goes by it. Tests have shorter ones.
    let minute: Duration
    private(set) var due = ContinuousClock.now
    private var began: ContinuousClock.Instant?
    private var pinged: ContinuousClock.Instant?
    private var looked: ContinuousClock.Instant?
    /// When projects are to be looked for, if at all, and when that last began.
    private var checks: ContinuousClock.Instant?
    private var checked: ContinuousClock.Instant?

    init(minute: Duration) { self.minute = minute }

    var isDue: Bool { due <= .now }
    var checksAreDue: Bool { checks.map { $0 <= .now } ?? false }
    /// Whatever comes first.
    var wakes: ContinuousClock.Instant { min(due, checks ?? due) }

    /// Passes begin at least a quarter of a minute apart.
    private var next: ContinuousClock.Instant { max(.now, (began ?? .now) + minute / 4) }

    /// Files changed. Others will in the next two seconds.
    mutating func ask() { due = min(due, max(.now + minute / 30, next)) }

    /// A window that looks again after a minute, or for the first time, gets a pass.
    mutating func ping() {
        if pinged.map({ .now - $0 >= minute }) ?? true { due = min(due, next) }
        pinged = .now
    }
    /// A window pings every two seconds for as long as it can be seen.
    var isWatched: Bool { pinged.map { .now - $0 < minute / 6 } ?? false }

    /// Every ten seconds while a window pings: whether to look at the files that nobody hears of.
    mutating func shouldLook() -> Bool {
        guard looked.map({ .now - $0 >= minute / 6 }) ?? true else { return false }
        looked = .now
        return true
    }

    /// The next one comes after fifteen minutes, whatever is heard until then.
    mutating func begin() { (began, due) = (.now, .now + minute * 15) }
    /// For a pass that failed, and a store that would not open. The next pass says again whether to look for projects.
    mutating func retry() { (due, checks) = (.now + minute, nil) }
    /// From the beginning, as soon as the window's mark has gone.
    mutating func restart() { (began, due, checks) = (nil, .now, nil) }

    /// After a pass that left activity without a project. At most once a minute, and not again until another pass: a
    /// folder on a disk that does not answer stays without one.
    mutating func askForChecks() { checks = max(.now, checked.map { $0 + minute } ?? .now) }
    mutating func beginChecks() { (checked, checks) = (.now, nil) }
}

/// Hears of changes below the session folders, grouped over two seconds. Some get lost, so it is never the only
/// reason for a pass. A file that a tool keeps open for writing is not heard of until it is closed: see `OpenSessions`.
final class SessionEvents {
    private let stream: FSEventStreamRef
    private final class Listener {
        let changed: @Sendable () -> Void
        init(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }
    }

    init?(_ folders: [URL], latency: Duration, _ changed: @escaping @Sendable () -> Void) {
        let listener = Listener(changed)
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(listener).toOpaque()
        // The stream keeps it, and lets go of it when it is released.
        context.retain = { UnsafeRawPointer(Unmanaged<Listener>.fromOpaque($0!).retain().toOpaque()) }
        context.release = { Unmanaged<Listener>.fromOpaque($0!).release() }
        let made = withExtendedLifetime(listener) {
            FSEventStreamCreate(nil, { _, info, _, _, _, _ in
                Unmanaged<Listener>.fromOpaque(info!).takeUnretainedValue().changed()
            }, &context, folders.map(\.path) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency / .seconds(1), FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone))
        }
        guard let made else { return nil }
        stream = made
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "runir.reader.events", qos: .utility))
        FSEventStreamStart(stream)
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

/// Listens to the session files that were changed last, each by itself. That hears every line of a file which its tool
/// keeps open, as Codex does. One that is taken up again after longer is not heard of, so `look` goes by the dates of all.
final class OpenSessions: @unchecked Sendable {
    private let changed: @Sendable () -> Void
    private let queue = DispatchQueue(label: "runir.reader.files", qos: .utility)
    /// Only in `follow`, which one pass at a time calls.
    private var sources: [[String?]: any DispatchSourceFileSystemObject] = [:]
    /// Every file as it was before the last pass read it.
    private let known = OSAllocatedUnfairLock(initialState: (files: [(file: SourceInput, date: timespec?)](), isLooking: false))

    init(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }

    /// Before the files are read, so that nothing is missed in between. They come with the latest first.
    func follow(_ files: [SourceInput]) {
        let dates = files.map { ($0, Self.changeDate($0)) }
        known.withLock { $0.files = dates }
        let day = Date(timeIntervalSinceNow: -86_400)
        let recent = files.filter { $0.modified.map { $0 > day } ?? false }.prefix(32)
        for gone in Set(sources.keys).subtracting(recent.map(\.fileID)) { sources.removeValue(forKey: gone)?.cancel() }
        for file in recent where sources[file.fileID] == nil {
            let descriptor = PathBelow.open(file.id, below: file.home, flags: O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: queue)
            source.setEventHandler(handler: changed)
            source.setCancelHandler { close(descriptor) }
            source.resume()
            sources[file.fileID] = source
        }
    }

    /// Opens nothing. Not on the thread of the loop, which a disk that does not answer would hold up.
    func look() {
        let files: [(file: SourceInput, date: timespec?)]? = known.withLock { known in
            guard !known.isLooking else { return nil }
            known.isLooking = true
            return known.files
        }
        guard let files else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let hasChanged = files.contains { file, date in
                let now = Self.changeDate(file)
                return now?.tv_sec != date?.tv_sec || now?.tv_nsec != date?.tv_nsec
            }
            known.withLock { $0.isLooking = false }
            if hasChanged { changed() }
        }
    }

    private static func changeDate(_ file: SourceInput) -> timespec? { PathBelow.status(of: file.id, below: file.home)?.st_mtimespec }
}

extension SourceInput {
    /// Another file at the same path is another file.
    fileprivate var fileID: [String?] { [id, identity] }
}
