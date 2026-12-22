import Darwin
import Foundation
import RunirSources
import CSQLite

/// A store's files as they are at one moment, read without the store's help.
///
/// The files are cloned first. Opening and closing the originals would drop the
/// locks SQLite holds on them for this process, and closing the store instead
/// would tidy away the log that is to be looked at.
final class StoreFiles {
    struct Table {
        let name: String
        let columns: [String]
        /// As text; blobs in hex, and nil for NULL.
        let rows: [[String?]]
        /// The bytes of every value in a column, one after the other.
        let bytes: [Data]
    }

    private let folder: URL
    /// What is in the store's folder, side files included.
    let files: [(name: String, bytes: Data)]

    init(of store: ActivityStore) throws {
        let original = store.file.deletingLastPathComponent()
        folder = original.deletingLastPathComponent().appendingPathComponent("copy-\(UUID().uuidString)", isDirectory: true)
        guard clonefile(original.path, folder.path, 0) == 0 else { throw CocoaError(.fileReadUnknown) }
        files = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted().compactMap { [folder] name in
            let file = folder.appendingPathComponent(name)
            guard try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else { return (name, Data()) }
            return (name, try Data(contentsOf: file))
        }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Where any of these paths, or the name of the file or folder at its end,
    /// turns up: `table.column` and files.
    func places(ofAny paths: [String]) throws -> [String] {
        let names = Set(paths.flatMap { path in
            let parts = path.split(separator: "/").map(String.init)
            return [path, parts.last!.split(separator: ".").first.map(String.init) ?? ""] + parts.dropLast()
        })
        // Short ones turn up by themselves.
        let needles = names.filter { $0.utf8.count >= 8 }.map { Needle(bytes: Data($0.lowercased().utf8), ignoresCase: true) }
        let columns = try tables().flatMap { table in zip(table.columns, table.bytes).map { ("\(table.name).\($0)", $1) } }
        return (columns + files.map { ("file \($0.name)", $0.bytes) }).compactMap { place, bytes in
            let haystack = Haystack(bytes)
            return needles.contains(where: haystack.contains) ? place : nil
        }
    }

    /// All tables the database itself lists, with everything in them.
    func tables() throws -> [Table] {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(folder.appendingPathComponent("activity.sqlite").path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let names = try Self.read("SELECT name FROM sqlite_master WHERE type='table' UNION ALL SELECT 'sqlite_master' ORDER BY 1", database, name: "")
        return try names.rows.compactMap { $0[0] }.map {
            try Self.read("SELECT * FROM \"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"", database, name: $0)
        }
    }

    private static func read(_ sql: String, _ database: OpaquePointer?, name: String) throws -> Table {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        let count = sqlite3_column_count(statement)
        var rows: [[String?]] = [], bytes = [Data](repeating: Data(), count: Int(count))
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw CocoaError(.fileReadCorruptFile) }
            rows.append((0..<count).map { column in
                let type = sqlite3_column_type(statement, column)
                guard type != SQLITE_NULL else { return nil }
                let start = sqlite3_column_blob(statement, column)
                let value = start.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column))) } ?? Data()
                bytes[Int(column)] += value + [0]
                return type == SQLITE_BLOB ? value.map { String(format: "%02x", $0) }.joined() : String(decoding: value, as: UTF8.self)
            })
        }
        let columns = (0..<count).map { String(cString: sqlite3_column_name(statement, $0)) }
        return Table(name: name, columns: columns, rows: rows, bytes: bytes)
    }
}

/// Looks for markers in everything a store keeps.
struct MarkerScan {
    /// Where each marker turned up: `search`, `record text`, `records.text`,
    /// `file activity.sqlite-wal`, `name of a file`. Never what it stands for.
    private(set) var places: [MarkerName: [String]] = [:]

    init(_ store: ActivityStore, for names: [MarkerName], _ markers: Markers) throws {
        guard !names.isEmpty else { return }
        let files = try StoreFiles(of: store)
        var haystacks: [(place: String, bytes: Haystack)] = []
        var fields: [String: Data] = [:]
        for record in try store.records() {
            for (name, value) in record.fields { fields["record \(name)", default: Data()] += Data(value.utf8) + [0] }
        }
        haystacks += fields.sorted { $0.key < $1.key }.map { ($0.key, Haystack($0.value)) }
        for table in try files.tables() {
            for (column, bytes) in zip(table.columns, table.bytes) { haystacks.append(("\(table.name).\(column)", Haystack(bytes))) }
        }
        for file in files.files {
            haystacks.append(("file \(file.name)", Haystack(file.bytes)))
            haystacks.append(("name of a file", Haystack(Data(file.name.utf8))))
        }
        for name in names {
            let value = markers.value(name), needles = Needle.all(for: value)
            var found = try store.search(value, limit: 1).isEmpty ? [] : ["search"]
            for (place, bytes) in haystacks where !found.contains(place) && needles.contains(where: bytes.contains) { found.append(place) }
            if !found.isEmpty { places[name] = found }
        }
    }
}

/// Bytes to look in, also with all letters made small.
struct Haystack {
    private let exact: Data
    private let small: Data
    init(_ bytes: Data) {
        exact = bytes
        // Eight bytes at a time: tests are built without optimisation, and every
        // scan goes over all of a store. Only markers have to come out right, so
        // a few signs next to the letters may change too.
        var small = bytes
        small.withUnsafeMutableBytes { bytes in
            var index = 0
            while index + 8 <= bytes.count {
                let word = bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self)
                // Bytes from 0x40 to 0x5F get the bit that makes a letter small.
                let isLetter = (word >> 6) & ~(word >> 5) & ~(word >> 7) & 0x0101_0101_0101_0101
                bytes.storeBytes(of: word | isLetter << 5, toByteOffset: index, as: UInt64.self)
                index += 8
            }
            while index < bytes.count {
                if (0x40...0x5F).contains(bytes[index]) { bytes[index] |= 0x20 }
                index += 1
            }
        }
        self.small = small
    }
    func contains(_ needle: Needle) -> Bool {
        (needle.ignoresCase ? small : exact).withUnsafeBytes { bytes in
            needle.bytes.withUnsafeBytes { memmem(bytes.baseAddress, bytes.count, $0.baseAddress, $0.count) != nil }
        }
    }
}

/// One way half a marker may be written.
struct Needle {
    let bytes: Data
    let ignoresCase: Bool

    /// As it is, in UTF-16 either way round, in hex, backwards, and in base64
    /// wherever it starts in the encoded text. Hashes are not tried: twin runs
    /// find those without knowing how they were made.
    static func all(for value: String) -> [Needle] {
        Markers.halves(value).flatMap { half in
            let plain = Array(half.utf8)
            let hex = plain.map { String(format: "%02x", $0) }.joined()
            let loose = [plain, Array(plain.flatMap { [$0, 0] }.dropLast()), Array(plain.reversed()), Array(hex.utf8)]
            // Leading bytes shift the text; digits that also hold a neighbour's bits are left out.
            let base64 = (0..<3).map { shift in
                let text = Data([UInt8](repeating: 0, count: shift) + plain).base64EncodedString()
                return Array(text.utf8)[((shift * 8 + 5) / 6)..<((shift + plain.count) * 8 / 6)]
            }
            return loose.map { Needle(bytes: Data($0), ignoresCase: true) } + base64.map { Needle(bytes: Data($0), ignoresCase: false) }
        }
    }
}
