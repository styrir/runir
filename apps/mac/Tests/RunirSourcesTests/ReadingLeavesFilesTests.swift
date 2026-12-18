import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// SQLite deletes a store's log when the last connection closes, also one that only reads. With a damaged log
/// that loses what the log held, and the next read answers from before it.
@Suite(.limited) struct ReadingLeavesFilesTests {
    let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    @Test(arguments: [true, false], [true, false]) func aReadOnlyConnectionLeavesEveryFile(damaged: Bool, withIndex: Bool) throws {
        let store = try sandbox.store()
        try store.ingest([record("one")])
        let copy = sandbox.root.appendingPathComponent("copy")
        // What an abrupt end leaves: the log as it was, with or without its index.
        #expect(clonefile(sandbox.storeFolder.path, copy.path, 0) == 0)
        let path = copy.appendingPathComponent("activity.sqlite").path
        if !withIndex { try FileManager.default.removeItem(atPath: path + "-shm") }
        if damaged {
            var log = try Data(contentsOf: URL(fileURLWithPath: path + "-wal"))
            try #require(log.count > 600)
            log[500] ^= 1
            try log.write(to: URL(fileURLWithPath: path + "-wal"))
        }
        func files() throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: copy.path).map {
                ($0, try Data(contentsOf: copy.appendingPathComponent($0)))
            })
        }
        let before = try files()
        for access in withIndex ? [SQLiteConnection.Access.sharedLog, .mainFileOnly] : [.logOnly, .mainFileOnly] {
            let connection = try SQLiteConnection(path: path, access: access, busyTimeoutMs: 100)
            _ = try? connection.integer("SELECT count(*) FROM records")
            connection.close()
            let after = try files()
            #expect(after == before, "\(access) changed \(Set(before.keys).union(after.keys).filter { before[$0] != after[$0] })")
        }
    }

    /// As with the library of macOS: the next user finds an empty log instead of none.
    @Test func aStoreThatIsClosedKeepsAnEmptyLog() throws {
        do { try sandbox.store().ingest([record("one")]) }
        let log = sandbox.storeFolder.appendingPathComponent("activity.sqlite-wal")
        #expect(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int == 0)
    }
}
