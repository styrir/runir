import Foundation
import CSQLite
import Darwin
import XCTest
@testable import MinniCore

private struct RejectingAuthorizer: AdminAuthorizer {
    func authorize(_ action: String) throws { throw MinniError.invalid("denied: \(action)") }
}

final class Round23aTests: XCTestCase {
    func testGrantRequiresConfirmationBeforeAuthentication() throws {
        let args = ["consumer", "add", "--client", "codex", "--provider", "openai",
                    "--tiers", "summaries,raw", "--terms-note", "fixture", "--review-by", "2099-01-01T00:00:00Z"]
        let auth = RejectingAuthorizer()
        XCTAssertThrowsError(try CLIAdminAuthorization.requireIfNeeded(args, authorizer: auth) { grant in
            XCTAssertEqual(grant.client, "codex")
            XCTAssertEqual(grant.provider, "openai")
            XCTAssertEqual(grant.tiers, ["summaries", "raw"])
            XCTAssertEqual(grant.review, "2099-01-01T00:00:00.000Z")
            return false
        }) { XCTAssertEqual(String(describing: $0), "Agent access cancelled") }
        XCTAssertThrowsError(try CLIAdminAuthorization.requireIfNeeded(args, authorizer: auth) { _ in true }) {
            XCTAssertEqual(String(describing: $0), "denied: grant codex access via openai")
        }
        XCTAssertThrowsError(try CLIAdminAuthorization.requireIfNeeded(["consumer", "add"], authorizer: auth) { _ in
            XCTFail("Incomplete request reached confirmation")
            return true
        })
    }

    private let stamp: Int64 = 2_000_000_000_000

    private func insert(_ id: String, into store: EventStore, ts: Int64? = nil, source: String = "minni") throws {
        let input = event(id, ts: ts ?? stamp, text: "synthetic \(id)", source: source,
                          app: id == "app" ? "Other" : "Editor", bundle: id == "app" ? "other.app" : "dev.synthetic",
                          url: id == "domain" ? "https://example.test/page" : nil)
        if source == "minni" { XCTAssertTrue(try store.insertCapturedEvent(input, content: captured(input))) }
        else { XCTAssertTrue(try store.insertImportedEvent(input)) }
    }

