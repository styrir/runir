import Darwin
import Foundation

/// What the owner asked the window to change, as the mark in the store's folder tells it. Names what to forget,
/// never anything that was recorded.
package struct OwnerChange: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        /// A correction, a capture read or an upgrade. Cut off, it happened or it did not: nothing is left to do.
        case turn
        /// Cut off, it has to be finished before anything recorded is shown.
        case forget(Forget)
    }

    package struct Forget: Equatable, Sendable {
        package enum Scope: Equatable, Sendable {
            case activity(ForgetScope)
            /// Only in a test run. Milliseconds since 1970, both ends included, as the capture store takes them.
            case captured(Captured, from: Int64, through: Int64)
        }
        package enum Captured: Equatable, Sendable { case everything, app(String), site(String) }
        package let scope: Scope
        /// Which capture folder it was asked of, if any.
        package let captureFolder: Data?

        package init(_ scope: Scope, captureFolder: Data? = nil) {
            self.scope = scope
            self.captureFolder = captureFolder
        }
    }

    package let id: UUID
    package let kind: Kind
    /// When the owner confirmed it, in milliseconds since 1970. A late finish is bounded by this.
    package let confirmedMs: Int64

    package init(_ kind: Kind, confirmedMs: Int64, id: UUID = UUID()) {
        self.id = id
        self.kind = kind
        self.confirmedMs = confirmedMs
    }

    package var forget: Forget? {
        if case .forget(let forget) = kind { forget } else { nil }
    }
}

/// The mark's bytes. A build must not guess at what it does not know, so anything unexpected is an error.
/// Whoever adds or changes a field raises `format`.
extension OwnerChange {
    private static let format = 2

    /// How far it has come. One digit, so that it can be changed in place and is never half written.
    enum Phase: Int, Codable {
        /// Confirmed and waiting. The owner can still cancel, so nobody else carries it out without asking.
        case pending
        /// Cancelling is over and the work may have begun. Whatever happens, it has to be finished.
        case started
        /// Withdrawn, or finished: nothing is left to do.
        case void
    }

    private struct Body: Codable, Equatable {
        var format: Int
        var phase: Phase
        var kind: String
        var id: UUID
        var confirmedMs: Int64
        var source, project, captured, app, site: String?
        var fromMs, untilMs, throughMs: Int64?
        var captureFolder: Data?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case format, phase, kind, id, confirmedMs, source, project, captured, app, site, fromMs, untilMs, throughMs, captureFolder
        }

        init(_ change: OwnerChange, _ phase: Phase) {
            (format, self.phase, kind, id, confirmedMs) = (OwnerChange.format, phase, "turn", change.id, change.confirmedMs)
            guard let forget = change.forget else { return }
            (kind, captureFolder) = ("forget", forget.captureFolder)
            switch forget.scope {
            case .activity(.source(let name)): source = name.rawValue
            case .activity(.project(let name)): project = name
            case .activity(.timeMs(let range)): (fromMs, untilMs) = (range.lowerBound, range.upperBound)
            case .captured(let items, let from, let through):
                (fromMs, throughMs) = (from, through)
                switch items {
                case .everything: captured = "everything"
                case .app(let name): app = name
                case .site(let name): site = name
                }
            }
        }

