import Foundation

/// How the companion was started. A test run is asked for in one way only: `--test-run <folder>` on
/// the command line, with exactly one folder. Nothing else can turn it on: the environment is not
/// read here, and no setting, file or default is.
public enum TestRunLaunch: Equatable, Sendable {
    /// The ordinary app.
    case normal
    case testRun(TestRunFolder)
    /// The argument was wrong or the folder was refused. The app opens nothing and says why.
    case refused(String)

    public static let flag = "--test-run"

    /// `arguments` are the command line as the process got it, program name first.
    public static func parse(_ arguments: [String], realLocations: [RealLocations.Place] = RealLocations.all) -> TestRunLaunch {
        let rest = Array(arguments.dropFirst())
        // Anything that looks like the flag but is not exactly it (`--test-run=/x`, `--test-runs`) is
        // refused, never ignored: ignoring it would start the ordinary app when a test run was meant.
        let flags = rest.indices.filter { rest[$0].hasPrefix(flag) }
        guard !flags.isEmpty else { return .normal }
        let usage = "Use \(flag) followed by one folder, for example: \(flag) /path/to/folder"
        guard flags.count == 1, rest[flags[0]] == flag else { return .refused(usage) }
        let next = flags[0] + 1
        guard next < rest.count, !rest[next].hasPrefix("-"), !rest[next].isEmpty else { return .refused(usage) }
        // The system and the shell add arguments of their own that start with a dash; any other extra
        // argument would be a second folder.
        guard !rest.indices.contains(where: { $0 != next && !rest[$0].hasPrefix("-") && $0 != flags[0] }) else {
            return .refused("A test run takes one folder. " + usage)
        }
        do { return .testRun(try TestRunFolder.open(path: rest[next], realLocations: realLocations)) }
        catch { return .refused(error.localizedDescription) }
    }
}
