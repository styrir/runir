import CryptoKit
import CSQLite
import Darwin
import Foundation
import os
import RunirReaderLink
import RunirSources

/// Where the sessions are.
public struct ReaderSessions: Sendable {
    let places: [SessionPlace]
    let t3Home: URL?

    /// The owner's, where the tools keep them.
    public init() {
        self.init(ClaudeCodeAdapter(), CodexSessionAdapter(), PiSessionAdapter(), GrokBuildAdapter(), home: T3Store.accountHome)
    }

    /// A test run's, which are all in `root`.
    public init(in root: URL, claude: URL, codex: URL, pi: URL, grok: URL) {
        self.init(ClaudeCodeAdapter(root: claude), CodexSessionAdapter(root: codex), PiSessionAdapter(sessionsFolder: pi),
                  GrokBuildAdapter(root: grok), home: root, usual: [claude, codex, pi, grok].map { String($0.path.dropFirst(root.path.count + 1)) })
    }

    init(_ claude: ClaudeCodeAdapter, _ codex: CodexSessionAdapter, _ pi: PiSessionAdapter, _ grok: GrokBuildAdapter, home: URL?,
         usual: [String] = [".claude/projects", ".codex/sessions", ".pi/agent/sessions", ".grok/sessions"]) {
        t3Home = home
        let home = home ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        places = [SessionPlace(adapter: claude, list: claude.inputs(below:), folder: claude.root, home: home, path: usual[0]),
                  SessionPlace(adapter: codex, list: codex.inputs(below:), folder: codex.root, home: home, path: usual[1]),
                  SessionPlace(adapter: pi, list: pi.inputs(below:), folder: pi.sessionsFolder, home: home, path: usual[2]),
                  SessionPlace(adapter: grok, list: grok.inputs(below:), folder: grok.root, home: home, path: usual[3])]
    }
}

/// One tool's sessions, only for as long as they are in their usual place. A reader that macOS starts reads them this
/// way: anywhere else macOS may ask the owner for access, with nobody there who asked for anything.
struct SessionPlace: SessionAdapter {
    let adapter: any SessionAdapter
    /// What the adapter has in `folder`, without following a link below the folder it is given.
    let list: @Sendable (String) -> [SourceInput]
    let folder: URL
    /// The usual place is `path` in `home`, which is trusted.
    let home: URL, path: String

    var source: SourceID { adapter.source }
    var fileFormats: [Int] { adapter.fileFormats }
    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch { try adapter.read(input, after: cursor) }

    func inputs() throws -> [SourceInput] {
        guard isUsual else { throw SourceRefusal(reason: "The sessions are not in their usual folder") }
        return list(home.path)
    }

    /// No part of the path may be a link. A folder that is not there is in its place: the tool is not installed.
    var isUsual: Bool {
        // As text: a URL that is put together asks the disk whether it is a folder, and follows a link on the way.
        guard folder.path == home.path + "/" + path else { return false }
        let found = PathBelow.open(folder.path, below: home.path, flags: O_RDONLY | O_DIRECTORY | O_NONBLOCK)
        guard found < 0 else { close(found); return true }
        return errno != ELOOP
    }
}

/// What `runir-reader` and `runir-reader-testrun` are made of. Their `main.swift` only says which folder.
public enum ReaderProgram {
    /// For the checks of a build. Opens nothing.
    public static func printBuild() -> Never {
        bundled_sqlite_print()
        exit(0)
    }

    /// Call it on the main thread, which does nothing from then on. The work is on the reader's own thread; signals
    /// and the end of the parent come on a queue of their own.
    ///
    /// For tests, the whole schedule goes by `minute`, and without `hearsChanges` every file event is lost.
    public static func run(folder: URL = ActivityStore.defaultDirectory, sessions: ReaderSessions = ReaderSessions(),
                           startedBy origin: ReaderOrigin, endsWithParent: Bool,
                           minute: Duration = .seconds(60), hearsChanges: Bool = true) -> Never {
        let reader = Reader(folder: folder, sessions: sessions, origin: origin, minute: minute, hearsChanges: hearsChanges)
        var sources: [any DispatchSourceProtocol] = []
        if endsWithParent {
            let parent = getppid()
            let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: reader.ending)
            source.setEventHandler { reader.stop() }
            // It can have ended before anybody listened, or before this program looked.
            source.setRegistrationHandler { if parent == 1 || getppid() != parent { reader.stop() } }
            source.resume()
            sources.append(source)
        }
        for number in [SIGTERM, SIGINT] {
            let source = DispatchSource.makeSignalSource(signal: number, queue: reader.ending)
            source.setEventHandler { reader.stop() }
            // Until somebody listens the signal has to end the process by itself. A handler that does nothing, and not
            // SIG_IGN: programs that the reader starts would inherit that one.
            source.setRegistrationHandler { signal(number) { _ in } }
            source.resume()
            sources.append(source)
        }
        let thread = Thread { reader.work() }
        thread.name = "reader"
        thread.start()
        withExtendedLifetime(sources) { dispatchMain() }
    }
}

