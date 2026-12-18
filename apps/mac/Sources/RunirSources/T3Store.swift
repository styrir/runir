import Darwin
import Foundation

/// Candidates for one session pass. A native path is evidence to compare, never a file to open.
package struct T3Store {
    package let pi: Set<Data>
    package let grokBuild: Set<String>

    // Closing a raw descriptor would release this process's SQLite locks on the same inode.
    private static let lock = NSLock()

    package static func read(below home: URL) -> T3Store? {
        OffMain.expect()
        lock.lock()
        defer { lock.unlock() }
        guard home.isFileURL, !Task.isCancelled else { return nil }
        let folder = home.path + "/.t3/userdata"
        let path = folder + "/statev2.sqlite"
        guard let before = identities(folder, path, below: home.path),
              validHeader(path, below: home.path, expected: before[0]),
              let result = try? snapshot(path),
              identities(folder, path, below: home.path) == before, !Task.isCancelled else { return nil }
        return result
    }

    private static func identities(_ folder: String, _ path: String, below home: String) -> [StoreFile.Identity]? {
        guard let directory = PathBelow.status(of: folder, below: home), directory.st_mode & S_IFMT == S_IFDIR,
              let main = PathBelow.status(of: path, below: home),
              let log = PathBelow.status(of: path + "-wal", below: home),
              let index = PathBelow.status(of: path + "-shm", below: home),
              PathBelow.status(of: path + "-journal", below: home) == nil, errno == ENOENT else { return nil }
        let files = [main, log, index]
        guard files.allSatisfy({ $0.st_mode & S_IFMT == S_IFREG && $0.st_nlink == 1 }) else { return nil }
        return (files + [directory]).map { StoreFile.Identity(device: $0.st_dev, inode: $0.st_ino) }
    }

    private static func validHeader(_ path: String, below home: String, expected: StoreFile.Identity) -> Bool {
        let fd = PathBelow.open(path, below: home, flags: O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat(), header = [UInt8](repeating: 0, count: 100)
        guard fstat(fd, &info) == 0, info.st_dev == expected.device, info.st_ino == expected.inode,
              Darwin.read(fd, &header, header.count) == header.count,
              header.starts(with: "SQLite format 3\0".utf8), header[18] == 2, header[19] == 2 else { return false }
        let size = Int(header[16]) * 256 + Int(header[17])
        let page = size == 1 ? 65536 : size
        return page >= 512 && page.nonzeroBitCount == 1 && info.st_size >= page && info.st_size % Int64(page) == 0
    }

    private static func snapshot(_ path: String) throws -> T3Store? {
        let db = try SQLiteConnection(path: path, access: .sharedLog, busyTimeoutMs: 0)
        defer { db.close() }
        return try db.stoppable({ Task.isCancelled }) {
            try db.execute("PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON; BEGIN")
            defer { try? db.execute("ROLLBACK") }
            guard try knownSchema(db) else { return nil }
            var pi = Set<Data>(), grok = Set<String>()
            // Group before rejecting conflicts. One clean duplicate cannot rescue a disputed key.
            try db.query("""
                SELECT p.driver, json_extract(p.payload_json, '$.nativeThreadRef.nativeId')
                FROM orchestration_v2_projection_provider_threads p
                JOIN orchestration_v2_projection_threads t ON t.thread_id = p.thread_id COLLATE BINARY
                LEFT JOIN orchestration_v2_projection_provider_session_bindings b
                  ON b.provider_session_id = p.provider_session_id COLLATE BINARY
                WHERE t.deleted_at IS NULL AND p.driver COLLATE BINARY IN ('pi', 'grok')
                  AND typeof(p.payload_json) = 'text' AND json_valid(p.payload_json)
                  AND json_extract(p.payload_json, '$.nativeThreadRef.driver') = p.driver COLLATE BINARY
                  AND json_extract(p.payload_json, '$.nativeThreadRef.strength') = 'strong'
                  AND json_type(p.payload_json, '$.nativeThreadRef.nativeId') = 'text'
                GROUP BY p.driver COLLATE BINARY, 2
                HAVING count(DISTINCT p.thread_id COLLATE BINARY) = 1
                   AND count(DISTINCT p.provider_instance_id COLLATE BINARY) = 1
                   AND min(typeof(p.thread_id) = 'text' AND p.thread_id <> ''
                       AND typeof(p.provider_thread_id) = 'text' AND p.provider_thread_id <> ''
                       AND typeof(p.provider_session_id) = 'text' AND p.provider_session_id <> ''
                       AND typeof(p.provider_instance_id) = 'text' AND p.provider_instance_id <> ''
                       AND (p.driver = 'pi' OR p.provider_instance_id = 'grok' COLLATE BINARY)
                       AND (b.provider_session_id IS NULL OR b.thread_id IS p.thread_id COLLATE BINARY))
                """) { row in
                guard let id = row.validText(1), !id.isEmpty, !id.utf8.contains(0) else { return }
                if row.text(0) == "pi", id.hasPrefix("/") {
                    pi.insert(Data(id.utf8))
                } else if row.text(0) == "grok", id.utf8.count <= 256, id.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) {
                    grok.insert(id)
                }
            }
            return T3Store(pi: pi, grokBuild: grok)
        }
    }

    private static func knownSchema(_ db: SQLiteConnection) throws -> Bool {
        let required: [String: Set<String>] = [
            "threads": ["thread_id", "deleted_at"],
            "provider_threads": ["provider_thread_id", "thread_id", "provider_session_id", "driver", "provider_instance_id", "payload_json"],
            "provider_session_bindings": ["provider_session_id", "thread_id"]
        ]
        for (suffix, names) in required {
            let fields = try db.query("""
                SELECT c.name FROM pragma_table_list t JOIN pragma_table_xinfo(t.name) c
                WHERE t.schema = 'main' AND t.name = ? AND t.type = 'table'
                  AND c.type = 'TEXT' COLLATE NOCASE AND c.hidden = 0
                """, [.text("orchestration_v2_projection_" + suffix)]) { $0.text(0) ?? "" }
            guard names.isSubset(of: fields) else { return false }
        }
        return true
    }
}
