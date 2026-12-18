import CPageLayout
import CryptoKit
import CSQLite
import Foundation

/// Sets every byte of a store that holds nothing to zero.
///
/// SQLite leaves copies of rows in the unused parts of pages whenever it rearranges one, whatever `secure_delete`
/// says. This goes through the file page by page, in ordinary write transactions, through SQLite's raw-page
/// table. So a turn is stored whole or not at all, and no other connection sees half of one.
///
/// SQLite would not notice if this cleared something that is in use, so it never guesses:
/// - A free page is recognised by the free list alone, read in the same transaction. What such a page looks like
///   says nothing: it can still look like a page of a table, with pointers to pages that now hold other rows.
/// - A page of a table or index is touched only if its accounting is exact to the byte.
/// - The end of a long row's last page is touched only if SQLite itself says that this row is on the page it was
///   found on, and if SQLite still reads the same row afterwards.
/// - Each changed page is compared with what it was before it is written.
/// What fails a check is left as it is and counted.
///
/// **Why nothing old can be left behind the pass.** The pass goes over the free list, then through all pages upward,
/// then over the free list again, while others write. A page behind it was clean when it was passed. Old text can get onto
/// it only by a write: SQLite hands out a free page with its content, moves a row with a long end to another page,
/// or numbers pages anew when it balances a tree. Every write is in the log. So each turn begins by asking
/// `ChangeWatch` which pages were written since the last one, and looks again at those behind the pass, and at the ends
/// of the long rows on them. After each turn, then, every page behind the pass is clean, whoever writes and with
/// whatever settings. It ends in a turn after which that is every page. From then on there is no old text in the store
/// that any write could bring anywhere.
///
/// That holds for one run. What was written before a run began is not known, so each one starts at the beginning.
final class PageClearing {
    /// Why a store cannot be cleared at all. Nothing in it has been touched.
    struct Refusal: Error, CustomStringConvertible { let description: String }
    /// A row did not read back as it was. The turn was rolled back; nothing of it is in the store.
    struct Mismatch: Error, CustomStringConvertible { let description = "Clearing stopped: a row would have changed" }

    /// How far it is. `unclear` counts pages that failed a check.
    struct Progress: Equatable, Sendable {
        enum Stage: Sendable { case freeListFirst, pages, freeList }
        var stage = Stage.freeListFirst
        /// The next page to look at, in a pass over the free list the next free one.
        var page: UInt32 = 1
        var unclear = 0
        var isDone = false
    }

    let connection: StoreConnection
    var turnLength: TimeInterval = 0.035
    private let pageSize: UInt32
    private var lists: [RowList] = []
    /// For tests: pages looked at, pages changed.
    private(set) var pagesRead = 0, pagesChanged = 0

    private var cleared: [UInt8]
    private var entries: [page_long_entry]

    /// The connection must be used for nothing else.
    init(_ connection: StoreConnection) throws {
        self.connection = connection
        pageSize = UInt32(try connection.int("PRAGMA page_size"))
        cleared = [UInt8](repeating: 0, count: Int(pageSize))
        entries = [page_long_entry](repeating: page_long_entry(), count: Int(pageSize) / 4)
        guard try connection.text("PRAGMA journal_mode")?.lowercased() == "wal" else { throw Refusal(description: "it has no write-ahead log") }
    }

    /// What one turn has seen and is going to write.
    private struct Work {
        let header: [UInt8], pages: UInt32, free: FreePages
        var changes: [UInt32: Change] = [:], tails: [Tail] = []
        mutating func add(_ change: Change, to page: UInt32) throws {
            // Two reasons to write the same page mean that two things claim it.
            guard changes.updateValue(change, forKey: page) == nil else { throw Mismatch() }
        }
    }