/// One thread does the work and publishes it. `stop` comes on `ending` and never waits for that thread.
private final class Reader: Sendable {
    private let folder: URL
    private let places: [SessionPlace]
    private let t3Home: URL?
    private let adapters: [any SessionAdapter]
    private let origin: ReaderOrigin
    private let minute: Duration
    private let hearsChanges: Bool
    /// Kept from pass to pass: a source whose last read has not come back yet is left out.
    private let limits: [SourceID: SessionReadLimit]
    /// Not the main queue: after `dispatchMain` that one no longer runs on the main thread, which Swift takes for a race.
    let ending = DispatchQueue(label: "runir.reader.ending", qos: .userInitiated)
    private let wake = DispatchSemaphore(value: 0)
    private let alarm: any DispatchSourceTimer
    private let program = Reader.programFile
    private typealias Word = (phase: ReaderPhase, flags: ReaderFlags)
    private struct State {
        var isStopping = false, hasRole = false
        /// Files have changed since the last pass began.
        var wasAsked = false
        /// Since the loop last looked.
        var wasPinged = false
        var pass: Task<Void, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(folder: URL, sessions: ReaderSessions, origin: ReaderOrigin, minute: Duration, hearsChanges: Bool) {
        (self.folder, self.origin) = (folder, origin)
        places = sessions.places
        t3Home = sessions.t3Home
        adapters = places.map { origin == .login ? $0 : $0.adapter }
        (self.minute, self.hearsChanges) = (minute, hearsChanges)
        alarm = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "runir.reader.alarm"))
        alarm.setEventHandler { [wake] in wake.signal() }
        alarm.schedule(wallDeadline: .distantFuture)
        alarm.resume()
        limits = Dictionary(uniqueKeysWithValues: adapters.map { ($0.source, SessionReadLimit(.seconds(30))) })
    }

    /// Ends the process within a second, whatever the work is waiting for: a blocked lock does not hear of it. Ending
    /// anywhere is safe, as a kill is. The second is for a step to finish and for the store's log to be merged.
    func stop() {
        let (isFirst, hasRole, pass) = state.withLock { state in
            defer { state.isStopping = true }
            return (!state.isStopping, state.hasRole, state.pass)
        }
        guard hasRole else { _exit(0) }
        guard isFirst else { return }
        ending.asyncAfter(deadline: .now() + 1) { _exit(0) }
        pass?.cancel()
        wake.signal()
    }

    /// A folder that cannot be used at all, not even to say so in it, stays so for long. macOS would start a login
    /// reader again every half minute, so that one waits and looks again. The others end, which a window notices.
    func work() {
        var hasTold = false
        while true {
            do { try workWithRole() } catch {
                if !hasTold { FileHandle.standardError.write(Data("The reader cannot use the activity folder.\n".utf8)) }
                hasTold = true
                guard origin == .login else { _exit(1) }
                Thread.sleep(forTimeInterval: minute / .seconds(1))
            }
        }
    }

    private func workWithRole() throws -> Never {
        try prepareLocks()
        let file = try roleFileNumber(), link = try ReaderLink(directory: folder)
        let login = origin == .login ? try link.answerLoginPings(programMark: Self.programMark()) : nil
        let role = try link.waitForRole(startedBy: origin)
        // Alone on a file that was swapped during the wait, this would be a second reader.
        guard try roleFileNumber() == file else { throw CocoaError(.fileReadUnknown) }
        let pings = try link.onPing(queue: DispatchQueue(label: "runir.reader.ping")) { [self] in
            state.withLock { $0.wasPinged = true }
            wake.signal()
        }
        state.withLock { $0.hasRole = true }
        let folders = places.filter { origin != .login || $0.isUsual }.map(\.folder)
        let events = hearsChanges ? SessionEvents(folders, latency: minute / 30) { [self] in ask() } : nil
        withExtendedLifetime((login, pings, events)) { serve(role) }
    }

    /// The loop needs to hear it once before each pass, however often a tool writes.
    private func ask() {
        let isNew = state.withLock { state in
            defer { state.wasAsked = true }
            return !state.wasAsked
        }
        if isNew { wake.signal() }
    }

    /// Hears of the window's mark, when it is put down and when it goes, though nobody pings.
    private func watchFolder() -> (any DispatchSourceFileSystemObject)? {
        let descriptor = open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: DispatchQueue(label: "runir.reader.folder"))
        source.setEventHandler { [self] in
            // Also if it is gone already: a turn can leave files to read again.
            state.withLock { $0.wasAsked = true }
            wake.signal()
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private var roleFile: String { folder.appendingPathComponent("activity.reader").path }

    /// The lock files have to exist first, and only an opening of the store makes them. Nothing stays open. Without
    /// them nobody can be told why this reader stands by, and nobody can wake it.
    private func prepareLocks() throws {
        while access(roleFile, F_OK) != 0 {
            do { _ = try ActivityStore(forReader: folder) }
            catch where state(after: error).phase == .standingBy { Thread.sleep(forTimeInterval: minute / .seconds(12)) }
            catch where access(roleFile, F_OK) == 0 { break }
        }
    }

    private func roleFileNumber() throws -> ino_t {
        var info = stat()
        guard lstat(roleFile, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return info.st_ino
    }

    /// What to say while the store cannot be used. None of it ends the reader: macOS would start it again and again.
    private func state(after error: any Error) -> Word {
        switch error {
        case ActivityStoreError.turnTaken: (.standingAside, [])
        case ActivityStoreError.newerSchema: (.standingBy, .newerStore)
        case ActivityStoreError.oldStoreInUse: (.standingBy, .olderWindow)
        case ActivityStoreError.database(let code) where code & 0xff == SQLITE_FULL: (.starting, .diskFull)
        case CocoaError.fileWriteOutOfSpace, POSIXError.ENOSPC: (.starting, .diskFull)
        // Not every error on the way to a store says that the disk was full.
        default: (.starting, hasNoRoom ? .diskFull : .cannotWrite)
        }
    }

    private var hasNoRoom: Bool {
        var info = statfs()
        return statfs(folder.path, &info) == 0 && info.f_bavail * UInt64(info.f_bsize) < 1 << 20
    }

    /// The first four bytes of the program file's SHA-256.
    private static func programMark() throws -> UInt32 {
        guard let path = programPath else { throw CocoaError(.fileNoSuchFile) }
        let file = URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
        return SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe)).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static let programPath: [CChar]? = {
        var size = UInt32(0)
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        return _NSGetExecutablePath(&path, &size) == 0 ? path : nil
    }()

    /// Another file at the program's path, or other content in it, gives another answer. Nil if it is gone.
    private static var programFile: [Int64]? {
        var info = stat()
        guard let programPath, stat(programPath, &info) == 0 else { return nil }
        return [Int64(info.st_dev), Int64(bitPattern: info.st_ino), info.st_size,
                Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
    }

    /// Only here and in the work that is under way is anything published: after a pass, when the word changed, and for
    /// a ping. So the beat moves only when the work does. It says `starting` until it has read something.
    private func serve(_ role: ReaderRole) -> Never {
        var store: ActivityStore?
        var word: Word = (.starting, [])
        var schedule = ReaderSchedule(minute: minute)
        let open = hearsChanges ? OpenSessions { [self] in ask() } : nil
        var marks: (any DispatchSourceFileSystemObject)?
        var status: Int32 = 0
        while true {
            // One answer is enough for every ping that came before it.
            while wake.wait(timeout: .now()) == .success {}
            let news = state.withLock { state in
                defer { state.wasPinged = false }
                return state
            }
            if news.isStopping { break }
            if news.wasAsked { schedule.ask() }
            if news.wasPinged {
                schedule.ping()
                if schedule.shouldLook() { open?.look() }
            }
            // Also while it stands by for a newer store, which came with the new program.
            if schedule.isDue, Self.programFile != program {
                word.flags.insert(.programReplaced)
                status = 1
                break
            }
            let last = word
            var hasWorked = false
            // What kept the store from opening can go without a word. A ping looks again at once.
            if store == nil, schedule.isDue || news.wasPinged || word.phase == .standingAside {
                do {
                    store = try ActivityStore(forReader: folder)
                    word = (.starting, [])
                    schedule.restart()
                } catch {
                    word = state(after: error)
                    schedule.retry()
                }
            }
            // SQLite makes its files at the opening, and the folder changes with them.
            if marks == nil { marks = watchFolder() }
            // Before the word goes out, so that it never says `current` when a pass is due.
            if let found = store, found.mustStandAside {
                word.phase = .standingAside
                schedule.restart()
            } else if let found = store, schedule.isDue || schedule.checksAreDue {
                hasWorked = true
                do {
                    if schedule.isDue {
                        state.withLock { $0.wasAsked = false }
                        schedule.begin()
                        word = try pass(over: found, open, role, flags: word.flags, isWatched: schedule.isWatched)
                        if mayCheckProjects, try found.hasUnresolvedFolders { schedule.askForChecks() }
                    }
                    if schedule.checksAreDue {
                        schedule.beginChecks()
                        if mayCheckProjects { try checkProjects(of: found, role, flags: word.flags, isWatched: schedule.isWatched) }
                    }
                } catch is CancellationError { continue }
                catch ActivityStoreError.turnTaken where !found.mustStandAside {
                    // The mark is gone again, or it was another writer, which has none. It may well go on.
                    word.phase = .reading
                    schedule.ask()
                } catch {
                    word = state(after: error)
                    if word.phase == .standingBy { store = nil }
                    if word.phase == .standingAside { schedule.restart() }
                }
                if !word.flags.isEmpty { schedule.retry() }
            }
            if hasWorked || news.wasPinged || word != last { say(word.phase, word.flags, as: role) }
            // A window that died takes its lock away and leaves the mark, which nobody hears of.
            wait(until: word.phase == .standingAside ? .now + minute / 60 : schedule.wakes)
        }
        say(.stopping, word.flags, as: role)
        if let store, !store.mustStandAside { store.mergeLog(patience: 0.5) }
        withExtendedLifetime(marks) {}
        _exit(status)
    }

    private func wait(until due: ContinuousClock.Instant) {
        let left = max(.zero, ContinuousClock.now.duration(to: due)) / .seconds(1)
        // The semaphore's clock stands still while the Mac sleeps. The alarm's goes on, so that what was due during a
        // sleep comes right after it, but somebody can set that one.
        alarm.schedule(wallDeadline: .now() + left)
        _ = wake.wait(timeout: .now() + left)
    }

    /// This thread waits for the work, and `stop` cancels it.
    private func run<T: Sendable>(at priority: TaskPriority, _ work: @escaping @Sendable () async throws -> T) throws -> T {
        let result = OSAllocatedUnfairLock<Result<T, any Error>>(initialState: .failure(CancellationError()))
        let isDone = DispatchSemaphore(value: 0)
        let task = Task.detached(priority: priority) {
            do {
                let value = try await work()
                result.withLock { $0 = .success(value) }
            } catch { result.withLock { $0 = .failure(error) } }
            isDone.signal()
        }
        let isStopping = state.withLock { state in
            state.pass = task
            return state.isStopping
        }
        if isStopping { task.cancel() }
        isDone.wait()
        state.withLock { $0.pass = nil }
        return try result.withLock { $0 }.get()
    }

    /// All that is published. That projects may not be looked at is the owner's choice, not a fault that is tried again
    /// after a minute, so no `Word` has it.
    private func say(_ phase: ReaderPhase, _ flags: ReaderFlags, as role: ReaderRole) {
        try? role.publish(phase, flags: mayCheckProjects ? flags : flags.union(.checksNotAllowed))
    }

    private var mayCheckProjects: Bool { origin != .login || BackgroundChecks.areAllowed(in: folder) }

    /// Looks at the folders that activity was in, with Git. Its limits let it take a minute and a half, and it says
    /// nothing on the way. It begins as a pass does: what it goes by has to be read after the window's last change.
    private func checkProjects(of store: ActivityStore, _ role: ReaderRole, flags: ReaderFlags, isWatched: Bool) throws {
        say(.longStep, flags, as: role)
        try store.beginPass()
        try run(at: isWatched ? .userInitiated : .utility) { _ = try ProjectResolver.attribute(in: store) }
    }

    /// One pass over every session file.
    private func pass(over store: ActivityStore, _ open: OpenSessions?, _ role: ReaderRole, flags: ReaderFlags, isWatched: Bool) throws -> Word {
        say(.reading, flags, as: role)
        try store.beginPass()
        let priority = isWatched ? TaskPriority.userInitiated : .utility
        let reports = try run(at: priority) { [self] in
            try await store.ingestSessions(
                adapters, readers: isWatched ? 4 : 2, priority: priority, limits: limits, t3Home: t3Home,
                progress: { _, _, _ in say(.reading, flags, as: role) },
                listed: { open?.follow($0) },
                clearing: { say(.longStep, flags, as: role) })
        }
        var found = ReaderFlags()
        for report in reports.values {
            if case .failed(let code) = report.erasure { found.insert(code & 0xff == SQLITE_FULL ? .diskFull : .cannotWrite) }
        }
        // A file that could not be read is in the coverage, with the days it can hold. A source that could not be
        // listed is not: its row still says what it said.
        let isStalled = reports.contains { $1.failedInputs.contains($0.rawValue) }
        if isStalled { found.insert(.sourceStalled) }
        return (isStalled ? .reading : .current, found)
    }
}
