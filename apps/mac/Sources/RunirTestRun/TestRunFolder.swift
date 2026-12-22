import Foundation

/// The folder a test run lives in. Everything the companion reads and writes in a test run is below it:
/// the activity store, a capture agent's folder with invented data, the session folders the companion
/// reads, and the unsaved-changes preferences.
///
/// A folder is accepted only if it was made by `runir-test-data` (it holds `test-run.json`) and it does
/// not touch the real activity store or the real capture agent's folder, in any way: it is not one of
/// them, does not hold one, and is not inside one. That is decided on the folder after links are
/// followed, and again on what the folders are on disk, so a link, another spelling of the path, or the
/// other case of its letters does not get past it.
public struct TestRunFolder: Sendable, Equatable {
    public static let markerName = "test-run.json"

    public let root: URL

    public var activity: URL { root.appendingPathComponent("Activity", isDirectory: true) }
    /// An invented capture agent folder: its settings, its readers and its events.
    public var capture: URL { root.appendingPathComponent("Capture", isDirectory: true) }
    public var sessions: URL { root.appendingPathComponent("Sessions", isDirectory: true) }
    public var claudeSessions: URL { sessions.appendingPathComponent("claude", isDirectory: true) }
    public var codexSessions: URL { sessions.appendingPathComponent("codex", isDirectory: true) }
    public var piSessions: URL { sessions.appendingPathComponent("pi", isDirectory: true) }
    public var grokSessions: URL { sessions.appendingPathComponent("grok", isDirectory: true) }
    /// Where T3 Code keeps its data below a home folder, which in a test run is the root.
    var t3Data: URL { root.appendingPathComponent(".t3/userdata", isDirectory: true) }
    var t3Store: URL { t3Data.appendingPathComponent("statev2.sqlite") }
    public var preferences: URL { root.appendingPathComponent("Preferences", isDirectory: true) }
    #if HOLD_CHECK
    /// What held the main thread in this test run, one line each. See `HoldWatch`.
    public var holds: URL { root.appendingPathComponent("holds.log") }
    #endif
    public var marker: URL { root.appendingPathComponent(Self.markerName) }

    /// The words the window title and the top bar use.
    public var title: String { "Test run · \(root.lastPathComponent)" }
    public static let badge = "Test run"

    init(root: URL) { self.root = root }

    public enum Refusal: Error, Equatable, Sendable, LocalizedError {
        case missing(String)
        case notADirectory(String)
        case notATestRun(String)
        case alreadyUsed(String)
        case notEmpty(String)
        case isReal(String)
        case insideReal(String)
        case containsReal(String)
        case linked(String)

        public var errorDescription: String? {
            switch self {
            case .missing(let path): "There is no folder at \(path). Make one with scripts/make-test-run-folder.sh."
            case .notADirectory(let path): "\(path) is not a folder."
            case .notATestRun(let path): "\(path) was not made as a test run: it has no \(TestRunFolder.markerName). Make one with scripts/make-test-run-folder.sh."
            case .alreadyUsed(let path): "\(path) already holds a test run. Use a new folder, or delete this one first."
            case .notEmpty(let path): "\(path) is not empty. Use a new or empty folder."
            case .isReal(let name): "That folder is \(name). A test run never uses it."
            case .insideReal(let name): "That folder is inside \(name). A test run never uses it."
            case .containsReal(let name): "That folder holds \(name). A test run never uses it."
            case .linked(let what): "\(what) is a link or has a second name, so a test run will not use it."
            }
        }
    }

    // MARK: Opening

