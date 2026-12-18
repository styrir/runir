import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// Forget, source deletions and the resolver's evidence in one transaction.
@Suite(.limited) struct ForgetEvidenceTests {
    let sandbox: Sandbox
    let store: ActivityStore
    let keep: String, drop: String

    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        keep = sandbox.path("orchard")
        drop = sandbox.path("secretgarden")
        for folder in [keep, drop] {
            try git("init", "-q", "-b", "main", folder)
            try git("-C", folder, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                    "commit", "-q", "--allow-empty", "-m", folder)
        }
        let now = Date().milliseconds + 60_000
        try store.ingest([record("a", source: "keep", at: now, folder: keep), record("b", source: "drop", at: now + 1, folder: drop)])
        try ProjectResolver.attribute(in: store)
    }

    func git(_ arguments: String...) throws {
        let process = childProcess()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    }

    func evidence() throws -> String {
        try store.reading { try $0.query("SELECT evidence FROM project_evidence") { $0.text(0) ?? "" } }.first ?? ""
    }

    @Test func forgettingTheLastProbeErasesItsRootFingerprint() throws {
        let digest = projectDigest(drop)
        #expect(try evidence().contains(digest))
        #expect(try store.forget(.source("drop")).erased)
        #expect(try !sandbox.storeFilesContain(digest))
        #expect(try evidence().contains(projectDigest(keep)))
    }

    @Test(arguments: [false, true])
    func forgettingARetargetedLinkErasesBothSightings(_ acrossRepositories: Bool) throws {
        let link = sandbox.path("current")
        let targets = [keep + "/first", (acrossRepositories ? drop : keep) + "/second"]
        for (index, target) in targets.enumerated() {
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
            try store.ingest([record("event-\(index)", source: "link", at: Date().milliseconds + 60_000, folder: link)])
            let decision = try #require(ProjectResolver.attribute(in: store)[link])
            #expect(decision.project.rootFolder == parentOf(target))
            try FileManager.default.removeItem(atPath: link)
        }
        #expect(try store.forget(.source("link")) == ForgetResult(removed: 2, erasure: .complete))
        for path in targets + [link] {
            for key in Set([path, path.lowercased()]) {
                #expect(try !sandbox.storeFilesContain(projectDigest(key)))
            }
        }
        #expect(try store.projects().count == 2)
    }

    @Test(arguments: ["source", "project", "time"])
    func forgettingTheLastRecordErasesTheAutomaticProject(_ way: String) throws {
        let row = try #require(store.records(matching: ActivityFilter(sources: ["drop"])).first)
        let id = try #require(row.project?.projectID)
        let scope: ForgetScope = switch way {
        case "source": .source("drop")
        case "project": .project(id)
        default: .timeMs(row.startMs..<(row.startMs + 1))
        }
        #expect(try store.forget(scope) == ForgetResult(removed: 1, erasure: .complete))
        #expect(try store.projects().map(\.rootFolder) == [keep])
        #expect(try !sandbox.storeFilesContain("secretgarden"))
        #expect(try !sandbox.storeFilesContain(id))
    }

    @Test func forgettingKeepsManualProjectsAndOwnerChoices() throws {
        let manual = Project(id: "git-" + projectDigest("manual"), name: "Personal")
        try store.save(manual)
        let chosen = try #require(store.projects().first { $0.rootFolder == drop })
        try store.assignProject(chosen, toWorkingFolder: drop)
        try store.forget(.source("drop"))
        let projects = try store.projects()
        #expect(projects.contains(manual))
        #expect(projects.contains(chosen))
        #expect(try store.locked { try store.database.integer("SELECT count(*) FROM project_assignments") } == 0)
    }

    @Test func forgetClearsOnlyItsOwnEvidenceAndErasesIt() throws {
        #expect(try evidence().contains("orchard") && evidence().contains("secretgarden"))
        let kept = try store.records(matching: ActivityFilter(sources: ["keep"]))
        #expect(try store.forget(.source("drop")) == ForgetResult(removed: 1, erasure: .complete))
        #expect(try evidence().contains("orchard") && !evidence().contains("secretgarden"))
        #expect(try store.records() == kept && kept.first?.project?.rule == .git)
        // The timeline's short form of a record carries the rule as well.
        #expect(try store.timelineRecords(in: Date.distantPast..<Date.distantFuture).map(\.project) == kept.map(\.project))
    }

    @Test func aRoutineDeletionBySourceLeavesEvidenceAndAttributions() throws {
        let before = try evidence()
        #expect(try store.ingest(from: DeletionAdapter(source: "drop") { Set($0) }).removed == 1)
        #expect(try evidence() == before)
        #expect(try store.records().first?.project?.rule == .git)
    }

    /// Evidence, records and the note that an erasure is due stand or fall together.
    @Test func aForgetThatFailsChangesNothing() throws {
        let before = try evidence(), records = try store.records()
        try RawDatabase(store.file.path).run("CREATE TRIGGER stop BEFORE INSERT ON erasures BEGIN SELECT RAISE(ABORT, 'no'); END")
        #expect(throws: ActivityStoreError.self) { try store.forget(.source("drop")) }
        #expect(try evidence() == before && store.records() == records)
        #expect(try store.pendingErasure() == nil)
    }
}