        var meaning: Kind? {
            if kind == "turn" { return .turn }
            guard kind == "forget" else { return nil }
            let scope: Forget.Scope
            if let source { scope = .activity(.source(SourceID(rawValue: source))) }
            else if let project { scope = .activity(.project(project)) }
            else if let fromMs, let untilMs, fromMs <= untilMs { scope = .activity(.timeMs(fromMs..<untilMs)) }
            else if let fromMs, let throughMs {
                let items: Forget.Captured
                if let app { items = .app(app) } else if let site { items = .site(site) }
                else if captured == "everything" { items = .everything } else { return nil }
                scope = .captured(items, from: fromMs, through: throughMs)
            } else { return nil }
            return .forget(Forget(scope, captureFolder: captureFolder))
        }
    }

    /// As the mark is first put down.
    var bytes: Data { get throws { try bytes(as: .pending) } }

    func bytes(as phase: Phase) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(Body(self, phase))
    }

    static func read(_ bytes: Data) throws -> (change: OwnerChange, phase: Phase) {
        let body = try JSONDecoder().decode(Body.self, from: bytes)
        let names = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] ?? [:]
        guard body.format == Self.format, let kind = body.meaning,
              Set(names.keys).isSubset(of: Body.CodingKeys.allCases.map(\.rawValue)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let change = OwnerChange(kind, confirmedMs: body.confirmedMs, id: body.id)
        // Two answers to what is to be forgotten are none.
        guard Body(change, body.phase) == body else { throw CocoaError(.fileReadCorruptFile) }
        return (change, body.phase)
    }

    /// Where the digit of the phase is. Inside a text its name would have a backslash before the second quote.
    static func placeOfPhase(in bytes: Data) -> Int? {
        bytes.range(of: Data("\"phase\":".utf8)).map { bytes.distance(from: bytes.startIndex, to: $0.upperBound) }
    }
}

/// Looks at `owner-change` in the store's folder. Putting it there and taking it away is in `StoreWindow.swift`
/// and cannot be reached from anywhere else.
final class OwnerMark: Sendable {
    static let name = "owner-change"
    static let sizeLimit = 1 << 16

    enum Look: Equatable {
        case absent
        case change(OwnerChange, OwnerChange.Phase)
        /// This build does not know its format or kind, or could not read it twice in a row. It counts as a Forget
        /// that this build cannot finish.
        case unfinishable

        var change: OwnerChange? { if case .change(let change, _) = self { change } else { nil } }

        /// Only a Forget that is not void asks for anything.
        var asksNothing: Bool {
            switch self {
            case .absent: true
            case .change(let change, let phase): change.kind == .turn || phase == .void
            case .unfinishable: false
            }
        }
    }

    let folder: Int32

    /// `path` must already be resolved.
    init(folder path: String) throws {
        OffMain.expect()
        folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw CocoaError(.fileReadUnknown) }
    }

    deinit { close(folder) }

    func look() -> Look {
        OffMain.expect()
        return (try? read()) ?? (try? read()) ?? .unfinishable
    }

    /// For the window, which offers the owner to discard what is unfinishable. One that cannot be read at all, for
    /// want of a file descriptor or a permission, may be readable in a moment. One that says something this
    /// build does not know will not change.
    func lookAgain(for patience: Duration = .seconds(1)) -> Look {
        let deadline = ContinuousClock.now + patience
        while true {
            let found = look()
            guard found == .unfinishable, .now < deadline else { return found }
            do { return try read() }
            catch where error is DecodingError || (error as? CocoaError)?.code == .fileReadCorruptFile { return found }
            catch { usleep(20_000) }
        }
    }

    /// Nil if there is nothing under the mark's name.
    func status() throws -> stat? {
        var info = stat()
        if fstatat(folder, Self.name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
        return nil
    }

    private func read() throws -> Look {
        guard let file = try file(O_RDONLY) else { return .absent }
        let (change, phase) = try OwnerChange.read(file.read(upToCount: Self.sizeLimit) ?? Data())
        return .change(change, phase)
    }

    /// Waits while a turn is next in line for the gate. Such a turn has the kernel's lock on its mark, until it has
    /// the gate or is gone. Without this a writer that takes step after step keeps it out for as long as it likes:
    /// letting go of a lock does not hand it to whoever waits. A mark that cannot be opened holds nobody up.
    func letTurnPass(blocking: Bool) throws {
        OffMain.expect()
        guard let file = try? file(O_RDONLY) else { return }
        var flags = LOCK_SH | LOCK_NB
        while flock(file.fileDescriptor, flags) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { return }
            guard blocking, pthread_main_np() == 0 else { throw ActivityStoreError.storeBusy }
            flags = LOCK_SH
        }
    }

    /// Nil if there is none.
    func file(_ access: Int32) throws -> FileHandle? {
        // Before opening it: closing a second name of SQLite's file would drop SQLite's locks.
        guard let info = try status() else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_size <= Self.sizeLimit else { throw CocoaError(.fileReadCorruptFile) }
        let file = openat(folder, Self.name, access | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }
}
