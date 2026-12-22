import Foundation
import MinniCore

enum ConnectionsError: LocalizedError, Equatable {
    case unreadableRegistry
    case unreadableAccessLog
    case finishingForget

    var errorDescription: String? {
        switch self {
        case .unreadableRegistry: "The reader list could not be read."
        case .finishingForget: CaptureReadError.finishingForget.description
        case .unreadableAccessLog: "The access history could not be read."
        }
    }
}

/// The only place the Connections screen touches the capture agent's data.
///
/// Everything goes through the core library's read-only calls: `ConsumerRegistry(readOnly:)` for the
/// registry and `EventStore.reading` for the access log. They create nothing and write nothing in the
/// data directory, SQLite's shared-memory file included, in any state the agent can leave it in. That
/// holds only if every reader in the process uses them, so nothing in the companion opens the capture
/// database itself (a test checks). A reader's token hash is decoded as part of `Consumer` and dropped
/// at once; it is never copied into a row.
struct ConnectionsSource: Sendable {
    let directory: URL

    init(directory: URL = DataDirectory.url()) { self.directory = directory }

    /// Registered readers by name. No registry file means no readers.
    func readers(now: Date = Date(), format: ConnectionsFormat = ConnectionsFormat()) throws -> [ReaderRow] {
        // Read through the core library's read-only registry: it creates nothing, and no file means no readers.
        let consumers: [Consumer]
        do { consumers = try ConsumerRegistry(readOnly: directory).list() }
        catch { throw ConnectionsError.unreadableRegistry }
        return consumers.map { Self.row($0, now: now, format: format) }
            .sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    static func row(_ consumer: Consumer, now: Date, format: ConnectionsFormat) -> ReaderRow {
        let reviewBy = (try? Clock.parse(consumer.reviewBy)).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        let approved = (try? Clock.parse(consumer.approvedAt)).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        return ReaderRow(
            id: consumer.id,
            name: "\(ConnectionsFormat.displayName(consumer.client)) + \(ConnectionsFormat.displayName(consumer.provider))",
            runsOn: consumer.local ? "On this Mac" : "Cloud",
            access: accessLevel(consumer),
            termsNote: consumer.termsNote.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n")),
            approved: approved.map(format.date),
            reviewBy: reviewBy.map(format.dateAndTime),
            state: ReviewState.evaluate(reviewBy: reviewBy, now: now)
        )
    }

    static func accessLevel(_ consumer: Consumer) -> String {
        consumer.canReadRaw ? "Summaries + raw events" : "Summaries only"
    }

    /// Where one page of reads ends: the log id of its oldest read. The next page is everything older.
    /// Ids only grow, so a later read always has a higher id.
    struct ReadCursor: Equatable, Sendable {
        let id: Int64
    }

    struct ReadsPage: Equatable, Sendable {
        let rows: [AccessRow]
        /// True when older reads exist beyond this page.
        let hasMore: Bool
        var next: ReadCursor? {
            guard hasMore, let last = rows.last else { return nil }
            return ReadCursor(id: last.id)
        }
    }

    /// The newest reads first, optionally for one reader. No store, or one that has no access log
    /// yet, means no reads.
    func reads(readers: [ReaderRow], readerID: String? = nil, limit: Int = 500) throws -> [AccessRow] {
        try readsPage(readers: readers, readerID: readerID, limit: limit).rows
    }

    /// One page of reads, newest first, older than `before` when given. `labels` names readers by id
    /// (see `ReaderLabels`); without it a reader is named by its registry name, or "Removed reader".
    func readsPage(readers: [ReaderRow], labels: [String: String]? = nil, readerID: String? = nil,
                   limit: Int = 500, before: ReadCursor? = nil, registryReadable: Bool = true) throws -> ReadsPage {
        let byID = Dictionary(readers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let size = max(1, min(limit, 999))
        // One more than a page, to learn whether another page exists.
        let records: [AccessRecord] = try withStore(missing: []) { store in
            try store.recentAccessRecords(limit: size + 1, consumerID: readerID, before: before?.id)
        }
        let rows = records.prefix(size).map { record in
            let reader = byID[record.consumerID]
            return AccessRow(
                id: record.id,
                time: Self.date(milliseconds: record.time),
                readerID: record.consumerID,
                readerName: labels?[record.consumerID] ?? reader?.name ?? "Removed reader",
                readerAccess: reader?.access,
                readerUnknown: !registryReadable,
                tool: record.tool,
                rangeStart: record.start.map(Self.date(milliseconds:)),
                rangeEnd: record.end.map(Self.date(milliseconds:)),
                itemCount: record.resultCount,
                withheldCount: record.withheldCount
            )
        }
        return ReadsPage(rows: Array(rows), hasMore: records.count > size)
    }

    /// Every reader id that appears in the access log, so a reader that has been removed but still
    /// has reads can be offered in the filter.
    func loggedReaderIDs() throws -> [String] {
        try withStore(missing: []) { store in try store.accessReaders().map(\.consumerID) }
    }

    /// Runs `work` on the capture store through the core library's read-only open, which writes
    /// nothing in the store's files or beside them. No store, or a store from an agent that has not
    /// logged a read yet, gives `missing`. `work` may run more than once.
    private func withStore<T>(missing: T, _ work: (EventStore) throws -> T) throws -> T {
        do {
            return try EventStore.reading(directory: directory, work)
        } catch CaptureReadError.finishingForget {
            throw ConnectionsError.finishingForget
        } catch CaptureReadError.storeMissing {
            return missing
        } catch let error as MinniError {
            // The read-only open runs no schema statement, so a store from an agent that has not
            // created the access log yet answers that the table is not there.
            if case .database(let detail) = error, detail.lowercased().contains("no such table") { return missing }
            throw ConnectionsError.unreadableAccessLog
        } catch {
            throw ConnectionsError.unreadableAccessLog
        }
    }

    private static func date(milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

}
