import Foundation
import Testing
import TestSupport

/// A test that hangs must end the run with its name, not hold it up.
@Suite(.limited) struct TestLimitTests {
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.withLock { names.append(name) } }
        var all: [String] { lock.withLock { names } }
    }

    @Test func theTestThatRunsLongestIsNamedOnceAndAFinishedOneNever() async throws {
        let reports = Reports(), limit = TestLimit(seconds: 0.4) { name, _ in reports.add(name) }
        limit.finished(limit.started("finished"))
        let stuck = limit.started("stuck")
        while reports.all.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(reports.all == ["stuck"])
        limit.finished(stuck)
    }

    /// The limit is there for whoever adds a test, so it must not depend on remembering it.
    @Test func everySuiteIsUnderTheLimit() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var unguarded: [String] = [], guarded = 0
        for case let file as URL in try #require(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8), name = file.lastPathComponent
            guard text.contains("\nimport Testing\n"), name != "TestLimit.swift" else { continue }
            let uses = text.components(separatedBy: "\n").filter { $0.hasPrefix("@Suite") }
            guarded += uses.count
            if uses.contains(where: { !$0.contains(".limited") }) || text.contains("@Test") && uses.isEmpty && !text.contains("\nextension ") { unguarded.append(name) }
        }
        #expect(unguarded == [], "write @Suite(.limited)")
        #expect(guarded > 50)
        for target in ["MinniCoreTests", "MinniAppTests"] {
            #expect(FileManager.default.fileExists(atPath: tests.appendingPathComponent(target + "/ATestLimit.swift").path))
        }
    }

    /// Programs started by tests must not read the environment that other tests are changing.
    @Test func everyProgramATestStartsHasItsOwnEnvironment() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = try #require(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        let sources = files.filter { $0.pathExtension == "swift" }
        #expect(sources.count > 50)
        let bare = try sources.filter { try String(contentsOf: $0, encoding: .utf8).contains("= " + "Process()") }.map(\.lastPathComponent)
        #expect(bare == ["Support.swift"], "use childProcess()")
    }
}
