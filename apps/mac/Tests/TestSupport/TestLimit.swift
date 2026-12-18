import Darwin
import Foundation
import Testing

/// Ends the run when one test takes too long, and says which one and what it was doing.
///
/// A test that waits for something that never comes would otherwise hold up the whole run in silence. The
/// last test named in the log is no help: XCTest's output reaches a file in blocks, so the one that hangs
/// is usually some tests further on.
///
/// The limit is wall-clock time, and it has to allow for a Mac that is busy with other builds. At a load of
/// 520 on ten cores, tests ran about fifty times slower than alone.
public final class TestLimit: @unchecked Sendable {
    public static let seconds: TimeInterval = ProcessInfo.processInfo.environment["RUNIR_TEST_LIMIT_SECONDS"].flatMap(Double.init) ?? 240

    /// The one for this process: prints to standard error and ends the run with a failure.
    public static let shared = TestLimit(seconds: seconds) { name, seconds in
        let text = """

            error: \(name) : exceeded the limit of \(Int(seconds)) seconds for one test, so the run was ended. What this process was doing:
            \(stacks())
            error: \(name) : exceeded the limit of \(Int(seconds)) seconds for one test

            """
        fflush(nil)
        FileHandle.standardError.write(Data(text.utf8))
        _exit(1)
    }

    private let limit: TimeInterval
    private let exceeded: @Sendable (String, TimeInterval) -> Void
    private let lock = NSLock()
    private var running: [UUID: (name: String, since: ContinuousClock.Instant)] = [:]

    /// `exceeded` is called once, for the test that has run longest.
    public init(seconds: TimeInterval, exceeded: @escaping @Sendable (String, TimeInterval) -> Void) {
        limit = seconds
        self.exceeded = exceeded
        let thread = Thread { [weak self] in
            while let late = self.map({ $0.late() }) {
                if let late { self?.exceeded(late, seconds); return }
                Thread.sleep(forTimeInterval: min(1, seconds / 4))
            }
        }
        thread.name = "test limit"
        // It must get its turn when the tests have taken every other thread.
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func started(_ name: String) -> UUID {
        let id = UUID()
        lock.withLock { running[id] = (name, .now) }
        return id
    }
    public func finished(_ id: UUID) { lock.withLock { running[id] = nil } }

    private func late() -> String? {
        lock.withLock {
            running.values.min { $0.since < $1.since }.flatMap { $0.since.duration(to: .now) > .seconds(limit) ? $0.name : nil }
        }
    }

    private static func stacks() -> String {
        let sample = childProcess(), output = Pipe()
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = [String(getpid()), "1", "-mayDie"]
        sample.standardOutput = output
        sample.standardError = FileHandle.nullDevice
        guard (try? sample.run()) != nil else { return "(no stacks)" }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}

/// `@Suite(.limited)`: every test of the suite is under `TestLimit`, and what it gave to `removedAfterTest` goes when it ends.
public struct LimitedTrait: SuiteTrait, TestTrait, TestScoping {
    public var isRecursive: Bool { true }
    public func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        let id = TestLimit.shared.started(String(describing: test.id))
        let folders = TestFolders()
        defer { folders.remove(); TestLimit.shared.finished(id) }
        try await TestFolders.$current.withValue(folders) { try await function() }
    }
}
extension Trait where Self == LimitedTrait {
    public static var limited: LimitedTrait { LimitedTrait() }
}