    /// Looks at the next pages for about `turnLength` seconds. Must run inside a write transaction. Changes about `limit`
    /// pages at most.
    private func advance(_ progress: Progress, limit: Int = 1_000) throws -> Progress {
        let end = Date().addingTimeInterval(turnLength)
        let header = try page(1), pages = try check(header)
        var work = Work(header: header, pages: pages, free: try freePages(header, pages))
        if lists.isEmpty { lists = try RowList.all(in: connection) }
        var next = progress, seen = 0
        /// Every turn looks at a few pages, however short it is.
        func hasRoom() -> Bool {
            seen += 1
            return work.changes.count + work.tails.count < limit && (seen % 16 != 0 || Date() < end)
        }

        // First what others wrote behind the pass, so that all of that is clean again when the turn ends. In the last
        // stage it decides whether there is another turn.
        for number in behind.sorted() {
            if number <= pages { try look(at: number, &work) }
            behind.remove(number)
        }
        switch next.stage {
        case .freeListFirst, .freeList:
            let numbers = work.free.numbers(from: next.page)
            for number in numbers {
                guard hasRoom() else { break }
                next.page = number + 1
                if let change = try clearFree(number, work.free), work.changes[number] == nil { try work.add(change, to: number) }
            }
            if numbers.last.map({ next.page > $0 }) ?? true {
                if next.stage == .freeList { next.isDone = true } else { (next.stage, next.page) = (.pages, 1) }
            }
        case .pages:
            while next.page <= pages, hasRoom() {
                try look(at: next.page, &work)
                next.page += 1
            }
            if next.page > pages { (next.stage, next.page) = (.freeList, 1) }
        }

        // Ask SQLite about the long rows before anything is written, and again after.
        var found: [(Tail, RowList.Match)] = []
        for tail in work.tails {
            guard let match = try tail.row.find(in: lists, connection) else { unclearPages.insert(tail.row.page); continue }
            try work.add(tail.change, to: tail.page)
            found.append((tail, match))
        }
        for (number, change) in work.changes.sorted(by: { $0.key < $1.key }) {
            guard change.isOnlyClearing(number, pageSize) else { throw Mismatch() }
            guard try connection.run("UPDATE sqlite_dbpage SET data=? WHERE pgno=?", [change.after, Int64(number)]) == 1 else { throw Mismatch() }
        }
        for (tail, match) in found {
            guard try tail.row.find(in: [match.list], connection) == match else { throw Mismatch() }
        }
        pagesChanged += work.changes.count
        next.unclear = unclearPages.count
        return next
    }

    /// Plans what one page needs, whatever it is now.
    private func look(at number: UInt32, _ work: inout Work) throws {
        pagesRead += 1
        unclearPages.remove(number)
        guard number != lockPage else { return }
        if work.free.contains(number) {
            if let change = try clearFree(number, work.free) { try work.add(change, to: number) }
            return
        }
        let bytes = number == 1 ? work.header : try page(number)
        switch bytes[number == 1 ? 100 : 0] {
        // Part of a long row. It is reached from that row, and a page is written when a row on it is.
        // A pointer to the next page cannot begin with 2 or more: `check` refuses a store that large.
        case 0, 1: return
        case 2, 5, 10, 13:
            var usage = page_usage()
            let count = page_clear(bytes, number, pageSize, &cleared, &entries, &usage)
            guard count >= 0 else { unclearPages.insert(number); return }
            if usage.stale > 0 { try work.add(Change(before: bytes, after: cleared, kind: .tree), to: number) }
            for entry in entries[0..<Int(count)] {
                switch try tail(of: entry, on: number, bytes, work.free, work.pages) {
                case .clean: break
                case .unclear: unclearPages.insert(number)
                case .stale(let tail): work.tails.append(tail)
                }
            }
        default: unclearPages.insert(number)
        }
    }

    /// Goes through the whole store in short turns. `save` runs inside each turn, and `between` after it, when others can
    /// write. `isAlone`: nobody else has the file. Otherwise `between` must not empty the log; this takes care of it.
    func run(patience: TimeInterval = 10, isAlone: Bool = false, save: (Progress) throws -> Void = { _ in },
             between: () throws -> Void = {}) throws -> Progress {
        var progress = Progress()
        (behind, unclearPages) = ([], [])
        let watch = isAlone ? nil : try ChangeWatch(URL(fileURLWithPath: connection.path))
        while !progress.isDone {
            progress = try connection.turn(patience: patience) {
                noteChanges(try watch?.changes() ?? [], progress)
                let next = try advance(progress)
                try save(next)
                try watch?.turnEnds()
                return next
            }
            try between()
            if let watch, connection.logSize > StoreUpkeep.logLimit { try shortenLog(watch, progress, patience) }
        }
        return progress
    }

    /// The log starts again only for a writer that finds all of it copied into the store when its turn begins. So this
    /// is a turn that only copies. If a reader prevents that, it goes on past the limit up to the cap, and then waits.
    private func shortenLog(_ watch: ChangeWatch, _ progress: Progress, _ patience: TimeInterval) throws {
        let end = Date().addingTimeInterval(patience)
        while true {
            let isCopied = try connection.turn(patience: patience) {
                noteChanges(try watch.changes(), progress)
                let isCopied = try watch.letLogStartAgain()
                try watch.turnEnds()
                return isCopied
            }
            if isCopied || connection.logSize <= StoreUpkeep.logCap { return }
            guard Date() < end else { throw MinniError.database(StoreUpkeep.textNotCleared) }
            usleep(20_000)
        }
    }

