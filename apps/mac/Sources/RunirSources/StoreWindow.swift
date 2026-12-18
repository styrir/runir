import Darwin
import Foundation

/// Messages never say what was to be forgotten.
package enum StoreWindowError: Error, Equatable, CustomStringConvertible {
    /// Another window has this store.
    case alreadyOpen
    /// This window is already changing the store. One change at a time.
    case inTurn
    /// A Forget has to be finished, or discarded, before anything else.
    case unfinishedForget
    /// Nothing was changed, and there is no mark.
    case markNotWritten(diskFull: Bool)
    /// The mark is still there. `settle()` tries again.
    case markNotRemoved
    /// A Forget was cancelled or refused, and that could not be saved. Nothing was removed, but the next window
    /// will not know. `settle()` tries again.
    case notWithdrawn
    /// That a Forget may begin could not be saved, so it did not. Nothing was removed and nothing is withdrawn. In this
    /// window its mark waits for the owner's answer, as `settle()` says. The next one may find it begun and finish it.
    case notStarted
    /// The mark is not the one the caller means. It was left alone.
    case markChanged

    package var description: String {
        switch self {
        case .alreadyOpen: "Rúnir is already open"
        case .inTurn: "Rúnir is still making another change. Try again in a moment."
        case .unfinishedForget: "An earlier Forget has to be finished first. Nothing was changed."
        case .markNotWritten(let diskFull):
            (diskFull ? "The disk is full" : "The activity folder could not be written") + ". Nothing was changed."
        case .markNotRemoved: "The activity folder could not be written. Rúnir will try again."
        case .notWithdrawn: "The Forget was stopped and nothing was removed, but that could not be saved. Rúnir will try again."
        case .notStarted: "The Forget could not be started and nothing was removed, but Rúnir could not save that. It may still be carried out."
        case .markChanged: "The unfinished Forget has changed. Nothing was discarded."
        }
    }
}

