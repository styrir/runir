import Darwin
import Foundation

/// Makes the background reader stand aside for the window. `ActivityStore.locked` asks it before every step, so
/// no writing path can forget to. It only looks: nothing here can remove a mark.
///
/// A pass ends with `ActivityStoreError.turnTaken` at its first step after the window put a mark down, or after
/// anyone else changed the store. Every later step of that pass is refused too, because what it has in hand was
/// read before the change. `begin` starts the next pass.
final class ReaderWatch: @unchecked Sendable {
    private let mark: OwnerMark
    private let window: StoreLock
    private let lock = NSLock()
    private var ended = true
    /// SQLite's count of commits by other connections, as it was when this connection last let go of the gate.
    private var version: Int64 = 0
    /// Only inside the gate.
    private var inStep = false

    /// Tests put things between the look before the gate and the one inside it.
    @TaskLocal static var onLooked: (@Sendable () -> Void)?

    init(folder: String) throws {
        mark = try OwnerMark(folder: folder)
        window = try StoreLock(.window, in: folder)
    }

    /// A mark that asks nothing is as good as gone once its window is.
    var mustStandAside: Bool {
        var stale: OwnerMark.Look?
        while true {
            guard case let look = mark.look(), look != .absent else { return false }
            guard look.asksNothing, !window.isHeldElsewhere else { return true }
            // The same one before and after the look at the window, so it was there at that moment.
            if stale == look { return false }
            stale = look
        }
    }

    /// Once before waiting for the gate, and again inside it, because the mark can come while it waits.
    func look(beforeGate: Bool = false) throws {
        if mustStandAside {
            lock.withLock { ended = true }
            throw ActivityStoreError.turnTaken
        }
        if beforeGate { Self.onLooked?() }
    }

    /// Inside the gate, before the pass reads anything.
    func begin(_ database: SQLiteConnection) throws {
        try look()
        let now = try database.integer("PRAGMA data_version")
        lock.withLock { (version, ended) = (now, false) }
    }

    /// Inside the gate. What is called within a step belongs to it.
    func step<T>(_ database: SQLiteConnection, _ work: () throws -> T) throws -> T {
        if inStep { return try work() }
        try look()
        let now = try database.integer("PRAGMA data_version")
        try lock.withLock {
            if now != version { ended = true }
            if ended { throw ActivityStoreError.turnTaken }
        }
        inStep = true
        defer {
            inStep = false
            let after = try? database.integer("PRAGMA data_version")
            lock.withLock { if let after { version = after } else { ended = true } }
        }
        return try work()
    }
}