    /// Pages behind the pass that were written since they were looked at.
    private var behind: Set<UInt32> = []
    private var unclearPages: Set<UInt32> = []

    private func noteChanges(_ pages: [UInt32], _ progress: Progress) {
        switch progress.stage {
        case .freeListFirst: break
        case .pages: for page in pages where page < progress.page { behind.insert(page) }
        case .freeList: behind.formUnion(pages)
        }
    }

    // MARK: Pages

    private struct Change {
        enum Kind { case tree, holding(UInt32) }
        let before: [UInt8], after: [UInt8], kind: Kind

        func isOnlyClearing(_ number: UInt32, _ size: UInt32) -> Bool {
            guard before.count == Int(size), after.count == Int(size) else { return false }
            return switch kind {
            case .tree: page_is_only_cleared(before, after, number, size) == 1
            case .holding(let used): page_is_only_cut(before, after, used, size) == 1
            }
        }
    }

    /// The page that SQLite keeps for its locks, in stores past 1 GiB. It has no content.
    private var lockPage: UInt32 { 0x4000_0000 / pageSize + 1 }

    private func page(_ number: UInt32) throws -> [UInt8] {
        var bytes: [UInt8] = []
        try connection.rows("SELECT data FROM sqlite_dbpage WHERE pgno=?", [Int64(number)]) { row in
            guard let start = sqlite3_column_blob(row, 0) else { return }
            bytes = Array(UnsafeRawBufferPointer(start: start, count: Int(sqlite3_column_bytes(row, 0))))
        }
        guard bytes.count == Int(pageSize) else { throw Refusal(description: "one of its pages could not be read") }
        return bytes
    }

    private static func big4(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }

    /// Refuses a store that is laid out in a way this does not know. Returns the number of pages.
    private func check(_ header: [UInt8]) throws -> UInt32 {
        func big4(_ at: Int) -> UInt32 { Self.big4(header, at) }
        let size = UInt32(header[16]) << 8 | UInt32(header[17])
        guard header.starts(with: Array("SQLite format 3\0".utf8)), (size == 1 ? 65_536 : size) == pageSize, pageSize >= 512,
              header[21] == 64, header[22] == 32, header[23] == 32, (1...4).contains(big4(44)),
              header[72..<92].allSatisfy({ $0 == 0 }) else { throw Refusal(description: "its header is not one this version knows") }
        guard header[18] == 2, header[19] == 2 else { throw Refusal(description: "it has no write-ahead log") }
        guard header[20] == 0 else { throw Refusal(description: "its pages have reserved space") }
        guard big4(52) == 0, big4(64) == 0 else { throw Refusal(description: "it is set to shrink by itself") }
        let pages = UInt32(clamping: try connection.int("PRAGMA page_count"))
        // From here on a page that continues a long row could begin like a page of a table.
        guard pages < 0x0200_0000 else { throw Refusal(description: "it is larger than 128 GB") }
        return pages
    }

    // MARK: Free pages

    private struct FreePages {
        var map: [UInt64]
        /// The pages of the list itself, and how many pages each names.
        var trunks: [UInt32: Int] = [:]

        func contains(_ number: UInt32) -> Bool { map[Int(number / 64)] & (1 << UInt64(number % 64)) != 0 }
        func numbers(from start: UInt32) -> [UInt32] {
            var result: [UInt32] = []
            for index in Int(start / 64)..<max(map.count, Int(start / 64)) {
                var word = map[index]
                while word != 0 {
                    let number = UInt32(index * 64 + word.trailingZeroBitCount)
                    if number >= start { result.append(number) }
                    word &= word - 1
                }
            }
            return result
        }
    }