    private func count(_ table: String, file: URL) throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw MinniError.database("Cannot open test snapshot")
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM \(table)", -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MinniError.database("Cannot count test snapshot")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw MinniError.database("Test count failed") }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func snapshotFiles(_ store: EventStore) throws -> [URL] {
        try store.snapshots().map { store.directory.appendingPathComponent("snapshots/\($0.name)") }
    }

    private func assertAllSnapshotsLack(_ id: String, store: EventStore, file: StaticString = #filePath, line: UInt = #line) throws {
        for snapshot in try snapshotFiles(store) {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(snapshot.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK, file: file, line: line)
            guard let db else { continue }
            defer { sqlite3_close(db) }
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM events WHERE id=?", -1, &statement, nil), SQLITE_OK, file: file, line: line)
            guard let statement else { continue }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW, file: file, line: line)
            XCTAssertEqual(sqlite3_column_int64(statement, 0), 0, file: file, line: line)
        }
    }

    func testVerifiedPromotionCountsAndPermissions() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        try insert("first", into: store)
        try store.insertSummary(id: "summary", start: stamp, end: stamp, name: "Synthetic", text: "summary", apps: [], eventIDs: [])
        let item = try store.snapshotNow()
        XCTAssertTrue(item.verified)
        let snapshot = store.directory.appendingPathComponent("snapshots/\(item.name)")
        XCTAssertEqual(try count("events", file: snapshot), try store.count("events"))
        XCTAssertEqual(try count("summaries", file: snapshot), try store.count("summaries"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path + ".partial"))
        let dirMode = try FileManager.default.attributesOfItem(atPath: snapshot.deletingLastPathComponent().path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: snapshot.path)[.posixPermissions] as? Int
        XCTAssertEqual(dirMode, 0o700)
        XCTAssertEqual(fileMode, 0o600)
        let perf = try String(contentsOf: store.directory.appendingPathComponent("perf.log"), encoding: .utf8)
        XCTAssertTrue(perf.contains("snapshot_ms="))
        XCTAssertTrue(perf.contains("snapshot_bytes="))
        XCTAssertTrue(perf.contains("snapshot_result=ok"))
    }

    func testDataDirectoryRemainsExcludedFromTimeMachine() throws {
        let dir = try temporaryBeforeConsent(self)
        let store = try EventStore(directory: dir)
        _ = try store.snapshotNow()
        let hasExclusion = dir.path.withCString { path in
            "com.apple.metadata:com_apple_backup_excludeItem".withCString { name in
                getxattr(path, name, nil, 0, 0, 0) >= 0
            }
        }
        XCTAssertTrue(hasExclusion)
    }

    func testVerificationFailureKeepsExistingSnapshotAndDeletesPartial() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        try insert("first", into: store)
        let first = try store.snapshotNow()
        let later = Date().addingTimeInterval(2)
        XCTAssertThrowsError(try store.upkeep!.withSnapshotMaintenance {
            try store.upkeep!.snapshotNowLocked(at: later, verificationHook: { throw MinniError.database("simulated verification failure") })
        })
        XCTAssertEqual(try store.snapshots().map(\.name), [first.name])
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.appendingPathComponent("snapshots").path)
        XCTAssertFalse(files.contains { $0.hasSuffix(".partial") })
        let perf = try String(contentsOf: store.directory.appendingPathComponent("perf.log"), encoding: .utf8)
        XCTAssertTrue(perf.contains("snapshot_result=failed:"))
    }

    func testRetentionKeepsNewestVerifiedSnapshots() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let base = Date()
        for offset in 0..<4 {
            _ = try store.upkeep!.withSnapshotMaintenance {
                try store.upkeep!.snapshotNowLocked(keep: 2, at: base.addingTimeInterval(Double(offset * 2)))
            }
        }
        let items = try store.snapshots()
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy(\.verified))
        XCTAssertTrue(items[0].name > items[1].name)
    }

    func testConfiguredRetentionKeepsFiveDuringPrePurgeSnapshot() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        var config = try DataDirectory.loadConfig(at: store.directory)
        config.snapshotKeep = 5
        try JSONEncoder().encode(config).write(to: store.directory.appendingPathComponent("config.json"), options: .atomic)
        let base = Date().addingTimeInterval(-100)
        for offset in 0..<5 {
            _ = try store.upkeep!.withSnapshotMaintenance {
                try store.upkeep!.snapshotNowLocked(keep: 5, at: base.addingTimeInterval(Double(offset * 2)))
            }
        }
        let priorNewest = try XCTUnwrap(store.snapshots().first).name
        try insert("expired", into: store, ts: Clock.milliseconds() - 31 * 86_400_000) // a purge with nothing to delete does nothing
        XCTAssertThrowsError(try store.retractingMutation(.purge(now: Clock.milliseconds()), preSnapshot: true) {
            let snapshots = try store.snapshots()
            XCTAssertEqual(snapshots.count, 5)
            XCTAssertNotEqual(snapshots.first?.name, priorNewest)
            throw MinniError.database("stop before purge mutation")
        })
    }

    func testLargeBackupGetsProportionalTimeLimit() {
        XCTAssertEqual(snapshotBackupTimeLimit(estimatedBytes: 0), 60)
        XCTAssertEqual(snapshotBackupTimeLimit(estimatedBytes: 380_000_000), 180)
    }

    func testBackupTimeoutKeepsEarlierSnapshotAndRemovesPartial() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        for index in 0..<100 { try insert("seed-\(index)", into: store) }
        let prior = try store.snapshotNow()
        XCTAssertThrowsError(try store.upkeep!.withSnapshotMaintenance {
            try store.upkeep!.snapshotNowLocked(stepPages: 1, backupTimeLimitOverride: 0)
        })
        XCTAssertEqual(try store.snapshots().map(\.name), [prior.name])
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.appendingPathComponent("snapshots").path)
        XCTAssertFalse(files.contains { $0.contains(".partial") })
        let perf = try String(contentsOf: store.directory.appendingPathComponent("perf.log"), encoding: .utf8)
        XCTAssertTrue(perf.contains("snapshot_result=failed:backup"))
    }

    func testForgetKindsRetractEveryOldSnapshot() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        var preOffset = 10
        for (id, action) in [
            ("last", { try store.forgetLast(minutes: 2, now: self.stamp) }),
            ("range", { try store.forgetRange(start: self.stamp, end: self.stamp) }),
            ("app", { try store.forgetApp("other.app") }),
            ("domain", { try store.forgetDomain("example.test") }),
            ("clear", { try store.clearAll(allSources: true) })
        ] {
            try insert(id, into: store, ts: id == "last" ? stamp - 60_000 : stamp)
            _ = try store.upkeep!.withSnapshotMaintenance {
                try store.upkeep!.snapshotNowLocked(at: Date().addingTimeInterval(Double(preOffset)))
            }
            preOffset += 2
            try action()
            XCTAssertEqual(try store.snapshots().count, 1, id)
            try assertAllSnapshotsLack(id, store: store)
        }
    }

    func testRetentionPurgeDeletesExpiredRowsWithoutTouchingSnapshots() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let now = Clock.milliseconds() + 91 * 86_400_000
        try insert("old", into: store, ts: now - 31 * 86_400_000)
        try insert("fresh", into: store, ts: now - 30 * 86_400_000)
        try insert("archive", into: store, ts: now - 60 * 86_400_000, source: "pieces-import")
        try store.log(consumer: "synthetic", tool: "search", start: nil, end: nil, count: 1, withheld: 0)
        let base = Date().addingTimeInterval(-100)
        for offset in 0..<2 {
            _ = try store.upkeep!.withSnapshotMaintenance {
                try store.upkeep!.snapshotNowLocked(at: base.addingTimeInterval(Double(offset * 2)))
            }
        }
        let before = try store.snapshots()
        XCTAssertEqual(before.count, 2)
        let perfURL = store.directory.appendingPathComponent("perf.log")
        let perfBefore = try Data(contentsOf: perfURL)

        try store.retentionPurge(now: now)

        XCTAssertNil(try store.item(id: "old"))
        XCTAssertNotNil(try store.item(id: "fresh"))
        XCTAssertNotNil(try store.item(id: "archive"))
        XCTAssertEqual(try store.count("access_log"), 0)
        let after = try store.snapshots()
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(after.map(\.name), before.map(\.name))
        XCTAssertTrue(after.allSatisfy(\.verified))
        for snapshot in try snapshotFiles(store) {
            XCTAssertEqual(try count("events", file: snapshot), 3)
        }
        XCTAssertEqual(try Data(contentsOf: perfURL), perfBefore)
    }

    func testPurgeRetractsOldSnapshotsAndKeepsImportedRows() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        try insert("old", into: store, ts: stamp - 31 * 86_400_000)
        try insert("archive", into: store, ts: stamp - 60 * 86_400_000, source: "pieces-import")
        let base = Date().addingTimeInterval(-100)
        for offset in 0..<2 {
            _ = try store.upkeep!.withSnapshotMaintenance {
                try store.upkeep!.snapshotNowLocked(at: base.addingTimeInterval(Double(offset * 2)))
            }
        }
        XCTAssertEqual(try store.snapshots().count, 2)
        try store.purge(now: stamp)
        XCTAssertEqual(try store.snapshots().count, 1)
        try assertAllSnapshotsLack("old", store: store)
        XCTAssertNotNil(try store.item(id: "archive"))
    }

    func testRestoreRoundTripKeepsReplacedStoreCopy() throws {
        let dir = try temporaryBeforeConsent(self)
        var store: EventStore? = try EventStore(directory: dir)
        try insert("first", into: try XCTUnwrap(store))
        let item = try XCTUnwrap(store).snapshotNow()
        try insert("second", into: try XCTUnwrap(store))
        store = nil
        try SnapshotRestore.restore(item.name, directory: dir)
        let restored = try EventStore(directory: dir)
        XCTAssertEqual(try restored.count("events"), 1)
        XCTAssertNotNil(try restored.item(id: "first"))
        XCTAssertNil(try restored.item(id: "second"))
        let copies = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("pre-restore-") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try count("events", file: dir.appendingPathComponent("\(copies[0])/minni.sqlite")), 2)
    }

    func testRestoreCopyListSizeAndGatedDiscard() throws {
        let dir = try temporaryBeforeConsent(self)
        var store: EventStore? = try EventStore(directory: dir)
        try insert("first", into: try XCTUnwrap(store))
        let snapshot = try XCTUnwrap(store).snapshotNow()
        try insert("second", into: try XCTUnwrap(store))
        store = nil
        try SnapshotRestore.restore(snapshot.name, directory: dir)
        let copy = try XCTUnwrap(RestoreCopy.list(directory: dir).first)
        XCTAssertTrue(copy.name.hasPrefix("pre-restore-"))
        XCTAssertGreaterThan(copy.bytes, 0)
        XCTAssertThrowsError(try RestoreCopy.discard("../outside", directory: dir))
        var held: EventStore? = try EventStore(directory: dir)
        XCTAssertThrowsError(try RestoreCopy.discard(copy.name, directory: dir))
        withExtendedLifetime(held) {}
        held = nil
        let authorizer = RejectingAuthorizer()
        XCTAssertThrowsError(try CLIAdminAuthorization.requireIfNeeded(
            ["snapshot", "discard-restore-copy", copy.name], authorizer: authorizer))
        XCTAssertEqual(try RestoreCopy.list(directory: dir).count, 1)
        try RestoreCopy.discard(copy.name, directory: dir)
        XCTAssertTrue(try RestoreCopy.list(directory: dir).isEmpty)
    }

    func testForgetRemovesEmptyRestoreFolderButBlocksOnUnknownContents() throws {
        let dir = try temporaryBeforeConsent(self)
        let store = try EventStore(directory: dir)
        try insert("gone", into: store)
        let empty = dir.appendingPathComponent("pre-restore-empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        try store.forgetRange(start: stamp, end: stamp)
        XCTAssertNil(try store.item(id: "gone"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
        try insert("kept", into: store)
        let odd = dir.appendingPathComponent("pre-restore-odd", isDirectory: true)
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: odd.appendingPathComponent("minni.sqlite-wal"))
        XCTAssertThrowsError(try store.forgetRange(start: stamp, end: stamp))
        XCTAssertTrue(FileManager.default.fileExists(atPath: odd.path))
        XCTAssertNotNil(try store.item(id: "kept"))
    }

    func testForgetRetractsRestoreCopyAndPreservesOtherRows() throws {
        let dir = try temporaryBeforeConsent(self)
        var store: EventStore? = try EventStore(directory: dir)
        try insert("forgotten", into: try XCTUnwrap(store))
        let snapshot = try XCTUnwrap(store).snapshotNow()
        try insert("newer", into: try XCTUnwrap(store), ts: stamp + 1)
        store = nil
        try SnapshotRestore.restore(snapshot.name, directory: dir)
        let copy = try XCTUnwrap(RestoreCopy.list(directory: dir).first)
        let file = dir.appendingPathComponent("\(copy.name)/minni.sqlite")
        XCTAssertEqual(try count("events", file: file), 2)
        let restored = try EventStore(directory: dir)
        try restored.forgetRange(start: stamp, end: stamp)
        XCTAssertEqual(try count("events", file: file), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(try restored.item(id: "forgotten"))
        try assertAllSnapshotsLack("forgotten", store: restored)
    }

    func testRestoreThenForgetCleansRestoreCopiesAndReplacesRollingSnapshots() throws {
        let dir = try temporaryBeforeConsent(self)
        var store: EventStore? = try EventStore(directory: dir)
        try insert("forgotten", into: try XCTUnwrap(store))
        let item = try XCTUnwrap(store).snapshotNow()
        try insert("later", into: try XCTUnwrap(store))
        store = nil
        try SnapshotRestore.restore(item.name, directory: dir)
        let restored = try EventStore(directory: dir)
        let legacyCopy = dir.appendingPathComponent("pre-restore-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyCopy, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: dir.appendingPathComponent("snapshots/\(item.name)"),
                                         to: legacyCopy.appendingPathComponent("minni.sqlite"))
        XCTAssertEqual(try count("events", file: legacyCopy.appendingPathComponent("minni.sqlite")), 1)
        try restored.forgetRange(start: stamp, end: stamp)
        XCTAssertNil(try restored.item(id: "forgotten"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyCopy.appendingPathComponent("minni.sqlite").path))
        XCTAssertEqual(try count("events", file: legacyCopy.appendingPathComponent("minni.sqlite")), 0)
        try assertAllSnapshotsLack("forgotten", store: restored)
    }

    func testRestoreRefusesWhileStoreIsHeld() throws {
        let dir = try temporaryBeforeConsent(self)
        let store = try EventStore(directory: dir)
        let item = try store.snapshotNow()
        XCTAssertThrowsError(try SnapshotRestore.restore(item.name, directory: dir))
        withExtendedLifetime(store) {}
    }

    func testCaptureInsertContinuesDuringIncrementalSnapshot() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        for index in 0..<100 { try insert("seed-\(index)", into: store) }
        let stepped = DispatchSemaphore(value: 0)
        let continueBackup = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? store.upkeep!.withSnapshotMaintenance {
                var paused = false
                return try store.upkeep!.snapshotNowLocked(stepPages: 1, stepHook: {
                    if !paused {
                        paused = true
                        stepped.signal()
                        _ = continueBackup.wait(timeout: .now() + 60)
                    }
                })
            }
            finished.signal()
        }
        XCTAssertEqual(stepped.wait(timeout: .now() + 60), .success)
        let insertStart = Date()
        try insert("during", into: store)
        XCTAssertLessThan(Date().timeIntervalSince(insertStart), 50, "the backup still waits")
        continueBackup.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 120), .success)
        XCTAssertNotNil(try store.item(id: "during"))
        XCTAssertEqual(try store.snapshots().count, 1)
        let snapshot = try XCTUnwrap(snapshotFiles(store).first)
        XCTAssertEqual(try count("events", file: snapshot), 100)
        try assertAllSnapshotsLack("during", store: store)
    }
}