    /// The folder a launch names: it has to exist, be a test run that was made, and be clear of the real places.
    public static func open(path: String, realLocations: [RealLocations.Place] = RealLocations.all) throws -> TestRunFolder {
        let root = try checkedRoot(path, realLocations: realLocations)
        var info = stat()
        guard lstat(root.path, &info) == 0 else { throw Refusal.missing(root.path) }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw Refusal.notADirectory(root.path) }
        guard lstat(root.appendingPathComponent(markerName).path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw Refusal.notATestRun(root.path)
        }
        let folder = TestRunFolder(root: root)
        try folder.checkInside(realLocations: realLocations)
        try folder.makeSubfolders(realLocations: realLocations)
        return folder
    }

    /// A new test run: the folder does not exist yet or is empty. Makes it and its subfolders, but not the marker,
    /// which `finish()` writes when the folder is filled, so a half-made folder is never accepted.
    public static func create(path: String, realLocations: [RealLocations.Place] = RealLocations.all) throws -> TestRunFolder {
        let root = try checkedRoot(path, realLocations: realLocations)
        var info = stat()
        if lstat(root.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw Refusal.notADirectory(root.path) }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            if names.contains(markerName) { throw Refusal.alreadyUsed(root.path) }
            if !names.isEmpty { throw Refusal.notEmpty(root.path) }
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let folder = TestRunFolder(root: try checkedRoot(root.path, realLocations: realLocations))
        try folder.makeSubfolders(realLocations: realLocations)
        return folder
    }

    /// Writes the marker. Called last, by whoever filled the folder.
    public func finish(_ summary: [String: Int]) throws {
        let body: [String: Any] = ["kind": "runir-test-run", "version": 1, "made": ISO8601DateFormatter().string(from: Date()), "counts": summary]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: marker, options: .atomic)
    }

    // MARK: The checks

    /// The folder as a canonical absolute path, refused if it touches a real place.
    static func checkedRoot(_ path: String, realLocations: [RealLocations.Place]) throws -> URL {
        let absolute = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
        let root = URL(fileURLWithPath: Paths.canonical(absolute), isDirectory: true)
        for place in realLocations {
            switch Paths.overlap(root.path, place.url.path) {
            case .same?: throw Refusal.isReal(place.name)
            case .inside?: throw Refusal.insideReal(place.name)
            case .contains?: throw Refusal.containsReal(place.name)
            case nil: break
            }
        }
        return root
    }

    /// Every subfolder that exists is a real folder, not a link, and clear of the real places; the files
    /// of the stores in them are not links and have no second name. Whatever lies below the folder is
    /// checked the same way, so a link inside a test folder cannot lead out of it.
    func checkInside(realLocations: [RealLocations.Place]) throws {
        let folders = [activity, capture, sessions, claudeSessions, codexSessions, piSessions, grokSessions,
                       t3Data.deletingLastPathComponent(), t3Data, preferences]
        for folder in folders {
            var info = stat()
            guard lstat(folder.path, &info) == 0 else { continue }
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw Refusal.linked(folder.lastPathComponent) }
            _ = try Self.checkedRoot(folder.path, realLocations: realLocations)
        }
        let files = [activity.appendingPathComponent("activity.sqlite"), activity.appendingPathComponent("activity.sqlite-wal"),
                     activity.appendingPathComponent("activity.sqlite-shm"), activity.appendingPathComponent("activity.reader"),
                     activity.appendingPathComponent("activity.writer"), activity.appendingPathComponent("activity.window"),
                     activity.appendingPathComponent("owner-change"), capture.appendingPathComponent("config.json"),
                     capture.appendingPathComponent("minni.sqlite"), capture.appendingPathComponent("minni.sqlite-wal"),
                     capture.appendingPathComponent("minni.sqlite-shm"), capture.appendingPathComponent("consumers.json"),
                     t3Store, t3Data.appendingPathComponent("statev2.sqlite-wal"), t3Data.appendingPathComponent("statev2.sqlite-shm"),
                     marker]
        for file in files {
            var info = stat()
            guard lstat(file.path, &info) == 0 else { continue }
            if (info.st_mode & S_IFMT) == S_IFLNK || info.st_nlink > 1 { throw Refusal.linked(file.lastPathComponent) }
        }
    }

    private func makeSubfolders(realLocations: [RealLocations.Place]) throws {
        try checkInside(realLocations: realLocations)
        for folder in [activity, capture, claudeSessions, codexSessions, piSessions, grokSessions, preferences] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}

/// Paths compared by what they lead to, not by how they are written.
enum Paths {
    enum Overlap { case same, inside, contains }

    /// The absolute path with every link followed and `.` and `..` settled. A part that does not exist
    /// yet is kept as written; the parts before it are followed.
    static func canonical(_ absolute: String) -> String {
        var current = "/"
        for part in absolute.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { current = (current as NSString).deletingLastPathComponent; continue }
            let next = current == "/" ? "/" + part : current + "/" + part
            current = resolved(next) ?? next
        }
        return current
    }

    private static func resolved(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, let found = realpath(path, nil) else { return nil }
        defer { free(found) }
        return String(cString: found)
    }

    private struct Identity: Hashable { let device: Int32; let node: UInt64 }

    private static func identity(_ path: String) -> Identity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Identity(device: info.st_dev, node: UInt64(info.st_ino))
    }

    private static func chain(_ path: String) -> [String] {
        var paths: [String] = []
        var current = path
        while current != "/" && !current.isEmpty {
            paths.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        return paths
    }

    /// How `folder` stands to `place`: the same, inside it, or holding it. Compared as text (letter case
    /// ignored, which on a case-sensitive volume errs towards refusing) and as the folders on disk, so the same folder
    /// reached by another route is found too. Both are given as canonical paths.
    static func overlap(_ folder: String, _ place: String) -> Overlap? {
        let (a, b) = (Self.canonical(folder).lowercased(), Self.canonical(place).lowercased())
        if a == b { return .same }
        if a.hasPrefix(b + "/") { return .inside }
        if b.hasPrefix(a + "/") { return .contains }
        let folderChain = chain(Self.canonical(folder)), placeChain = chain(Self.canonical(place))
        guard let folderID = identity(folderChain.first ?? "/"), let placeID = identity(placeChain.first ?? "/") else { return nil }
        if folderID == placeID { return .same }
        if folderChain.dropFirst().contains(where: { identity($0) == placeID }) { return .inside }
        if placeChain.dropFirst().contains(where: { identity($0) == folderID }) { return .contains }
        return nil
    }
}