/// The one window on a store, for as long as this lives. It alone puts a mark down or removes one, and it alone
/// gives a turn: the time in which the window may change the store and the background reader may not.
///
/// The order is fixed, because each step protects the next:
/// 1. the mark, flushed to the disk, so that the reader begins nothing more and a crash is noticed;
/// 2. a store whose commits are flushed all the way, opened before the gate is taken (the lock order);
/// 3. the writer gate, held by the turn and not by a thread. While it waits for that it has a lock on the mark, so
///    that every writer lets it go first. It takes that lock last, when it no longer needs the opening;
/// 4. for a Forget, that it has started, flushed to the disk. Until then the owner can cancel, and a window that
///    finds the mark asks. From then on it is finished without asking;
/// 5. the work;
/// 6. the mark goes, then the gate, then the store is closed.
///
/// All of it blocks or waits, so none of it runs on the main thread.
package final class StoreWindow: @unchecked Sendable {
    private let directory: URL
    private let migrations: [String]
    private let seat: StoreLock
    private let mark: OwnerMark
    private let lock = NSLock()
    private var isBusy = false
    /// The mark of a change that is over, if it could not be removed.
    private var past: Past?
    /// A Forget whose start could not be saved. Its mark may say that it started all the same.
    private var unsure: UUID?

    private struct Past {
        let change: OwnerChange
        /// The mark's own file. Writing to it works where the folder refuses the removal.
        let file: FileHandle?
        let isDone: Bool
        var isVoid = false
        /// No later window can carry out what the owner withdrew.
        var isSafe: Bool { isDone || isVoid || change.kind == .turn }
    }

    /// Waits up to `patience` for another window to go. A reader's look holds the same lock for a moment, so a
    /// single try would now and then find a window that is not there.
    package convenience init(directory: URL = ActivityStore.defaultDirectory, patience: Duration = .seconds(1)) throws {
        try self.init(directory: directory, patience: patience, migrations: StoreSchema.migrations)
    }

    init(directory: URL, patience: Duration = .seconds(1), migrations: [String]) throws {
        self.directory = directory
        self.migrations = migrations
        let folder = try StoreFolder(directory: directory, supported: migrations.count)
        folder.opening.release()
        let path = (folder.store.path as NSString).deletingLastPathComponent
        seat = try StoreLock(.window, in: path)
        mark = try OwnerMark(folder: path)
        let deadline = ContinuousClock.now + patience
        while true {
            do { try seat.acquire(blocking: false); break }
            catch ActivityStoreError.storeBusy {
                guard .now < deadline else { throw StoreWindowError.alreadyOpen }
                usleep(10_000)
            }
        }
        mark.removeDraft()
    }

    // MARK: Marks that were left behind

    package enum Unfinished: Equatable, Sendable {
        case nothing
        /// The owner confirmed it and it was started. Show nothing recorded until `turn(finishing:)` has finished it.
        case forget(OwnerChange)
        /// The owner confirmed it, and the window went while cancelling was still possible. Nothing was removed.
        /// Show nothing recorded and ask: either `resume(_:)` and then `turn(finishing:)`, or `askToDiscard()`.
        case pending(OwnerChange)
        /// Show nothing recorded, and offer to discard it.
        case unfinishable
    }

    package enum Leftover: Equatable, Sendable {
        /// A mark that asks nothing. The change itself is made, or withdrawn for good.
        case mark
        /// A Forget that was cancelled or refused, which could not be saved. If the window goes now, the next one
        /// does not know. Warn before closing.
        case notWithdrawn
    }

    /// What this window's changes left in the folder, though they are over. Until it is nil the reader
    /// stands aside. Look after every turn, and call `settle()` to try again. Never waits.
    package var leftover: Leftover? { lock.withLock { past.map { $0.isSafe ? .mark : .notWithdrawn } } }

    /// Looks for a mark before anything is opened for display, and removes one with nothing left to do. As long as
    /// one is there the reader writes nothing, so call this again if a turn could not remove its own.
    package func settle() throws -> Unfinished {
        try whileFree {
            if let past {
                do { try retire(past) }
                // It is no longer there, and something else is.
                catch StoreWindowError.markChanged { keep(nil) }
            }
            switch look() {
            case .absent: return .nothing
            case .unfinishable: return .unfinishable
            case let found where found.asksNothing:
                if let change = found.change { _ = try remove(change) }
                return .nothing
            case .change(let change, .pending): return .pending(change)
            case .change(let change, _): return .forget(change)
            }
        }
    }

    /// Only on the owner's answer to finish a Forget that `settle()` calls pending. It stays the one that was
    /// confirmed then, with its time. Removes nothing: `turn(finishing:)` with the same value is next. Never for one
    /// that this window was to withdraw and could not: that answer still stands, and `settle()` tries again.
    package func resume(_ change: OwnerChange) throws {
        try whileFree {
            let found = look()
            guard !isPast(found) else { throw StoreWindowError.notWithdrawn }
            guard found == .change(change, .pending) else { throw StoreWindowError.markChanged }
            try start(change, try? mark.file(O_RDWR))
        }
    }

    /// The owner's first yes to discarding a Forget. Removes nothing.
    package struct Discard: Sendable {
        fileprivate let file: StoreFile.Identity
        fileprivate let changed: [Int]
        fileprivate let isGone: @Sendable (Data) -> Bool
    }

    /// Only for a mark that `settle()` calls pending or unfinishable, or for a Forget that was started and names a
    /// capture folder which `isGone`: nobody can finish that one. The folder is looked at now and again in
    /// `discard(_:)`. Ask the owner a second time before that.
    package func askToDiscard(ifGone isGone: @escaping @Sendable (Data) -> Bool = { _ in false }) throws -> Discard {
        try whileFree { try discardable(isGone).asked }
    }

    /// Only on the owner's second yes: what was to be forgotten may show again. Runs no Forget. This is the one
    /// way such a mark ever goes unfinished, and only if it is still the one the owner was asked about.
    package func discard(_ asked: Discard) throws {
        try whileFree {
            let (change, found) = try discardable(asked.isGone)
            guard found.file == asked.file, found.changed == asked.changed else { throw StoreWindowError.markChanged }
            if let change { try retire(Past(change: change, file: try? mark.file(O_RDWR), isDone: false)) }
            else { _ = try mark.remove() }
        }
    }

    /// The change is nil if this build cannot read it.
    private func discardable(_ isGone: @escaping @Sendable (Data) -> Bool) throws -> (change: OwnerChange?, asked: Discard) {
        let found = look()
        switch found {
        case .unfinishable: break
        case .change(_, .pending) where !found.asksNothing: break
        case .change(let change, .started) where change.forget?.captureFolder.map(isGone) == true: break
        default: throw StoreWindowError.markChanged
        }
        guard let info = try mark.status() else { throw StoreWindowError.markChanged }
        return (found.change, Discard(file: .init(device: info.st_dev, inode: info.st_ino),
                                      changed: [Int(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec], isGone: isGone))
    }

    // MARK: The turn

    /// Waits until the reader's step in flight has ended, runs `work` with nobody else writing, and returns what
    /// it returns. `work` may suspend and change threads. It writes through the store it is given, whose
    /// commits are flushed to the disk. It must not open a store or ask for colours, nor wait for anything that does.
    ///
    /// Cancelling ends the wait: the mark goes and nothing was changed. If that could not be saved it throws
    /// `notWithdrawn`, never `CancellationError`. Once `work` has begun it is carried through and does not see the
    /// cancellation.
    ///
    /// If `work` throws, the mark of a Forget stays, because part of it may be done: `turn(finishing:)` runs the
    /// rest, in this window or the next. So return normally once nothing is left to do.
    @concurrent package func turn<T: Sendable>(
        _ kind: OwnerChange.Kind, confirmedMs: Int64, _ work: @escaping @Sendable (ActivityStore) async throws -> T
    ) async throws -> T {
        try claim()
        defer { unclaim() }
        try Task.checkCancellation()
        if let past {
            do { try retire(past) } catch { guard leftover == .mark else { throw error } }
        }
        // A mark with nothing left to do may still be there. The new one replaces it.
        let found = mark.lookAgain()
        guard found.asksNothing || isPast(found) else { throw StoreWindowError.unfinishedForget }
        let change = OwnerChange(kind, confirmedMs: confirmedMs)
        let (file, isFlushed) = try mark.put(change)
        keep(nil)
        return try await carryOut(change, file, isNew: true, isFlushed: isFlushed, work)
    }

    /// The same for a Forget that was started before, as `settle()` says, or that the owner had resumed. Cancelling
    /// the wait leaves the mark.
    @concurrent package func turn<T: Sendable>(
        finishing change: OwnerChange, _ work: @escaping @Sendable (ActivityStore) async throws -> T
    ) async throws -> T {
        try claim()
        defer { unclaim() }
        let found = look()
        guard found == .change(change, .started), !isPast(found) else { throw StoreWindowError.markChanged }
        return try await carryOut(change, try? mark.file(O_RDWR), isNew: false, isFlushed: false, work)
    }

    private func carryOut<T: Sendable>(
        _ change: OwnerChange, _ file: FileHandle?, isNew: Bool, isFlushed: Bool,
        _ work: @escaping @Sendable (ActivityStore) async throws -> T
    ) async throws -> T {
        func withdraw() throws {
            if isNew { try retire(Past(change: change, file: file, isDone: false)) }
        }
        let store: ActivityStore
        do {
            try Self.onStep?(.open)
            store = try await openStore()
            try Self.onStep?(.wait)
            try await waitForGate(of: store, file)
        } catch {
            try withdraw()
            throw error
        }
        // The store goes after this, so it is closed last.
        defer { store.writer.letGo() }
        do {
            // Nothing is removed under a mark that a power cut could undo.
            if !isFlushed { try mark.flushFolder(.flushFolderAgain) }
            try Task.checkCancellation()
        } catch {
            try withdraw()
            throw error
        }
        // The last moment to cancel has passed. From here on it is begun, or it is for the owner to answer.
        if isNew, change.forget != nil { try start(change, file) }
        try? Self.onStep?(.work)
        // A task of its own does not inherit the cancellation.
        let result = await Task { try await WriterGate.$inTurn.withValue(true) { try await work(store) } }.result
        if case .failure = result, change.forget != nil { return try result.get() }
        // The change is made, so this is no failure of it. `leftover` tells.
        try? retire(Past(change: change, file: file, isDone: true))
        try? Self.onStep?(.letGo)
        return try result.get()
    }

    /// Blocks no thread, so that cancelling ends it. Each writer can finish the step it has set out on, and no more.
    private func waitForGate(of store: ActivityStore, _ file: FileHandle?) async throws {
        guard let mark = file?.fileDescriptor else {
            while try !store.writer.tryHold() { try await Task.sleep(for: .milliseconds(10)) }
            return
        }
        defer { flock(mark, LOCK_UN) }
        var isNext = false
        while true {
            // A writer that looks has it too, for a moment.
            if !isNext {
                isNext = flock(mark, LOCK_EX | LOCK_NB) == 0
                if isNext { try Self.onStep?(.next) }
            }
            if try store.writer.tryHold() {
                // Still in the turn's hand, so no writer begins a step after this. `carryOut` lets go of the hold only
                // once it has it, so a failure here must do it.
                do { try Self.onStep?(.held) } catch { store.writer.letGo(); throw error }
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Opening can wait for another process that creates or upgrades the store. On a thread of its own, so that
    /// a cancelled turn can leave it behind. A store that still opens after that is closed unused, and is
    /// neither created nor upgraded unless that had begun.
    private func openStore() async throws -> ActivityStore {
        let isOver = Flag()
        defer { isOver.raise() }
        let (stream, send) = AsyncStream.makeStream(of: Result<ActivityStore, Error>.self)
        let thread = Thread { [directory, migrations] in
            send.yield(Result {
                try ActivityStore(forTurn: directory, migrations: migrations) { if isOver.isRaised { throw CancellationError() } }
            })
            send.finish()
        }
        thread.qualityOfService = .userInitiated
        thread.start()
        for await result in stream { return try result.get() }
        throw CancellationError()
    }

    /// What the mark says, unless this window knows that it may not be so after a power cut.
    private func look() -> OwnerMark.Look {
        let found = mark.lookAgain()
        guard let change = found.change, change.id == unsure, found == .change(change, .started) else { return found }
        return .change(change, .pending)
    }

    /// Cancelling is over. Saved before anything is removed, because whoever finds this does not ask again.
    private func start(_ change: OwnerChange, _ file: FileHandle?) throws {
        guard let file else { throw StoreWindowError.notStarted }
        do {
            try mark.set(.started, of: change, in: file, .start, .flushStart)
            unsure = nil
        } catch {
            unsure = change.id
            try? mark.set(.pending, of: change, in: file)
            throw StoreWindowError.notStarted
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var isRaised: Bool { lock.withLock { raised } }
        func raise() { lock.withLock { raised = true } }
    }

    private func keep(_ past: Past?) { lock.withLock { self.past = past } }

    private func isPast(_ found: OwnerMark.Look) -> Bool { past.map { $0.change == found.change } ?? false }

    /// Takes away the mark of a change that is over, and remembers it if that fails. What was withdrawn is first
    /// written down in the mark itself: the next window must not carry it out, whatever becomes of the file.
    private func retire(_ ended: Past) throws {
        var past = ended
        func void() {
            guard !past.isVoid, let file = past.file else { return }
            past.isVoid = (try? mark.set(.void, of: past.change, in: file, .void, .flushVoid)) != nil
        }
        if !past.isSafe { void() }
        do {
            guard try remove(past.change) || past.isSafe else { throw StoreWindowError.markNotRemoved }
            keep(nil)
        } catch {
            void()
            keep(past)
            throw past.isSafe ? error : StoreWindowError.notWithdrawn
        }
    }

    /// Returns false if the mark is gone, but a power cut could bring it back.
    private func remove(_ change: OwnerChange) throws -> Bool {
        switch mark.lookAgain() {
        case .absent: return (try? mark.flushFolder(.flushRemoval)) != nil
        case let found where found.change == change: return try mark.remove()
        default: throw StoreWindowError.markChanged
        }
    }

    private func claim() throws {
        try lock.withLock {
            guard !isBusy else { throw StoreWindowError.inTurn }
            isBusy = true
        }
    }
    private func unclaim() { lock.withLock { isBusy = false } }

    private func whileFree<T>(_ work: () throws -> T) throws -> T {
        try claim()
        defer { unclaim() }
        return try work()
    }

    // MARK: For tests

    /// Called before each step that a kill or a failure can fall on. Throwing stands for the step failing.
    enum Step: CaseIterable { case create, write, flush, rename, flushFolder, open, wait, next, held, flushFolderAgain, start, flushStart, work, void, flushVoid, remove, flushRemoval, letGo }
    @TaskLocal static var onStep: (@Sendable (Step) throws -> Void)?
}

/// The only code that changes the mark. It is private to this file so that the window, which holds the seat, is the
/// only one that can.
private extension OwnerMark {
    static let draft = ".owner-change"

    func removeDraft() { unlinkat(folder, Self.draft, 0) }

    /// Hidden name, full flush, rename, folder flush, so the mark is whole or absent. `isFlushed` is false if
    /// only the last step failed: the mark is there for every process, but a power cut could still undo it.
    func put(_ change: OwnerChange) throws -> (file: FileHandle, isFlushed: Bool) {
        OffMain.expect()
        let handle: FileHandle
        do {
            let bytes = try change.bytes
            // Never put down what nobody could read back.
            guard bytes.count <= Self.sizeLimit, try OwnerChange.read(bytes) == (change, .pending) else { throw POSIXError(.EINVAL) }
            removeDraft()
            try StoreWindow.onStep?(.create)
            let file = openat(folder, Self.draft, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw Self.failure }
            handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try StoreWindow.onStep?(.write)
            try handle.write(contentsOf: bytes)
            try StoreWindow.onStep?(.flush)
            try Self.flush(file)
            try StoreWindow.onStep?(.rename)
            guard renameat(folder, Self.draft, folder, Self.name) == 0 else { throw Self.failure }
        } catch {
            removeDraft()
            throw StoreWindowError.markNotWritten(diskFull: Self.isDiskFull(error))
        }
        return (handle, (try? flushFolder(.flushFolder)) != nil)
    }

    /// Changes the one digit in place, so it works where the folder cannot be written to.
    func set(_ phase: OwnerChange.Phase, of change: OwnerChange, in file: FileHandle,
             _ write: StoreWindow.Step? = nil, _ flush: StoreWindow.Step? = nil) throws {
        OffMain.expect()
        try file.seek(toOffset: 0)
        let bytes = try file.read(upToCount: Self.sizeLimit) ?? Data()
        guard try OwnerChange.read(bytes).change == change, let place = OwnerChange.placeOfPhase(in: bytes) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let write { try StoreWindow.onStep?(write) }
        try file.seek(toOffset: UInt64(place))
        try file.write(contentsOf: Data("\(phase.rawValue)".utf8))
        if let flush { try StoreWindow.onStep?(flush) }
        try Self.flush(file.fileDescriptor)
    }

    func flushFolder(_ step: StoreWindow.Step) throws {
        do {
            try StoreWindow.onStep?(step)
            try Self.flush(folder)
        } catch { throw StoreWindowError.markNotWritten(diskFull: Self.isDiskFull(error)) }
    }

    /// Returns false if a power cut can still bring the mark back. A finished Forget is then finished once more.
    func remove() throws -> Bool {
        OffMain.expect()
        do {
            try StoreWindow.onStep?(.remove)
            if unlinkat(folder, Self.name, 0) != 0, errno != ENOENT {
                // Another program may have left a folder there. An empty one can go.
                guard unlinkat(folder, Self.name, AT_REMOVEDIR) == 0 else { throw Self.failure }
            }
        } catch { throw StoreWindowError.markNotRemoved }
        return (try? flushFolder(.flushRemoval)) != nil
    }

    private static var failure: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func isDiskFull(_ error: Error) -> Bool {
        if let error = error as? POSIXError { return [.ENOSPC, .EDQUOT].contains(error.code) }
        return (error as? CocoaError)?.code == .fileWriteOutOfSpace
    }

    /// Through the drive's own cache. Like SQLite, settle for less on a volume that cannot do that.
    private static func flush(_ file: Int32) throws {
        guard fcntl(file, F_FULLFSYNC) == 0 || fsync(file) == 0 else { throw failure }
    }
}
