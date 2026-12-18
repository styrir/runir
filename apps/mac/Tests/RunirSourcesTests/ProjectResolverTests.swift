import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct ProjectResolverTests {
    let sandbox: Sandbox
    let store: ActivityStore
    let root: String

    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        root = sandbox.path("orchard")
        try git("init", "-q", "-b", "main", root)
        try git("-C", root, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "commit", "-q", "--allow-empty", "-m", "seed")
    }

    @Test func liveWorktreeAndNestedRepositoryFillTheStore() throws {
        let tree = sandbox.path("checkouts/blue sky")
        try git("-C", root, "worktree", "add", "-q", "--detach", tree)
        let nested = tree + "/inner"
        try git("init", "-q", nested)
        let temporary = sandbox.path("unrelated")
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: false)
        try store.ingest([
            event("a", root), event("b", tree), event("c", nested),
            record("d", folder: temporary), record("e", folder: nil)
        ])
        let results = try ProjectResolver.attribute(in: store)
        let main = try #require(results[root])
        #expect(main.project.rootFolder == root)
        #expect(results[tree]?.project == main.project)
        #expect(results[tree]?.confidence == 1)
        #expect(results[nested]?.project.rootFolder == nested)
        #expect(results[temporary]?.project.name == "Other")
        #expect(try store.count(matching: ActivityFilter(project: .project(main.project.id))) == 2)
        #expect(try store.unattributedWorkingFolders().isEmpty)
        #expect(try store.records(matching: ActivityFilter(project: .unattributed)).map(\.sourceReference) == ["e"])
        #expect(try ProjectResolver().resolve(nil).project.name == "Unattributed")
        #expect(try ProjectResolver.attribute(in: store).isEmpty)

        // A copy with just its Git pointer still leads back to the common directory.
        let copy = sandbox.path("relocated")
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: false)
        try FileManager.default.copyItem(atPath: tree + "/.git", toPath: copy + "/.git")
        #expect(try ProjectResolver().resolve(copy).project == main.project)
        try FileManager.default.removeItem(atPath: tree)
        try git("-C", root, "worktree", "prune", "--expire=now")
        try store.ingest([event("later", tree)])
        let refreshed = try ProjectResolver.attribute(in: sandbox.store())
        #expect(refreshed[tree]?.project == main.project)
        #expect(refreshed[tree]?.confidence == 1)
    }

    @Test func deletedWorktreesKeepOnlyTheConfidenceTheirEvidenceSupports() throws {
        let listed = sandbox.path("copies/old")
        let pruned = sandbox.path("copies/unknown")
        for tree in [listed, pruned] {
            try git("-C", root, "worktree", "add", "-q", "--detach", tree)
        }
        try git("-C", root, "worktree", "remove", pruned)
        try FileManager.default.removeItem(atPath: listed)
        let results = try ProjectResolver(store: store).resolve([pruned, listed, root])
        #expect(results[listed]?.rule == .listedWorktree)
        #expect(results[listed]?.project.rootFolder == root)
        #expect(results[pruned]?.rule == .worktreeParent)
        #expect(results[pruned]?.project.rootFolder == root)
        #expect(try #require(results[pruned]).confidence < 1)
        try git("-C", root, "worktree", "prune", "--expire=now")
        let reopened = try ProjectResolver(store: sandbox.store())
        #expect(try reopened.resolve(listed) == results[listed])
        #expect(try reopened.resolve(pruned) == results[pruned])
        let changes = try store.locked { try store.database.integer("SELECT total_changes()") }
        let repeated = try ProjectResolver(store: store)
        #expect(try repeated.resolve(listed) == results[listed])
        #expect(try store.locked { try store.database.integer("SELECT total_changes()") } == changes)
        if try sandbox.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            #expect(try repeated.resolve(listed.uppercased()) == results[listed])
        }
    }

    @Test func scratchCopiesUseGitOriginsOrBoundedPathEvidence() throws {
        let clone = sandbox.path("duplicate")
        let scratch = root + "-trial"
        try git("-C", root, "remote", "add", "origin", "https://secret@example.invalid/garden.git")
        try FileManager.default.copyItem(atPath: root, toPath: clone)
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: false)
        let resolver = try ProjectResolver(store: store)
        let main = try resolver.resolve(root)
        let copy = try resolver.resolve(clone)
        #expect(copy.rule == .sameRemote)
        #expect(copy.project == main.project)
        #expect(try !sandbox.storeFilesContain("secret"))
        try FileManager.default.removeItem(atPath: clone)
        #expect(try ProjectResolver(store: store).resolve(clone) == copy)
        try FileManager.default.createDirectory(atPath: clone, withIntermediateDirectories: false)
        #expect(try resolver.resolve(clone).rule == .previousCheckout)
        let inferred = try resolver.resolve(scratch)
        #expect(inferred.rule == .sibling)
        #expect(inferred.confidence < 1)
        #expect(inferred.project == main.project)
        #expect(try resolver.resolve(root + "s").rule == .other)
        #expect(try resolver.resolve(root + "/gone/subfolder").rule == .insideRepository)
    }

    @Test func branchHintsNeedOneRepositoryAndNoContradictoryPath() throws {
        let second = sandbox.path("hills")
        try git("init", "-q", second)
        try git("-C", second, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "commit", "-q", "--allow-empty", "-m", "seed")
        try git("-C", root, "checkout", "-q", "-b", "former")
        try git("-C", root, "checkout", "-q", "-b", "current")
        try git("-C", root, "branch", "-D", "former")
        try git("-C", root, "update-ref", "refs/remotes/upstream/topic/harvest", "HEAD")
        try git("-C", root, "branch", "shared")
        try git("-C", second, "update-ref", "refs/remotes/backup/shared", "HEAD")

        _ = try tree("plots/known")
        let vanished = sandbox.path("plots/vanished")
        try store.ingest([
            record("main", folder: root), record("second", folder: second),
            ActivityRecord(source: "alpha", sourceReference: "gone", kind: .agentTurn, startMs: 1,
                           workingFolder: vanished, branch: "former")
        ])
        let results = try ProjectResolver.attribute(in: store)
        #expect(results[vanished]?.rule == .uniqueBranch)
        #expect(results[vanished]?.project.rootFolder == root)
        let changes = try store.locked { try store.database.integer("SELECT total_changes()") }
        try ProjectResolver.attribute(in: store)
        #expect(try store.locked { try store.database.integer("SELECT total_changes()") } == changes)
        let resolver = try ProjectResolver(store: store)
        #expect(try resolver.resolve(root + "/lost", branch: "current").rule == .insideRepository)
        #expect(try resolver.resolve(sandbox.path("plots/remote"), branch: "topic/harvest").rule == .uniqueBranch)
        #expect(try resolver.resolve(sandbox.path("plots/ambiguous"), branch: "shared").rule == .worktreeParent)
        #expect(try resolver.resolve(sandbox.path("plots/detached"), branch: "HEAD").rule == .worktreeParent)
        #expect(try resolver.resolve(second + "/conflict", branch: "current").rule == .insideRepository)
    }


    private func repository(_ path: String) throws {
        try git("init", "-q", "-b", "main", path)
        try git("-C", path, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "commit", "-q", "--allow-empty", "-m", (path as NSString).lastPathComponent)
    }

    private func event(_ name: String, _ path: String, _ branch: String? = nil, _ time: Int64 = 1) throws -> ActivityRecord {
        try ActivityRecord(source: "alpha", sourceReference: name, kind: .agentTurn, startMs: time < 100 ? 4_000_000_000_000 + time : time,
                           workingFolder: path, branch: branch)
    }

    private func tree(_ name: String, in repo: String? = nil) throws -> String {
        let path = sandbox.path(name)
        try git("-C", repo ?? root, "worktree", "add", "-q", "--detach", path)
        return path
    }

    @Test func aBranchNeedsDedicatedLocationAndEveryHintMustAgree() throws {
        try git("-C", root, "branch", "topic")
        try git("-C", root, "branch", "dev")
        try git("-C", root, "update-ref", "refs/remotes/origin/HEAD", "HEAD")
        _ = try tree("plots/known")
        let resolver = try ProjectResolver()
        _ = try resolver.resolve(root)
        for name in ["main", "dev", "HEAD", "topic"] {
            #expect(try resolver.resolve(sandbox.path("unknown-" + name), branch: name).rule == .other)
        }
        #expect(try resolver.resolve(root + "-client", branch: "topic").rule == .sibling)
        #expect(try resolver.resolve(root + "/gone", branch: "topic").rule == .insideRepository)
        let gone = sandbox.path("plots/missing")
        #expect(try resolver.resolve(gone, branch: "topic").rule == .uniqueBranch)
        #expect(try resolver.resolve(gone, branch: "topic").confidence < 1)
        for name in ["main", "dev", "HEAD"] {
            #expect(try resolver.resolve(gone, branch: name).rule == .worktreeParent)
        }
        #expect(try resolver.resolve([gone], branches: [gone: ["topic", "unknown"]])[gone]?.rule == .worktreeParent)
    }

    @Test func missingOrNewBranchOwnersAndNewHintsRevokeOldInferences() throws {
        let second = sandbox.path("hills")
        try repository(second)
        _ = try tree("plots/known")
        let gone = sandbox.path("plots/lost")
        for path in [root, second] { try git("-C", path, "branch", "topic") }
        let item = try event("lost", gone, "topic")
        try store.ingest([item, event("one", root)])
        let initial = try ProjectResolver.attribute(in: store)
        #expect(initial[gone]?.rule == .uniqueBranch)
        try store.ingest([event("two", second)])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: item.id)?.project?.confidence == ProjectResolver.Rule.worktreeParent.confidence)
        try FileManager.default.moveItem(atPath: second, toPath: second + "-offline")
        let resolver = try ProjectResolver(store: store)
        #expect(try resolver.resolve(sandbox.path("plots/another"), branch: "topic").rule == .worktreeParent)
        try FileManager.default.moveItem(atPath: second + "-offline", toPath: second)
        try git("-C", second, "branch", "-D", "topic")
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: item.id)?.project?.confidence == ProjectResolver.Rule.uniqueBranch.confidence)
        try store.ingest([event("conflict", gone, "different")])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: item.id)?.project?.confidence == ProjectResolver.Rule.worktreeParent.confidence)
    }

    @Test func temporaryFailureIsRetriedAndOlderGuessesAreRevisited() throws {
        let guess = try event("guess", root + "-trial")
        try store.ingest([guess, event("blank", "")])
        try ProjectResolver.attribute(in: store)
        #expect(try store.count(matching: ActivityFilter(project: .unattributed)) == 1)
        let config = root + "/.git/config"
        let saved = try Data(contentsOf: URL(fileURLWithPath: config))
        try Data("[broken".utf8).write(to: URL(fileURLWithPath: config))
        let live = try event("live", root)
        try store.ingest([live])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: live.id)?.project == nil)
        try saved.write(to: URL(fileURLWithPath: config))
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: live.id)?.project?.confidence == 1)
        #expect(try store.record(id: guess.id)?.project?.confidence == ProjectResolver.Rule.sibling.confidence)
        let value = try #require(store.record(id: guess.id)?.project)
        #expect(value.rule == .sibling)
        try store.ingest([event("guess", root + "-trial", "new-branch")])
        #expect(try store.record(id: guess.id)?.project?.rule == .sibling)
    }

    @Test func aNewOccupantDoesNotTakeOverHistoricalRecords() throws {
        let path = try tree("plots/reused")
        let first = try event("first", path, nil, 10)
        try store.ingest([first])
        let original = try #require(ProjectResolver.attribute(in: store)[path])
        try FileManager.default.removeItem(atPath: path)
        try repository(path)
        let second = try event("second", path, nil, 30)
        try store.ingest([second, event("child", path + "/lost", nil, 31)])
        let changed = try ProjectResolver.attribute(in: store)
        let replacement = try #require(changed[path])
        #expect(replacement.project.id != original.project.id)
        #expect(changed[path + "/lost"]?.project == replacement.project)
        #expect(try store.record(id: first.id)?.project == original.attribution)
        try FileManager.default.removeItem(atPath: path)
        let late = try event("late", path, nil, 15)
        let latest = try event("latest", path, nil, 40)
        try store.ingest([late])
        let reported = try ProjectResolver.attribute(in: store)
        #expect(reported[path]?.project == original.project)
        try store.ingest([latest])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: late.id)?.project == original.attribution)
        #expect(try store.record(id: second.id)?.project == replacement.attribution)
        #expect(try store.record(id: latest.id)?.project?.projectID == replacement.project.id)
    }

    @Test func primaryCheckoutReplacementAndLeftoversAreDifferent() throws {
        let resolver = try ProjectResolver(store: store)
        let old = try resolver.resolve(root)
        let moved = root + "-moved"
        try FileManager.default.moveItem(atPath: root, toPath: moved)
        try repository(root)
        #expect(try resolver.resolve(root).project.id != old.project.id)
        #expect(try resolver.resolve(moved).project.id == old.project.id)
        let path = try tree("plots/left")
        let first = try event("old", path)
        try store.ingest([first])
        let initial = try #require(ProjectResolver.attribute(in: store)[path])
        try git("-C", root, "worktree", "remove", path)
        try FileManager.default.createDirectory(atPath: path + "/build", withIntermediateDirectories: true)
        try store.ingest([event("new", path, nil, 2)])
        let result = try #require(ProjectResolver.attribute(in: store)[path])
        #expect(result.project == initial.project)
        #expect(result.confidence > 0 && result.confidence < 1)
        #expect(try store.record(id: first.id)?.project == initial.attribution)
    }

    @Test func originsNeedHistoryAndAStableRepresentative() throws {
        let first = sandbox.path("a/site"), second = sandbox.path("b/shop")
        for path in [first, second] {
            try repository(path)
            try git("-C", path, "remote", "add", "origin", "../origin.git")
        }
        let resolver = try ProjectResolver()
        let pair = try resolver.resolve([first, second])
        #expect(pair[first]?.project != pair[second]?.project)
        let short = sandbox.path("g")
        try git("-C", root, "remote", "add", "origin", "https://hidden@example.invalid/team/orchard.git")
        try FileManager.default.copyItem(atPath: root, toPath: short)
        _ = try resolver.resolve(short)
        let initial = try event("scratch", short)
        try store.ingest([initial])
        try ProjectResolver.attribute(in: store)
        try store.ingest([event("canonical", root)])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: initial.id)?.project?.rule == .sameRemote)
        let copies = try resolver.resolve([short, root])
        #expect(copies[root]?.project.rootFolder == root)
        #expect(copies[short]?.project.rootFolder == root)
        #expect(copies[short]?.confidence != 1)
        try git("-C", short, "remote", "set-url", "origin", "git@example.invalid:team/orchard.git")
        let fresh = try ProjectResolver().resolve([short, root])
        #expect(fresh[short]?.project == fresh[root]?.project)
        try git("-C", second, "remote", "set-url", "origin", "https://example.invalid/team/orchard.git")
        #expect(try resolver.resolve(second).project.rootFolder == second)
        let local = sandbox.path("c")
        try git("clone", "-q", "--local", root, local)
        let again = try ProjectResolver()
        let both = try again.resolve([local, root])
        #expect(both[local]?.project.rootFolder == root)
        #expect(try again.resolve(local).project == both[local]?.project)
    }

    @Test func previouslySeenRootsRefreshAndSharedParentsStayAmbiguous() throws {
        let second = sandbox.path("hills")
        try repository(second)
        let resolver = try ProjectResolver()
        _ = try resolver.resolve([root, second])
        let listed = try tree("plots/known")
        try FileManager.default.removeItem(atPath: listed)
        #expect(try resolver.resolve(listed).rule == .listedWorktree)
        _ = try tree("plots/another", in: second)
        _ = try tree("adjacent")
        #expect(try resolver.resolve(sandbox.path("plots/unseen")).rule == .other)
        #expect(try resolver.resolve(sandbox.path("adjacent-two")).rule == .other)
        let unique = UUID().uuidString
        let temp = "/tmp/" + unique
        try git("-C", root, "worktree", "add", "-q", "--detach", temp)
        defer { try? git("-C", root, "worktree", "remove", temp) }
        #expect(try resolver.resolve("/tmp/" + unique + "-gone").rule == .other)
    }

    @Test func forgetRemovesEvidenceAndDamageDoesNotBlockResolution() throws {
        let path = try tree("plots/forget-me")
        #expect(throws: Never.self) { _ = try ProjectResolver(store: store) }
        _ = try store.locked { try store.database.run("INSERT OR REPLACE INTO project_evidence VALUES(1,'broken')") }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.file.path)
        let reopened = try sandbox.store()
        let attributes = try FileManager.default.attributesOfItem(atPath: reopened.file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        for i in 0...1 {
            try store.ingest([event("event-\(i)", path)])
            let result = try #require(ProjectResolver.attribute(in: store)[path])
            try store.forget(i == 0 ? .project(result.project.id) : .source("alpha"))
            #expect(try !sandbox.storeFilesContain("forget-me"))
        }
    }

    @Test func twoOpenResolversCannotOverwriteEachOthersEvidence() throws {
        let first = try ProjectResolver(store: store)
        let second = try ProjectResolver(store: sandbox.store())
        let secondRoot = sandbox.path("another")
        try repository(secondRoot)
        let left = try first.resolve(root)
        let right = try second.resolve(secondRoot)
        try FileManager.default.removeItem(atPath: root)
        try FileManager.default.removeItem(atPath: secondRoot)
        let reopened = try ProjectResolver(store: store)
        #expect(try reopened.resolve(root).project == left.project)
        #expect(try reopened.resolve(secondRoot).project == right.project)
    }

    @Test func aliasesMergeHintsAndLongerRootsReplaceGuesses() throws {
        let resolver = try ProjectResolver()
        let alias = sandbox.path("alias")
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: root)
        _ = try tree("plots/apple")
        try git("-C", root, "branch", "topic")
        let path = root + "/lost"
        let alternate = alias + "/lost"
        let pair = try resolver.resolve([path, alternate], branches: [path: ["topic"], alternate: ["conflict"]])
        #expect(pair[path] == pair[alternate])
        #expect(pair[path]?.rule == .insideRepository)
        let longer = root + "-web"
        let lost = longer + "-old"
        #expect(try resolver.resolve(lost).project.rootFolder == root)
        try repository(longer)
        _ = try resolver.resolve(longer)
        #expect(try resolver.resolve(lost).project.rootFolder == longer)
    }

    @Test func separateGitDirectoriesAndHiddenBareRootsHaveUsableNames() throws {
        let sub = root + "/module"
        try FileManager.default.createDirectory(atPath: root + "/.git/modules", withIntermediateDirectories: true)
        try git("init", "-q", "--separate-git-dir=" + root + "/.git/modules/module", sub)
        let bare = sandbox.path("garden/.bare")
        try git("init", "--bare", "-q", bare)
        let tree = sandbox.path("garden/tree")
        try git("-C", bare, "worktree", "add", "-q", "--orphan", "-b", "empty", tree)
        let resolver = try ProjectResolver()
        #expect(try resolver.resolve(sub).project.rootFolder == sub)
        #expect(try resolver.resolve(sub + "/lost").project.rootFolder == sub)
        #expect(try resolver.resolve(tree).project.name == "garden")
    }

    @Test func repositoryConfigurationCannotStartAProgram() throws {
        let key = sandbox.path("signer")
        let generator = childProcess()
        generator.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        generator.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", key]
        try generator.run()
        generator.waitUntilExit()
        try #require(generator.terminationStatus == 0)
        try git("-C", root, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "-c", "gpg.format=ssh", "-c", "user.signingkey=" + key, "commit", "-qS", "--allow-empty", "-m", "signed")
        try git("-C", root, "checkout", "-qb", "topic")
        _ = try tree("plots/known")
        let marker = sandbox.path("ran")
        let program = sandbox.path("marker")
        try sandbox.append("#!/bin/sh\n: > '\(marker)'\nexit 1\n", to: "marker")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program)
        for option in ["gpg.ssh.program", "gpg.program", "core.fsmonitor", "core.sshCommand", "credential.helper"] {
            try git("-C", root, "config", option, program)
        }
        try git("-C", root, "config", "log.showSignature", "true")
        try git("-C", root, "config", "gpg.ssh.allowedSignersFile", key + ".pub")
        let lost = sandbox.path("plots/lost")
        try #require(!FileManager.default.fileExists(atPath: marker))
        let probe = GitProbe(deadline: .now() + 60)
        #expect(probe.run(root, "var", "GIT_CONFIG_GLOBAL") == "/dev/null")
        #expect(probe.run(root, "config", "--get", "core.fsmonitor") == "false")
        #expect(probe.run(root, "config", "--get", "log.showSignature") == "false")
        let result = try ProjectResolver().resolve([root, lost], branches: [lost: ["topic"]])
        #expect(result[root]?.rule == .git)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test func stalledAndOversizedGitResultsCannotBeFinalAnswers() throws {
        let pipe = sandbox.path("blocked")
        try #require(mkfifo(pipe, 0o600) == 0)
        let fd = open(pipe, O_RDWR | O_NONBLOCK)
        try #require(fd >= 0)
        let config = root + "/.git/config"
        let original = try String(contentsOfFile: config, encoding: .utf8)
        try (original + "\n[include]\npath = \(pipe)\n").write(toFile: config, atomically: true, encoding: .utf8)
        // Release even a broken reader so this regression cannot hang the suite.
        let limit = 2 * ProbeDeadline.patience
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            unlink(pipe)
            close(fd)
        }
        let healthy = sandbox.path("working")
        try repository(healthy)
        try store.ingest([event("slow", root), event("fast", healthy)])
        let start = ContinuousClock.now
        let changes = try ProjectResolver.attribute(in: store)
        #expect(changes[healthy]?.rule == .git)
        let took = start.duration(to: .now)
        #expect(took > .seconds(limit * 0.9), "the stalled checkout was given its time")
        #expect(took < .seconds(50), "and no more: the pipe is let go after a minute")
        #expect(try store.unattributedWorkingFolders() == [root])
        try (original + "\n[remote \"origin\"]\nurl = " + String(repeating: "x", count: 1_100_000) + "\n")
            .write(toFile: config, atomically: true, encoding: .utf8)
        try ProjectResolver.attribute(in: store)
        #expect(try store.unattributedWorkingFolders() == [root])
    }


    @Test func firstPassDoesNotKeepTheWriterWhileProbingGit() throws {
        let fifo = sandbox.path("stall")
        try #require(mkfifo(fifo, 0o600) == 0)
        try sandbox.append("\n[include]\npath = \(fifo)\n", to: "orchard/.git/config")
        let writer = try ActivityStore(directory: sandbox.storeFolder, migrations: StoreSchema.migrations, busyTimeoutMs: 100)
        try store.ingest([event("first", root)])
        let done = DispatchSemaphore(value: 0)
        let current = store
        Thread.detachNewThread {
            defer { done.signal() }
            do { try ProjectResolver.attribute(in: current) } catch { Issue.record(error) }
        }
        let until = ContinuousClock.now + .seconds(25)
        var fd = open(fifo, O_WRONLY | O_NONBLOCK)
        while fd < 0 && ContinuousClock.now < until {
            usleep(1_000)
            fd = open(fifo, O_WRONLY | O_NONBLOCK)
        }
        try #require(fd >= 0)
        unlink(fifo)
        let later = try event("arrived-during-probe", root)
        #expect(throws: Never.self) { try writer.ingest([event("other", sandbox.path("other")), later]) }
        close(fd)
        #expect(done.wait(timeout: .now() + 120) == .success)
        #expect(try writer.record(id: later.id)?.project == nil)
    }

    @Test func unrelatedRemovalsPreserveSurvivingDecisions() throws {
        let live = try tree("plots/live")
        _ = try tree("plots/known")
        try git("-C", root, "branch", "topic")
        let adjacent = try event("adjacent", sandbox.path("plots/deleted"), "topic")
        let sibling = try event("sibling", root + "-pending")
        try store.ingest([event("repo", root), event("live", live), adjacent, sibling,
                          record("extra", source: "extra", folder: nil), record("cleanup", source: "cleanup", folder: nil)])
        let before = try ProjectResolver.attribute(in: store)
        try git("-C", root, "worktree", "remove", live)
        for source in ["extra", "cleanup"] {
            if source == "extra" { try store.forget(.source("extra")) }
            else { _ = try store.remove(where: "source=?", [.text(source)], remember: false) }
            try store.ingest([event("later-" + source, live)])
            let changed = try ProjectResolver.attribute(in: store)
            #expect(changed[live]?.confidence == 1)
            #expect(try store.record(id: adjacent.id)?.project?.rule == .uniqueBranch)
            #expect(try store.record(id: sibling.id)?.project == before[root + "-pending"]?.attribution)
        }
    }

    @Test func recloneAndEarlierRecords() throws {
        let target = sandbox.path("clone")
        try git("clone", "-q", "--local", root, target)
        let first = try event("one", target, nil, Date().milliseconds)
        let ancient = try event("older", target, nil, Date().milliseconds - 31_536_000_000)
        try store.ingest([first, ancient])
        try ProjectResolver.attribute(in: store)
        let a = try #require(store.record(id: first.id)?.project)
        #expect(a.confidence == 1)
        #expect(try #require(store.record(id: ancient.id)?.project).confidence < 1)
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: ancient.id)?.project?.rule == .predatesCheckout)
        try FileManager.default.removeItem(atPath: target)
        try git("clone", "-q", "--local", root, target)
        let second = try event("two", target, nil, Date().milliseconds)
        try store.ingest([second])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: second.id)?.project?.projectID == a.projectID)
        #expect(try store.projects().count == 1)
    }

    @Test func aNewRepresentativeAlsoMovesCopiesAndDeletedChildren() throws {
        try git("-C", root, "remote", "add", "origin", "https://example.invalid/team/orchard.git")
        let a = sandbox.path("alpha"), b = sandbox.path("beta")
        for path in [a,b] { try FileManager.default.copyItem(atPath: root, toPath: path) }
        let one = try event("one", a, nil, Date().milliseconds)
        let two = try event("two", b, nil, Date().milliseconds)
        for row in [one,two] {
            try store.ingest([row])
            try ProjectResolver.attribute(in: store)
        }
        try store.ingest([event("root", root, nil, Date().milliseconds), event("child", b + "/lost")])
        let changes = try ProjectResolver.attribute(in: store)
        let chosen = try #require(changes[root]?.project)
        #expect(changes[b + "/lost"]?.project == chosen)
        #expect(try store.record(id: one.id)?.project?.projectID == chosen.id)
        #expect(try store.record(id: two.id)?.project?.projectID == chosen.id)
        #expect(changes[a]?.project == chosen)
        #expect(changes[b]?.project == chosen)
        // The previous primary was redirected without a new record of its
        // own. Separating it immediately must still move its original rows.
        try git("-C", a, "remote", "set-url", "origin", "https://example.invalid/team/alpha.git")
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: one.id)?.project?.rule == .git)
        #expect(try store.record(id: two.id)?.project?.projectID == chosen.id)
    }

    @Test func deletedAndDuplicateCheckoutsDoNotSuppressOtherHints() throws {
        _ = try tree("plots/entry")
        try git("-C", root, "branch", "topic")
        try git("-C", root, "checkout", "-qb", "active")
        let gone = sandbox.path("plots/lost")
        let repo = sandbox.path("hills")
        try repository(repo)
        let resolver = try ProjectResolver()
        _ = try resolver.resolve([repo, root])
        let another = sandbox.path("plots/another")
        let together = try resolver.resolve([gone, another], branches: [gone: ["topic"], another: ["active"]])
        #expect(together[gone]?.rule == .uniqueBranch)
        try FileManager.default.removeItem(atPath: repo)
        #expect(try resolver.resolve(gone, branch: "topic").rule == .uniqueBranch)
        let copy = sandbox.path("copy")
        try git("clone", "-q", "--local", root, copy)
        let same = try ProjectResolver().resolve([root, copy, gone], branches: [gone: ["topic"]])
        #expect(same[gone]?.rule == .uniqueBranch)
        _ = try tree("orchard/work/known")
        let inside = root + "/work/missing"
        let nested = try ProjectResolver().resolve([root, inside], branches: [inside: ["topic"]])
        #expect(nested[inside]?.rule == .uniqueBranch)
        for name in ["staging", "release", "test", "fix", "wip"] {
            try git("-C", root, "branch", name)
            let result = try ProjectResolver().resolve([root,gone], branches: [gone: [name]])
            #expect(result[gone]?.rule == .worktreeParent)
        }
    }

    @Test func onlyReadableOwnersAndRegularMetadataCount() throws {
        _ = try tree("plots/registered")
        try git("-C", root, "branch", "topic")
        let gone = sandbox.path("plots/gone")
        let other = sandbox.path("other")
        try repository(other)
        let resolver = try ProjectResolver()
        _ = try resolver.resolve([root,other])
        let probe = GitProbe(deadline: .now() + 60)
        let hash = try #require(probe.run(other, "rev-parse", "HEAD"))
        let refs = (10_000..<55_000).map { "\(hash) refs/heads/unrelated-\($0)\n" }.joined()
        try sandbox.append(refs, to: "other/.git/packed-refs")
        // The old, unfiltered probe exceeds the output cap.
        #expect(probe.run(other, "for-each-ref", "--format=%(refname)%00%(symref)", "refs/heads", "refs/remotes") == nil)
        #expect(try resolver.resolve(gone, branch: "topic").rule == .uniqueBranch)
        try FileManager.default.removeItem(atPath: other + "/.git/packed-refs")
        try sandbox.append(String(repeating: "a\n", count: 550_000), to: "other/.git/logs/HEAD")
        #expect(try resolver.resolve(gone, branch: "topic").rule == .uniqueBranch)
        let log = other + "/.git/logs/HEAD"
        try FileManager.default.moveItem(atPath: log, toPath: log + ".saved")
        try sandbox.append("fixture\n", to: "fixture")
        try FileManager.default.createSymbolicLink(atPath: log, withDestinationPath: sandbox.path("fixture"))
        #expect(try resolver.resolve(gone, branch: "topic").rule == .worktreeParent)
        try FileManager.default.removeItem(atPath: log)
        try sandbox.append("\n[broken\n", to: "other/.git/config")
        #expect(try resolver.resolve(gone, branch: "topic").rule == .worktreeParent)
    }

    @Test func deadPointersEmptyMetadataAndInvalidPathsAreDefinitive() throws {
        _ = try tree("plots/registered")
        let dead = try tree("plots/dead")
        try git("-C", root, "branch", "topic")
        let admin = root + "/.git/worktrees/dead"
        try FileManager.default.removeItem(atPath: admin)
        let empty = sandbox.path("empty")
        try FileManager.default.createDirectory(atPath: empty + "/.git", withIntermediateDirectories: true)
        let lost = sandbox.path("plots/lost")
        let results = try ProjectResolver().resolve([dead, empty, root, lost], branches: [lost: ["topic"]])
        #expect(results[lost]?.rule == .uniqueBranch)
        #expect(results[dead]?.rule == .worktreeParent)
        #expect(results[empty]?.rule == .other)
        try sandbox.append("x", to: "plain")
        #expect(try ProjectResolver().resolve(sandbox.path("plain/child")).rule == .other)
        #expect(try ProjectResolver().resolve(sandbox.path(String(repeating: "z", count: 5000))).rule == .other)
    }

    @Test func registrationCaseAndRefTableChanges() throws {
        let listed = try tree("plots/Case")
        try FileManager.default.removeItem(atPath: listed)
        if try sandbox.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            let result = try ProjectResolver().resolve([root, listed.lowercased()])
            #expect(result[listed.lowercased()]?.rule == .listedWorktree)
        }
        let second = sandbox.path("table")
        try git("init", "-q", "--ref-format=reftable", "-b", "main", second)
        try git("-C", second, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "commit", "-qm", "table", "--allow-empty")
        _ = try tree("grove-plots/known", in: second)
        let path = sandbox.path("grove-plots/missing")
        let resolver = try ProjectResolver()
        _ = try resolver.resolve(second)
        #expect(try resolver.resolve(path, branch: "topic").rule == .worktreeParent)
        try git("-C", second, "branch", "topic")
        #expect(try resolver.resolve(path, branch: "topic").rule == .uniqueBranch)
    }

    @Test func twentyThousandRowsAndStalledFilesystemAreBounded() throws {
        let startMs = Date().milliseconds
        try store.ingest((0..<20_000).map { try event("row-\($0)", root, nil, startMs + Int64($0)) })
        let cpu = try cpuSeconds { try ProjectResolver.attribute(in: store) }
        #expect(cpu < 12, "took \(cpu) s of this thread's time")
        #expect(try store.count(matching: ActivityFilter(project: .unattributed)) == 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let result = ProbeDeadline.run(until: .now() + 0.05) {
            release.wait(timeout: .now() + 1) == .success
        }
        #expect(result == nil)
    }

    @Test func unchangedInferencesSkipRecordWork() throws {
        let folders = (0..<20).map { root + "-trial-\($0)" }
        try store.ingest([event("main", root)] + (0..<20_000).map {
            try event("row-\($0)", folders[$0 % folders.count])
        })
        let start = ContinuousClock.now
        var loaded = 0
        let changes = try ProjectResolver.attribute(in: store) { loaded += $0 }
        #expect(folders.allSatisfy { changes[$0]?.rule == .sibling })
        #expect(loaded == 20_001)
        let again = ContinuousClock.now
        loaded = 0
        let idle = try ProjectResolver.attribute(in: store) { loaded += $0 }
        print("20,001 records: first \(start.duration(to: again)), unchanged \(again.duration(to: .now))")
        #expect(idle.isEmpty)
        #expect(loaded == 0)
        try repository(folders[0])
        let refreshed = try ProjectResolver.attribute(in: store) { loaded += $0 }
        #expect(refreshed[folders[0]]?.rule == .git)
        #expect(loaded == 1000)
    }

    @Test func stalledFoldersCannotTakeAllWorkersOrOutliveThePassBudget() throws {
        let expired = try ProjectResolver()
        expired.passDeadline = { .now() }
        #expect(try expired.resolve(sandbox.path("outside")).rule == .unattributed)

        let resolver = try ProjectResolver()
        let blocked = (0..<8).map { sandbox.path("blocked-\($0)") }
        let release = DispatchGroup()
        release.enter()
        defer { release.leave() }
        resolver.folderDeadline = { .now() + 0.2 }
        resolver.locate = { folder in
            let place = Location(folder)
            if blocked.contains(folder) { release.wait() }
            return place
        }
        let decisions = try resolver.resolve(blocked + [root])
        #expect(decisions[root]?.rule == .git)
        #expect(blocked.allSatisfy { decisions[$0]?.rule == .unattributed })
        // Retrying while the same calls are still stuck must not leak
        // another set of workers on every pass.
        for _ in 0..<8 {
            let next = try resolver.resolve(blocked + [root])
            #expect(next[root]?.rule == .git)
        }
    }

    @Test func aShortPassResumesWithTheFirstUncheckedFolder() throws {
        let folders = [sandbox.path("a"), sandbox.path("b")]
        for folder in folders {
            let resolver = try ProjectResolver(store: store)
            var remaining = 1
            resolver.folderDeadline = {
                defer { remaining -= 1 }
                return remaining > 0 ? .distantFuture : .now()
            }
            #expect(try resolver.resolve(folders)[folder]?.rule == .other)
        }
    }

    @Test func aStalledLocationCannotBlockOtherProjectsOrEraseInferences() throws {
        let volume = root + "/unavailable"
        let blocked = (0..<80).map { volume + "/\($0)/child" }
        let inside = try event("inside", blocked[0])
        let sibling = try event("sibling", root + "-trial")
        try store.ingest([event("main", root), inside, sibling])
        let initial = try ProjectResolver.attribute(in: store)
        let previous = try #require(initial[blocked[0]]?.attribution)
        #expect(previous.rule == .insideRepository)
        let other = sandbox.path("second")
        try repository(other)
        let fresh = try event("new", other)
        let release = DispatchGroup()
        release.enter()
        defer { release.leave() }
        let resolver = try ProjectResolver()
        resolver.folderDeadline = { .now() + 0.2 }
        resolver.locate = { folder in
            if blocked.contains(folder) { release.wait() }
            return Location(folder)
        }
        try store.ingest([fresh])
        for _ in 0..<3 {
            let decisions = try resolver.resolve(blocked + [root])
            #expect(decisions[root]?.rule == .git)
            try ProjectResolver.attribute(in: store)
            #expect(try store.record(id: fresh.id)?.project?.rule == .git)
            #expect(try store.record(id: sibling.id)?.project?.rule == .sibling)
            #expect(try store.record(id: inside.id)?.project == previous)
        }
    }

    @Test func liveCaptureCannotStarveAttribution() throws {
        let writer = try sandbox.store()
        try store.ingest([event("live", root)])
        let stop = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { finished.signal() }
            var index = 0
            while stop.wait(timeout: .now() + 0.01) != .success {
                index += 1
                do { try writer.ingest([record("capture-\(index)", source: "capture", folder: nil)]) }
                catch { Issue.record(error); break }
            }
        }
        defer { stop.signal(); finished.wait() }
        #expect(try ProjectResolver.attribute(in: store)[root]?.rule == .git)
        #expect(try store.unattributedWorkingFolders().isEmpty)
        #expect(try writer.count(matching: ActivityFilter(sources: ["capture"])) > 0)
    }

    private func commit(_ folder: String, _ message: String, amend: Bool = false) throws {
        try git("-C", folder, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "commit", "-q", "--allow-empty", amend ? "--amend" : "--no-edit", "-m", message)
    }

    @Test func twoLocalCopiesOfOneTemplateRemainIndependent() throws {
        let copy = sandbox.path("clinic")
        try FileManager.default.copyItem(atPath: root, toPath: copy)
        let original = try event("original", root)
        try store.ingest([original])
        let first = try #require(ProjectResolver.attribute(in: store)[root])
        try commit(root, "ordinary work")
        let other = try event("other", copy)
        try store.ingest([other])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: original.id)?.project == first.attribution)
        #expect(try store.record(id: other.id)?.project?.projectID != first.project.id)
        #expect(try store.projects().count == 2)
    }

    @Test(arguments: [false, true])
    func starterCopiesSeparateWhenRemotesDiverge(_ changeBoth: Bool) throws {
        let shop = sandbox.path("shop"), clinic = sandbox.path("clinic")
        for path in [shop, clinic] { try git("clone", "-q", "--local", root, path) }
        let original = try event("original", shop), copy = try event("copy", clinic)
        try store.ingest([original, copy])
        let grouped = try ProjectResolver.attribute(in: store)
        let primary = try #require(grouped[shop])
        #expect(primary.rule == .git)
        #expect(grouped[clinic]?.rule == .sameRemote)
        #expect(grouped[clinic]?.project == primary.project)

        try git("-C", shop, "remote", "set-url", "origin", "https://example.invalid/shop.git")
        if changeBoth {
            try git("-C", clinic, "remote", "set-url", "origin", "https://example.invalid/clinic.git")
        }
        try commit(shop, "inventory")
        try commit(clinic, "patients")
        // Looking up the new answer does not move any stored activity.
        #expect(try ProjectResolver(store: store).resolve(clinic).rule == .git)
        let first = try event("first", shop), second = try event("second", clinic)
        try store.ingest([first, second])
        try ProjectResolver.attribute(in: store)
        let a = try #require(store.record(id: first.id)?.project)
        let b = try #require(store.record(id: second.id)?.project)
        #expect(a == primary.attribution)
        #expect(b.rule == .git)
        #expect(a.projectID != b.projectID)
        #expect(try store.record(id: copy.id)?.project == b)
        #expect(try store.projects().count == 2)
    }

    @Test func recloningAtTheSamePathAfterAddingOriginKeepsIdentity() throws {
        let copy = sandbox.path("copy")
        try git("clone", "-q", "--local", root, copy)
        try git("-C", copy, "remote", "remove", "origin")
        let resolver = try ProjectResolver(store: store)
        let first = try resolver.resolve(copy)
        try git("-C", copy, "remote", "add", "origin", root)
        #expect(try resolver.resolve(copy) == first)
        try FileManager.default.removeItem(atPath: copy)
        try git("clone", "-q", "--local", root, copy)
        #expect(try ProjectResolver(store: sandbox.store()).resolve(copy) == first)
    }

    @Test func unreadableEvidencePreservesOwnerAssignmentForNewRecords() throws {
        let path = sandbox.path("notes")
        let chosen = Project(id: "choice", name: "Chosen")
        try store.ingest([event("first", path)])
        try store.assignProject(chosen, toWorkingFolder: path)
        _ = try store.locked { try store.database.run("UPDATE project_evidence SET evidence='broken'") }
        let again = try sandbox.store()
        let next = try event("next", path)
        try again.ingest([next])
        try ProjectResolver.attribute(in: again)
        #expect(try again.record(id: next.id)?.project?.projectID == chosen.id)
        #expect(try again.record(id: next.id)?.project?.rule == .owner)
        #expect(try ProjectResolver(store: again).resolve(path).project == chosen)
    }

    @Test func unreadableEvidencePreservesIdentityAfterAddingOrigin() throws {
        try store.ingest([event("first", root)])
        let first = try #require(ProjectResolver.attribute(in: store)[root])
        try git("-C", root, "remote", "add", "origin", "https://example.invalid/orchard.git")
        #expect(try ProjectResolver(store: store).resolve(root) == first)
        _ = try store.locked { try store.database.run("UPDATE project_evidence SET evidence='broken'") }
        let again = try sandbox.store()
        let next = try event("next", root)
        try again.ingest([next])
        try ProjectResolver.attribute(in: again)
        #expect(try again.record(id: next.id)?.project == first.attribution)
        #expect(try again.projects().count == 1)
    }

    @Test func directoryContinuitySurvivesRemoteAndHistoryChanges() throws {
        let resolver = try ProjectResolver()
        let original = try resolver.resolve(root).project.id
        try git("-C", root, "remote", "add", "origin", "https://example.invalid/a.git")
        #expect(try resolver.resolve(root).project.id == original)
        try git("-C", root, "remote", "set-url", "origin", "https://example.invalid/b.git")
        #expect(try resolver.resolve(root).project.id == original)
        try commit(root, "rewritten", amend: true)
        #expect(try resolver.resolve(root).project.id == original)
        let separate = sandbox.path("separate")
        try git("-C", root, "worktree", "add", "-q", "--orphan", "-b", "separate", separate)
        try commit(separate, "unrelated")
        let fresh = try ProjectResolver()
        let fromTree = try fresh.resolve(separate)
        try git("-C", root, "worktree", "remove", separate)
        #expect(try fresh.resolve(root).project.id == fromTree.project.id)
        try git("-C", root, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "merge", "-q", "--allow-unrelated-histories", "--no-edit", "separate")
        #expect(try resolver.resolve(root).project.id == original)
    }

    @Test func shallowBoundariesAreNotFirstCommits() throws {
        try commit(root, "second")
        let shallow = sandbox.path("short")
        let url = URL(fileURLWithPath: root).absoluteString
        try git("clone", "-q", "--depth=1", url, shallow)
        let resolver = try ProjectResolver()
        let pair = try resolver.resolve([root, shallow])
        #expect(pair[shallow]?.project == pair[root]?.project)
        #expect(pair[shallow]?.confidence != 1)
        try commit(root, "third")
        try git("-C", shallow, "fetch", "-q", "--depth=1", "origin", "main")
        try git("-C", shallow, "checkout", "-q", "--detach", "FETCH_HEAD")
        #expect(try resolver.resolve(shallow).project == pair[root]?.project)
    }

    @Test(arguments: [false, true])
    func shallowRecordsSurviveUnreadableAndReplacedCheckouts(_ joined: Bool) throws {
        try commit(root, "second")
        let parent = sandbox.path("copies")
        let path = parent + "/short"
        try git("clone", "-q", "--depth=1", URL(fileURLWithPath: root).absoluteString, path)
        let old = try event("old", path)
        try store.ingest([old])
        if joined { try store.ingest([event("full", root)]) }
        let original = try #require(ProjectResolver.attribute(in: store)[path])
        #expect(original.rule == (joined ? .sameRemote : .shallow))
        do {
            try #require(chmod(parent, 0) == 0)
            defer { chmod(parent, 0o755) }
            try ProjectResolver.attribute(in: store)
            #expect(try store.record(id: old.id)?.project == original.attribution)
        }
        try ProjectResolver.attribute(in: store)
        try FileManager.default.removeItem(atPath: path)
        try repository(path)
        let fresh = try event("fresh", path, nil, 2)
        try store.ingest([fresh])
        for _ in 0..<2 {
            try ProjectResolver.attribute(in: store)
            #expect(try store.record(id: old.id)?.project == original.attribution)
            let replacement = try #require(store.record(id: fresh.id)?.project)
            #expect(replacement.rule == .git)
            #expect(replacement.projectID != original.project.id)
        }
    }

    @Test func shallowCopyAheadOfSourceJoinsWhenHistoryOverlaps() throws {
        try commit(root, "second")
        try commit(root, "third")
        let shallow = sandbox.path("short")
        try git("clone", "-q", "--depth=1", URL(fileURLWithPath: root).absoluteString, shallow)
        try git("-C", root, "reset", "--hard", "HEAD~1")
        try commit(shallow, "ahead")
        let copy = try event("copy", shallow)
        try store.ingest([event("full", root), copy])
        let pair = try ProjectResolver.attribute(in: store)
        let full = try #require(pair[root]?.project)
        #expect(try #require(pair[shallow]).confidence < 1)
        #expect(pair[shallow]?.project != full)
        try git("-C", root, "reset", "--hard", "HEAD@{1}")
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: copy.id)?.project?.projectID == full.id)
        #expect(try store.record(id: copy.id)?.project?.rule == .sameRemote)
    }

    @Test func aCopyOfALocalCopyAlwaysResolvesToTheOriginal() throws {
        let middle = sandbox.path("middle"), last = sandbox.path("last")
        try git("clone", "-q", "--local", root, middle)
        try git("clone", "-q", "--local", middle, last)
        for _ in 0..<8 {
            let result = try ProjectResolver().resolve([root, middle, last].shuffled())
            #expect(result[root]?.rule == .git)
            #expect(result[middle]?.project.rootFolder == root)
            #expect(result[last]?.project.rootFolder == root)
        }
    }

    @Test func shallowJoinUsesHistoryAndDeclinesAmbiguousBranches() throws {
        try commit(root, "second")
        let hub = sandbox.path("hub.git")
        try git("clone", "-q", "--bare", root, hub)
        let full = sandbox.path("tool"), pages = sandbox.path("site"), short = sandbox.path("short")
        let folders = [full, pages, short]
        for path in [full, pages] { try git("clone", "-q", hub, path) }
        try git("-C", pages, "checkout", "-q", "--orphan", "pages")
        try commit(pages, "pages")
        try git("clone", "-q", "--depth=1", URL(fileURLWithPath: hub).absoluteString, short)
        try commit(full, "newer")
        try commit(short, "ahead")
        for _ in 0..<12 {
            let result = try ProjectResolver().resolve(folders.shuffled())
            #expect(result[full]?.project != result[pages]?.project)
            #expect(result[short]?.project == result[full]?.project)
            #expect(result[short]?.rule == .sameRemote)
        }

        let copy = try event("copy", short)
        try store.ingest([event("full", full), copy])
        let joined = try #require(ProjectResolver.attribute(in: store)[short])
        #expect(joined.project.rootFolder == full)
        // Simulate a store from before the resolver saved the source directory.
        let text = try #require(store.locked { try store.database.query("SELECT evidence FROM project_evidence") { $0.text(0) } }.first ?? nil)
        var old = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        for (section, field) in [("repos", "shallowSource"), ("bindings", "project")] {
            let items = try #require(old[section] as? [String: [String: Any]])
            old[section] = items.mapValues { $0.filter { $0.key != field } }
        }
        let legacy = String(decoding: try JSONSerialization.data(withJSONObject: old), as: UTF8.self)
        _ = try store.locked { try store.database.run("UPDATE project_evidence SET evidence=?", [.text(legacy)]) }
        try store.ingest([event("pages", pages)])
        try git("-C", full, "checkout", "-q", "--orphan", "other")
        try commit(full, "other")
        for _ in 0..<6 {
            let result = try ProjectResolver().resolve(folders.shuffled())
            #expect(result[short]?.rule == .shallow)
            #expect(result[short]?.project.rootFolder == short)
            try ProjectResolver.attribute(in: sandbox.store())
            #expect(try store.record(id: copy.id)?.project == joined.attribution)
        }
    }

    @Test func shallowJoinSurvivesSwitchingAwayFromTheSharedHistory() throws {
        try git("-C", root, "branch", "feature")
        try commit(root, "second")
        let path = sandbox.path("short")
        try git("clone", "-q", "--depth=1", URL(fileURLWithPath: root).absoluteString, path)
        try commit(path, "ahead")
        let copy = try event("copy", path)
        try store.ingest([event("full", root), copy])
        let full = try #require(ProjectResolver.attribute(in: store)[root]?.project)
        let joined = try #require(store.record(id: copy.id)?.project)
        #expect(joined.projectID == full.id)
        #expect(joined.rule == .sameRemote)
        for branch in ["feature", "main", "feature"] {
            try git("-C", root, "checkout", "-q", branch)
            #expect(try ProjectResolver.attribute(in: store).isEmpty)
            #expect(try store.record(id: copy.id)?.project == joined)
        }
        // A first encounter can use a different local or remote branch.
        #expect(try ProjectResolver().resolve([root, path])[path]?.project == full)
        try git("-C", root, "checkout", "-q", "--orphan", "pages")
        #expect(try ProjectResolver.attribute(in: store).isEmpty)
        try commit(root, "pages")
        #expect(try ProjectResolver.attribute(in: store).isEmpty)
        try git("-C", root, "update-ref", "refs/remotes/upstream/saved", "main")
        try git("-C", root, "branch", "-D", "main")
        let pair = try ProjectResolver().resolve([root, path])
        #expect(pair[path]?.project == pair[root]?.project)
        try git("-C", root, "update-ref", "-d", "refs/remotes/upstream/saved")
        try commit(path, "more work")
        let later = try event("later", path)
        try store.ingest([later])
        try ProjectResolver.attribute(in: sandbox.store())
        #expect(try store.record(id: later.id)?.project == joined)
        try git("-C", path, "remote", "set-url", "origin", "https://example.invalid/separate.git")
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: copy.id)?.project?.rule == .shallow)
    }

    @Test func forgottenLocationsDoNotReturnFromGit() throws {
        try git("-C", root, "remote", "add", "origin", "https://example.invalid/team/orchard.git")
        let inside = try tree("plots/inside-secret")
        try FileManager.default.createDirectory(atPath: inside + "/child", withIntermediateDirectories: false)
        let slash = try tree("plots/slash-secret")
        let aliasTarget = try tree("plots/link-secret")
        let alias = sandbox.path("alias-secret")
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: aliasTarget)
        let parent = try tree("parent-secret/branch")
        let copy = sandbox.path("clone-secret")
        try FileManager.default.copyItem(atPath: root, toPath: copy)
        try store.ingest([event("kept", root)])
        let casing = try tree("plots/Case-Secret")
        let insensitive = try sandbox.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false
        let folders = [inside + "/child", slash + "/", alias, parent, copy, insensitive ? casing.uppercased() : casing]
        try store.ingest(folders.enumerated().map { try record("drop-\($0.offset)", source: "drop", at: 4_000_000_000_000, folder: $0.element) })
        try ProjectResolver.attribute(in: store)
        try FileManager.default.removeItem(atPath: alias)
        #expect(try store.forget(.source("drop")).erased)
        func checkFiles(checkBindings: Bool = true) throws {
            for word in ["inside-secret", "slash-secret", "link-secret", "alias-secret", "parent-secret", "clone-secret", "case-secret"] {
                #expect(try !sandbox.storeFilesContain(word))
            }
            guard checkBindings else { return }
            for path in [inside, slash, aliasTarget, parent, parentOf(parent), copy, casing] {
                #expect(try !sandbox.storeFilesContain(projectDigest(insensitive ? path.lowercased() : path)))
            }
        }
        try checkFiles()
        _ = try tree("plots/new")
        try store.ingest([event("refresh", root)])
        try ProjectResolver.attribute(in: store)
        try checkFiles()
        try FileManager.default.removeItem(atPath: aliasTarget)
        #expect(try ProjectResolver(store: store).resolve(aliasTarget).confidence < 1)
        try FileManager.default.removeItem(atPath: casing)
        #expect(try ProjectResolver(store: store).resolve(casing).confidence < 1)
        try checkFiles(checkBindings: false)
    }

    @Test func newLiveActivityRestoresOnlyItsForgottenRegistration() throws {
        let live = try tree("plots/live")
        let forgotten = try record("old", source: "drop", at: 4_000_000_000_000, folder: live)
        try store.ingest([event("main", root), forgotten])
        try ProjectResolver.attribute(in: store)
        #expect(try store.forget(.source("drop")).erased)
        let child = live + "/removed"
        let sibling = sandbox.path("plots/pruned")
        try store.ingest([forgotten, event("child", child), event("sibling", sibling)])
        let suppressed = try ProjectResolver.attribute(in: store)
        #expect(suppressed[child]?.rule == .other)
        #expect(suppressed[sibling]?.rule == .other)
        try store.ingest([event("fresh", live)])
        let restored = try ProjectResolver.attribute(in: store)
        #expect(restored[live]?.rule == .git)
        #expect(restored[child]?.rule == .insideRepository)
        #expect(restored[sibling]?.rule == .worktreeParent)
        #expect(try store.record(id: forgotten.id) == nil)
    }

    @Test func provenCheckoutsOutsideThePendingSetAreNotProbed() throws {
        try store.ingest([event("live", root)])
        try ProjectResolver.attribute(in: store)
        let before = try store.locked { try store.database.integer("SELECT total_changes()") }
        try git("-C", root, "branch", "new")
        try commit(root, "ordinary")
        #expect(try ProjectResolver.attribute(in: store).isEmpty)
        #expect(try store.locked { try store.database.integer("SELECT total_changes()") } == before)
    }

    @Test func nestedCheckoutWinsOverOuterHistory() throws {
        let nested = root + "/nested"
        try repository(nested)
        try store.ingest([event("outer", root), event("nested", nested)])
        let changes = try ProjectResolver.attribute(in: store)
        #expect(changes[nested]?.project.rootFolder == nested)
        #expect(changes[nested]?.rule == .git)
    }

    @Test func ownerAssignmentWinsAcrossReopeningAndNewEvents() throws {
        let path = root + "-scratch"
        let chosen = Project(id: "choice", name: "Chosen")
        let first = try event("first", path)
        let second = try event("second", path)
        try store.ingest([first, event("main", root)])
        try ProjectResolver.attribute(in: store)
        try store.assignProject(chosen, toWorkingFolder: path)
        let again = try sandbox.store()
        try again.ingest([second])
        try ProjectResolver.attribute(in: again)
        for item in [first, second] {
            #expect(try again.record(id: item.id)?.project?.projectID == chosen.id)
            #expect(try again.record(id: item.id)?.project?.rule == .owner)
        }
        #expect(try ProjectResolver(store: again).resolve(path).project == chosen)
        try again.assignProject(nil, toWorkingFolder: path)
        #expect(try ProjectResolver.attribute(in: again)[path]?.rule == .sibling)
    }

    @Test func aSuppliedBranchIsReusedAndADeletedCompetitorIsRemembered() throws {
        let second = sandbox.path("hills")
        try repository(second)
        for path in [root, second] { try git("-C", path, "branch", "topic") }
        _ = try tree("plots/active")
        let gone = sandbox.path("plots/gone")
        let resolver = try ProjectResolver()
        var day = 100
        resolver.branchCheckTime = { Double(day) * 86400 }
        _ = try resolver.resolve(root)
        #expect(try resolver.resolve(gone, branch: "topic").rule == .uniqueBranch)
        #expect(try resolver.resolve(gone).rule == .uniqueBranch)
        let together = try resolver.resolve([second,gone], branches: [gone:["topic"]])
        #expect(together[gone]?.rule == .worktreeParent)
        day += 30
        #expect(try resolver.resolve(gone).rule == .worktreeParent)
        day -= 30
        day += 8
        #expect(try resolver.resolve(gone).rule == .worktreeParent)
        try FileManager.default.removeItem(atPath: second)
        day += 6
        #expect(try resolver.resolve(gone, branch: "topic").rule == .worktreeParent)
        day += 2
        #expect(try resolver.resolve(gone).rule == .uniqueBranch)
    }
}

func git(_ arguments: String...) throws {
    let process = childProcess()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
}
