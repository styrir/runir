import Foundation

/// The two places on this Mac that hold the owner's real data and that a test run must never touch:
/// the activity store and the capture agent's folder.
public enum RealLocations {
    public struct Place: Sendable, Equatable {
        public let name: String
        public let url: URL
        public init(name: String, url: URL) { self.name = name; self.url = url }
    }

    /// Every home folder this account can be taken to have: the one in the account record, which the
    /// environment cannot move, and the ones the process reports, which it can (`HOME` and
    /// `CFFIXED_USER_HOME` change them). All are refused, so changing either cannot hide the real folders.
    static func homes() -> [URL] {
        var paths: [String] = []
        if let record = getpwuid(getuid()) { paths.append(String(cString: record.pointee.pw_dir)) }
        paths.append(FileManager.default.homeDirectoryForCurrentUser.path)
        paths.append(NSHomeDirectory())
        var seen: Set<String> = []
        return paths.filter { !$0.isEmpty && seen.insert($0).inserted }.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// The activity store, `~/Library/Application Support/Runir/Activity`.
    public static var activityStores: [Place] {
        homes().map { Place(name: "the real activity store", url: $0.appendingPathComponent("Library/Application Support/Runir/Activity", isDirectory: true)) }
    }

    /// The capture agent's folder, `~/Library/Application Support/Minni`.
    public static var captureAgentFolders: [Place] {
        homes().map { Place(name: "the real capture agent’s folder", url: $0.appendingPathComponent("Library/Application Support/Minni", isDirectory: true)) }
    }

    public static var all: [Place] { activityStores + captureAgentFolders }
}