    private func freePages(_ header: [UInt8], _ pages: UInt32) throws -> FreePages {
        var free = FreePages(map: [UInt64](repeating: 0, count: Int(pages) / 64 + 1))
        var trunk = Self.big4(header, 32), count = 0
        while trunk != 0 {
            guard trunk >= 2, trunk <= pages, free.trunks[trunk] == nil else { throw Refusal(description: "its list of free pages is damaged") }
            let bytes = try page(trunk), listed = page_add_free(bytes, trunk, pageSize, &free.map, pages, lockPage)
            guard listed >= 0 else { throw Refusal(description: "its list of free pages is damaged") }
            free.trunks[trunk] = Int(listed)
            count += Int(listed) + 1
            trunk = Self.big4(bytes, 0)
        }
        guard count == Int(Self.big4(header, 36)) else { throw Refusal(description: "its list of free pages is damaged") }
        return free
    }

    /// nil if there is nothing to clear.
    private func clearFree(_ number: UInt32, _ free: FreePages) throws -> Change? {
        let used = free.trunks[number].map { UInt32(8 + 4 * $0) } ?? 0
        let bytes = try page(number)
        return cut(bytes, to: used)
    }

    private func cut(_ bytes: [UInt8], to used: UInt32) -> Change? {
        guard page_is_zero(bytes, used, pageSize) == 0 else { return nil }
        return Change(before: bytes, after: Array(bytes[..<Int(used)]) + [UInt8](repeating: 0, count: Int(pageSize - used)), kind: .holding(used))
    }

    // MARK: The ends of long rows

    private struct Tail { let page: UInt32, change: Change, row: LongRow }
    private enum TailState { case clean, unclear, stale(Tail) }

    /// Follows a long row to its last page. Only reads.
    private func tail(of entry: page_long_entry, on number: UInt32, _ bytes: [UInt8], _ free: FreePages, _ pages: UInt32) throws -> TailState {
        let room = UInt64(pageSize) - 4
        var left = entry.length - UInt64(entry.local), next = entry.next
        var seen: Set<UInt32> = [], chain: [UInt32] = []
        while true {
            guard next >= 2, next <= pages, next != lockPage, next != number, !free.contains(next), seen.insert(next).inserted else { return .unclear }
            chain.append(next)
            let bytes = try page(next), following = Self.big4(bytes, 0)
            guard left <= room else { left -= room; next = following; continue }
            // The row ends here, so the chain must too.
            guard following == 0 else { return .unclear }
            guard let change = cut(bytes, to: UInt32(4 + left)) else { return .clean }
            return .stale(Tail(page: next, change: change, row: LongRow(entry: entry, page: number, pageSize: pageSize, content: try content(entry, bytes: try page(number), chain))))
        }
    }

    /// The whole of an index entry, to look it up by. A row of a table is looked up by its number.
    private func content(_ entry: page_long_entry, bytes: [UInt8], _ chain: [UInt32]) throws -> [UInt8] {
        guard entry.is_table == 0 else { return [] }
        var content = Array(bytes[Int(entry.offset)..<Int(entry.offset + entry.local)])
        for number in chain { content += try page(number)[4...].prefix(Int(entry.length) - content.count) }
        return content
    }
}

/// A row or index entry that was found on a page, to be looked up with ordinary SQL.
private struct LongRow {
    let entry: page_long_entry, page: UInt32, pageSize: UInt32, content: [UInt8]

    /// Where SQLite must say the row is: nothing but a page in use for this row gives the same answer.
    private var place: Int64 { Int64(page - 1) * Int64(pageSize) + Int64(entry.offset) }

    func find(in lists: [RowList], _ connection: StoreConnection) throws -> RowList.Match? {
        let values: [Any?]
        if entry.is_table != 0 { values = [entry.rowid] }
        else {
            guard let key = RecordValues.read(content) else { return nil }
            values = key
        }
        for list in lists where list.isTable == (entry.is_table != 0) && list.columns == (list.isTable ? 1 : values.count) {
            var match: RowList.Match?
            try connection.rows(list.sql, Array(values.prefix(list.keys))) { row in
                guard sqlite3_column_int64(row, 0) == place, sqlite3_column_type(row, 0) == SQLITE_INTEGER else { return }
                var digest = SHA256()
                for column in 1..<sqlite3_column_count(row) {
                    let type = sqlite3_column_type(row, column)
                    digest.update(data: withUnsafeBytes(of: type) { Data($0) })
                    let start = sqlite3_column_blob(row, column), count = Int(sqlite3_column_bytes(row, column))
                    digest.update(data: withUnsafeBytes(of: count) { Data($0) })
                    if let start { digest.update(bufferPointer: UnsafeRawBufferPointer(start: start, count: count)) }
                }
                match = RowList.Match(list: list, digest: Data(digest.finalize()))
            }
            if let match { return match }
        }
        return nil
    }
}

