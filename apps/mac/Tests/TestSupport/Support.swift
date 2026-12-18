import Darwin
import Foundation

/// Preferences that live in memory. `UserDefaults(suiteName:)` leaves a file in the Preferences folder of
/// whoever runs the tests, also after its domain is removed.
public final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    public override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    public override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    public override func removeObject(forKey key: String) { lock.withLock { values[key] = nil } }
    public override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    public override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    public override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    public override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    public override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    public override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    public override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    public override func double(forKey key: String) -> Double { object(forKey: key) as? Double ?? 0 }
}

/// The files this process has open, with their descriptors. Looking at every number up to
/// `getdtablesize()` means a quarter of a million calls where the shell allows many files.
public func openFiles() -> [(descriptor: Int32, path: String)] {
    let bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
    guard bytes > 0 else { return [] }
    var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride + 32)
    let used = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &list, Int32(list.count * MemoryLayout<proc_fdinfo>.stride))
    return list.prefix(max(0, Int(used)) / MemoryLayout<proc_fdinfo>.stride).compactMap { item in
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(item.proc_fd, F_GETPATH, &path) >= 0 else { return nil }
        return (item.proc_fd, String(decoding: path.prefix { $0 != 0 }, as: UTF8.self))
    }
}

/// The processor time this thread spends on `work`. Unlike the time on the clock, it does not depend on
/// what else the Mac is doing.
public func cpuSeconds<T>(_ work: () throws -> T) rethrows -> Double {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    _ = try work()
    return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
}

/// Folders to remove when a test ends, however it ends.
final class TestFolders: @unchecked Sendable {
    @TaskLocal static var current: TestFolders?
    private let lock = NSLock()
    private var urls: [URL] = []
    func add(_ url: URL) { lock.withLock { urls.append(url) } }
    func remove() { for url in lock.withLock({ urls }) { try? FileManager.default.removeItem(at: url) } }
}

/// Has `url` removed when the running test ends. Call it in the test's own task, in a suite that is `.limited`.
/// Tests must leave nothing behind: stores of 150 MB each once filled this Mac's disk.
@discardableResult
public func removedAfterTest(_ url: URL) -> URL {
    precondition(TestFolders.current != nil, "not in a test of a .limited suite, or not in its own task")
    TestFolders.current?.add(url)
    return url
}

/// A `Process` with an environment of its own. Without one, the system reads this process's live table while
/// it starts the program, and a test that calls `setenv` just then makes the start fail with "Bad address".
public func childProcess() -> Process {
    let process = Process()
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": NSTemporaryDirectory()]
    return process
}