/// A table or an index, with the statement that finds one of its entries and says where it is in the file.
private struct RowList: Equatable {
    struct Match: Equatable { let list: RowList, digest: Data }
    let isTable: Bool
    let sql: String
    /// How many values an entry has, and how many of the first ones find it.
    let columns: Int, keys: Int

    static func all(in connection: StoreConnection) throws -> [RowList] {
        func quoted(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        func names(_ sql: String, _ value: String) throws -> [String] {
            var result: [String] = []
            try connection.rows(sql, [value]) { row in if let text = sqlite3_column_text(row, 0) { result.append(String(cString: text)) } }
            return result
        }
        var tables: [(String, Bool)] = [], lists: [RowList] = []
        try connection.rows("SELECT name,wr FROM pragma_table_list WHERE schema='main' AND type IN ('table','shadow')") { row in
            if let name = sqlite3_column_text(row, 0) { tables.append((String(cString: name), sqlite3_column_int(row, 1) != 0)) }
        }
        for (table, hasNoRowid) in tables {
            let columns = try names("SELECT name FROM pragma_table_info(?) ORDER BY cid", table)
            guard let last = columns.last else { continue }
            if hasNoRowid {
                // Kept as an index whose entries are whole rows, the key first.
                let keys = try names("SELECT name FROM pragma_table_info(?) WHERE pk>0 ORDER BY pk", table)
                lists.append(RowList(isTable: false, sql: "SELECT sqlite_offset(\(quoted(last))),* FROM \(quoted(table)) WHERE "
                    + keys.map { "\(quoted($0)) IS ?" }.joined(separator: " AND "), columns: columns.count, keys: keys.count))
            } else {
                lists.append(RowList(isTable: true, sql: "SELECT sqlite_offset(\(quoted(last))),* FROM \(quoted(table)) WHERE rowid=?", columns: 1, keys: 1))
            }
            for index in try names("SELECT name FROM pragma_index_list(?)", table) where !hasNoRowid {
                let columns = try names("SELECT name FROM pragma_index_info(?) ORDER BY seqno", index)
                guard let first = columns.first else { continue }
                // Only the index's own columns, so that SQLite reads the index and not the table.
                lists.append(RowList(isTable: false, sql: "SELECT sqlite_offset(\(quoted(first))),\(columns.map(quoted).joined(separator: ",")),rowid FROM \(quoted(table)) INDEXED BY \(quoted(index)) WHERE "
                    + columns.map { "\(quoted($0)) IS ?" }.joined(separator: " AND ") + " AND rowid=?", columns: columns.count + 1, keys: columns.count + 1))
            }
        }
        return lists
    }
}

/// Reads SQLite's record format.
private enum RecordValues {
    static func read(_ bytes: [UInt8]) -> [Any?]? {
        var at = 0
        func varint() -> Int64? {
            var value: Int64 = 0
            for index in 0..<9 {
                guard at < bytes.count else { return nil }
                let byte = bytes[at]; at += 1
                if index == 8 { return value << 8 | Int64(byte) }
                value = value << 7 | Int64(byte & 0x7f)
                if byte & 0x80 == 0 { return value }
            }
            return nil
        }
        guard let header = varint(), header > 0, header <= bytes.count else { return nil }
        var types: [Int64] = []
        while at < header { guard let type = varint() else { return nil }; types.append(type) }
        guard at == header else { return nil }
        var values: [Any?] = []
        for type in types {
            let length: Int
            switch type {
            case 0, 8, 9: length = 0
            case 1...4: length = Int(type)
            case 5: length = 6
            case 6, 7: length = 8
            case 12...Int64(Int32.max): length = Int(type - 12) / 2
            default: return nil
            }
            guard length <= bytes.count - at else { return nil }
            let part = bytes[at..<at + length]
            at += length
            switch type {
            case 0: values.append(nil)
            case 8: values.append(Int64(0))
            case 9: values.append(Int64(1))
            case 1...6:
                var number: Int64 = part.first.map { $0 & 0x80 != 0 ? -1 : 0 } ?? 0
                for byte in part { number = number << 8 | Int64(byte) }
                values.append(number)
            case 7: values.append(Double(bitPattern: part.reduce(0) { $0 << 8 | UInt64($1) }))
            case _ where type % 2 == 0: values.append(Array(part))
            default:
                guard let text = String(bytes: part, encoding: .utf8) else { return nil }
                values.append(text)
            }
        }
        return at == bytes.count ? values : nil
    }
}
