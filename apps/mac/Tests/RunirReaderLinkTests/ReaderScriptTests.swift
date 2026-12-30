import CryptoKit
import Darwin
import Foundation
import Testing
import TestSupport
import RunirReaderLink

private final class Here {}

/// The two scripts of the supervised session, `scripts/reader-status.sh` and `scripts/reader-walkthrough.sh`, as a person
/// meets them: what they refuse and what they say. Nothing here starts the app, a reader or the walk-through itself.
@Suite(.limited)
struct ReaderScriptTests {
    private static let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("scripts")
    private static let program = Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appendingPathComponent("runir-reader-status")

    /// An invented home, with the two real places inside it made as empty folders, so that a script can be pointed at them
    /// without any real folder being named, looked at or listed.
    private struct Home {
        let root: URL
        var activity: URL { root.appendingPathComponent("Library/Application Support/Runir/Activity") }
        var runir: URL { root.appendingPathComponent("Library/Application Support/Runir") }
        var capture: URL { root.appendingPathComponent("Library/Application Support/Minni") }
    }

    private func home() throws -> Home {
        let root = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("script-home-\(UUID().uuidString)"))
        let home = Home(root: root)
        for folder in [home.activity, home.capture] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return home
    }

    /// Runs a script, with an environment of its own, and gives its exit status and what it said (both streams).
    private func run(_ script: String, _ arguments: [String], home: Home, program: URL? = program,
                     environment: [String: String] = [:]) throws -> (status: Int32, said: String) {
        let child = childProcess(), output = Pipe()
        child.executableURL = Self.scripts.appendingPathComponent(script)
        child.arguments = arguments
        child.environment?["HOME"] = home.root.path
        if let program { child.environment?["RUNIR_READER_STATUS_PROGRAM"] = program.path }
        for (name, value) in environment { child.environment?[name] = value }
        child.standardOutput = output
        child.standardError = output
        child.standardInput = FileHandle.nullDevice
        try child.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        while child.isRunning { usleep(5_000) }
        return (child.terminationStatus, said)
    }

    /// A store folder as a reader leaves it: the lock file the words are named by, empty and private. `inside` is the folder.
    private func store(in home: Home, named name: String = "store") throws -> URL {
        let folder = home.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: folder.appendingPathComponent("activity.reader").path, contents: nil,
                                               attributes: [.posixPermissions: 0o600]))
        return folder
    }

    // MARK: reader-status.sh

    @Test func theStatusScriptRefusesTheRealDataFoldersUnlessTheFlagIsGiven() throws {
        let home = try home()
        for folder in [home.activity, home.runir, home.capture, home.activity.appendingPathComponent("inner"), home.root] {
            let refused = try run("reader-status.sh", [folder.path], home: home)
            #expect(refused.status == 2 && refused.said.contains("real data folder"), "\(folder.lastPathComponent): \(refused.said)")
        }
        let allowed = try run("reader-status.sh", ["--real-data-folder", home.activity.path], home: home)
        #expect(allowed.status == 0 && allowed.said.contains("Reader's role: there is no lock file here"), "\(allowed.said)")
    }

    @Test func theStatusScriptSaysWhenTheProgramThatReadsTheWordsIsNotBuilt() throws {
        let home = try home()
        let said = try run("reader-status.sh", [try store(in: home).path], home: home,
                           program: home.root.appendingPathComponent("not-built"))
        #expect(said.status == 3 && said.said.contains("runir-reader-status") && said.said.contains("swift build"), "\(said.said)")
    }

    @Test func aReaderThatNobodyHoldsIsToldAsNobody() throws {
        let home = try home()
        let said = try run("reader-status.sh", [try store(in: home).path], home: home)
        #expect(said.status == 0 && said.said.contains("Reader's role: nobody holds it"), "\(said.said)")
    }

    /// What each of its words says, as the reader that holds the role has published it.
    @Test(arguments: [(ReaderPhase.starting, "starting up"), (.reading, "reading session files"), (.current, "up to date"),
                      (.standingAside, "standing aside for a window's change"), (.longStep, "in a long step"),
                      (.standingBy, "standing by"), (.stopping, "stopping")])
    func eachWordOfAReaderIsToldInPlainWords(phase: ReaderPhase, words: String) throws {
        let home = try home()
        let folder = try store(in: home)
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: .window)
        try role.publish(phase)
        let said = try run("reader-status.sh", [folder.path], home: home)
        #expect(said.status == 0 && said.said.contains("What it is doing: \(words)"), "\(said.said)")
        #expect(said.said.contains("Reader's role: held by a reader that a window started"), "\(said.said)")
        withExtendedLifetime(role) {}
    }

    @Test(arguments: [(ReaderOrigin.login, "the login job"), (.window, "a window"), (.test, "a test run")])
    func whoStartedTheReaderIsTold(origin: ReaderOrigin, words: String) throws {
        let home = try home()
        let folder = try store(in: home)
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: origin)
        let said = try run("reader-status.sh", [folder.path], home: home)
        #expect(said.said.contains("held by a reader that \(words) started"), "\(said.said)")
        withExtendedLifetime(role) {}
    }

    /// A fault is said as one, and the owner's choice not to let a reader look at projects is not a fault.
    @Test(arguments: [(ReaderFlags.diskFull, "the disk is full"), (.cannotWrite, "it cannot write the store"),
                      (.newerStore, "the store is newer than this reader"), (.olderWindow, "an older window has the store open"),
                      (.sourceStalled, "a session folder could not be read as a whole"),
                      (.programReplaced, "its program file was replaced since it started"),
                      (ReaderFlags(rawValue: 1 << 9), "a fault this script does not know")])
    func eachFaultAReaderReportsIsToldInPlainWords(flag: ReaderFlags, words: String) throws {
        let home = try home()
        let folder = try store(in: home)
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: .test)
        try role.publish(.current, flags: flag)
        let said = try run("reader-status.sh", [folder.path], home: home)
        #expect(said.said.contains("Faults it reports: \(words)"), "\(said.said)")
        withExtendedLifetime(role) {}
    }

    @Test func noFaultAndTheOwnersChoiceAreTold() throws {
        let home = try home()
        let folder = try store(in: home)
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: .login)
        try role.publish(.current)
        #expect(try run("reader-status.sh", [folder.path], home: home).said.contains("Faults it reports: none."))
        try role.publish(.current, flags: .checksNotAllowed)
        let said = try run("reader-status.sh", [folder.path], home: home).said
        #expect(said.contains("Faults it reports: none.") && said.contains("Project checks: not allowed"), "\(said)")
        withExtendedLifetime(role) {}
    }

    /// The status word carries no time, only a count of reports, which goes up with each one.
    @Test func theCountOfReportsIsToldAndNoTimeIsClaimed() throws {
        let home = try home()
        let folder = try store(in: home)
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: .test)
        for _ in 0..<3 { try role.publish(.reading) }
        let said = try run("reader-status.sh", [folder.path], home: home).said
        #expect(said.contains("Reports: number 4"), "\(said)")
        #expect(said.contains("no time is kept"), "\(said)")
        withExtendedLifetime(role) {}
    }

    // MARK: What lies beside the store

    private static func mark(_ kind: String, _ phase: Int, format: Int = 2) -> String {
        "{\"confirmedMs\":1,\"format\":\(format),\"id\":\"00000000-0000-4000-8000-000000000001\",\"kind\":\"\(kind)\",\"phase\":\(phase),\"source\":\"invented\"}"
    }

    /// The mark a window puts down before a Forget or a correction, and how far it has come. Only its kind and its state are told.
    @Test(arguments: [(mark("forget", 0), "a Forget is down, pending (the owner can still cancel it)"),
                      (mark("forget", 1), "a Forget is down, started (the next window finishes it without asking)"),
                      (mark("forget", 2), "a Forget is down, void (nothing is left to do)"),
                      (mark("turn", 0), "a correction or other change is down, pending"),
                      (mark("turn", 1), "a correction or other change is down, started"),
                      (mark("turn", 2), "a correction or other change is down, void"),
                      (mark("forget", 1, format: 3), "present but cannot be read"),
                      ("not a mark", "present but cannot be read")])
    func theTurnMarkIsToldByItsKindAndState(body: String, words: String) throws {
        let home = try home()
        let folder = try store(in: home)
        let said0 = try run("reader-status.sh", [folder.path], home: home).said
        #expect(said0.contains("Turn mark: none."), "\(said0)")
        try Data(body.utf8).write(to: folder.appendingPathComponent("owner-change"))
        let said = try run("reader-status.sh", [folder.path], home: home).said
        #expect(said.contains("Turn mark: \(words)"), "\(said)")
        #expect(!said.contains("invented"), "what a mark is about is never told")
    }

    @Test func thePermissionFileForProjectChecksIsTold() throws {
        let home = try home()
        let folder = try store(in: home)
        #expect(try run("reader-status.sh", [folder.path], home: home).said.contains("Permission for project checks (background-checks-allowed): not there"))
        try Data().write(to: folder.appendingPathComponent("background-checks-allowed"))
        #expect(try run("reader-status.sh", [folder.path], home: home).said.contains("Permission for project checks (background-checks-allowed): there"))
    }

    @Test func aLoginJobsWordIsToldAsAWordAndNotAsProofThatItRuns() throws {
        let home = try home()
        let folder = try store(in: home)
        #expect(try run("reader-status.sh", [folder.path], home: home).said.contains("Login job: it has left no word."))
        let answering = try ReaderLink(directory: folder).answerLoginPings(programMark: 0xfedcba98)
        let said = try run("reader-status.sh", [folder.path], home: home).said
        #expect(said.contains("Login job: it has left a word") && said.contains("program mark fedcba98") && said.contains("does not prove"), "\(said)")
        withExtendedLifetime(answering) {}
    }

    // MARK: The program that waits for a word, for the walk-through

    /// Runs `runir-reader-status` itself. The seconds it is given are only where it gives up.
    private func program(_ arguments: [String], whileWaiting: (() throws -> Void)? = nil) throws -> (status: Int32, said: String) {
        let child = childProcess(), output = Pipe()
        child.executableURL = Self.program
        child.arguments = arguments
        child.standardOutput = output
        child.standardError = output
        try child.run()
        try whileWaiting?()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        while child.isRunning { usleep(5_000) }
        return (child.terminationStatus, said)
    }

    @Test func theProgramWaitsForAPhaseAndForANewerReportAndGivesUpWhereItIsTold() throws {
        let home = try home()
        let folder = try store(in: home)
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: .test)
        try role.publish(.reading)
        #expect(try program([folder.path, "--wait-phase", "reading", "5"]).status == 0)
        let answered = try program([folder.path, "--wait-phase", "current", "1"])
        #expect(answered.status == 1 && answered.said.contains("phase reading"), "it gives up and says what it saw: \(answered.said)")
        let beat = try #require(program([folder.path]).said.split(separator: "\n").first { $0.hasPrefix("beat ") }?.dropFirst(5))
        #expect(try program([folder.path, "--wait-phase", "reading", "1", "--beat-not", String(beat)]).status == 1, "the same report is not a newer one")
        let later = try program([folder.path, "--wait-phase", "current", "10", "--beat-not", String(beat)]) {
            usleep(200_000)
            try role.publish(.current)
        }
        #expect(later.status == 0 && later.said.contains("phase current"), "\(later.said)")
    }

    @Test func theProgramWaitsForNobodyToHoldTheRoleAndForTheMark() throws {
        let home = try home()
        let folder = try store(in: home)
        #expect(try program([folder.path, "--wait-free", "5"]).status == 0)
        let mark = folder.appendingPathComponent("owner-change")
        #expect(try program([folder.path, "--wait-mark", "absent", "5"]).status == 0)
        #expect(try program([folder.path, "--wait-mark", "started", "1"]).status == 1, "no mark is not a started one")
        try Data(Self.mark("forget", 0).utf8).write(to: mark)
        #expect(try program([folder.path, "--wait-mark", "started", "1"]).status == 1, "a pending one is not a started one")
        let started = try program([folder.path, "--wait-mark", "started", "10"]) {
            usleep(200_000)
            try Data(Self.mark("forget", 1).utf8).write(to: mark)
        }
        #expect(started.status == 0 && started.said.contains("mark forget started"), "\(started.said)")
        let role = try ReaderLink(directory: folder).waitForRole(startedBy: .test)
        #expect(try program([folder.path, "--wait-free", "1"]).status == 1, "somebody holds it")
        withExtendedLifetime(role) {}
    }

    // MARK: reader-walkthrough.sh

    /// The walk-through is only ever asked to refuse or to list here. It is not run, because it opens the app.
    private func walkthrough(_ arguments: [String], home: Home, environment: [String: String] = [:]) throws -> (status: Int32, said: String) {
        try run("reader-walkthrough.sh", arguments, home: home, environment: environment)
    }

    @Test func theWalkthroughListsItsStepsAndDoesNothingElse() throws {
        let home = try home()
        let fresh = home.root.appendingPathComponent("fresh-run")
        let listed = try walkthrough(["--steps", "--folder", fresh.path], home: home, environment: [
            "RUNIR_WALKTHROUGH_APP": "/nonexistent", "RUNIR_WALKTHROUGH_TEST_DATA": "/nonexistent"])
        #expect(listed.status == 0, "\(listed.said)")
        for words in ["Step 1", "Step 6", "The reader alone fills the store", "The window opens on the filled store",
                      "A line is added while the window is closed", "in the middle of a first read", "in the middle of a Forget",
                      "What you should see", "a pending one is asked about", "badge", "only when there are such items",
                      "four sources: Claude Code, Pi, Codex and Grok Build", "type request 0-0 and choose the source T3 Code", "one each from Codex, Pi and Grok Build"] {
            #expect(listed.said.contains(words), "\(words) is not in the list: \(listed.said)")
        }
        #expect(!listed.said.contains("window titled"), "the window has a badge and no visible title")
        #expect(!FileManager.default.fileExists(atPath: fresh.path), "listing makes nothing")
    }

    @Test func theWalkthroughRefusesAFolderThatIsNotNew() throws {
        let home = try home()
        let existing = home.root.appendingPathComponent("already-there")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let refused = try walkthrough(["--folder", existing.path], home: home)
        #expect(refused.status == 2 && refused.said.contains("is not new"), "\(refused.said)")
        let link = home.root.appendingPathComponent("a-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: existing)
        let linked = try walkthrough(["--folder", link.path], home: home)
        #expect(linked.status == 2 && linked.said.contains("is not new"), "a link is not new: \(linked.said)")
    }

    @Test func theWalkthroughRefusesTheRealDataFolders() throws {
        let home = try home()
        for folder in [home.activity, home.runir, home.capture, home.activity.appendingPathComponent("not-yet-made"), home.root] {
            let refused = try walkthrough(["--folder", folder.path], home: home)
            #expect(refused.status == 2 && refused.said.contains("real data folder"), "\(folder.lastPathComponent): \(refused.said)")
        }
    }

    @Test func theWalkthroughSaysWhichProgramsAreMissingAndMakesNothing() throws {
        let home = try home()
        let fresh = home.root.appendingPathComponent("fresh-run")
        let said = try walkthrough(["--folder", fresh.path], home: home, environment: [
            "RUNIR_WALKTHROUGH_APP": home.root.appendingPathComponent("no-app").path,
            "RUNIR_WALKTHROUGH_TEST_DATA": home.root.appendingPathComponent("no-test-data").path])
        #expect(said.status == 3, "\(said.said)")
        #expect(said.said.contains("no-app") && said.said.contains("scripts/build-companion.sh"), "\(said.said)")
        #expect(said.said.contains("no-test-data") && said.said.contains("runir-test-data"), "\(said.said)")
        #expect(!FileManager.default.fileExists(atPath: fresh.path), "nothing is made before every program is there")
    }

    // MARK: Follow-ups of the review

    /// A stand-in for a test run's process: its command line says `--test-run <folder>`, and it does nothing.
    private func standIn(_ folder: String) throws -> Process {
        let child = childProcess()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = ["-e", "sleep 60", "--", "--test-run", folder]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        return child
    }

    @Test func theWalkthroughEndsOnlyTheProcessesOfItsOwnFolder() throws {
        let home = try home()
        let base = home.root.appendingPathComponent("walk").path
        let mine = try standIn(base + "/run-1"), other = try standIn(base + "-2/run-1")
        defer { mine.terminate(); other.terminate() }
        let helper = Self.scripts.appendingPathComponent("own-processes.zsh").path
        var found: [String] = []
        for _ in 0..<100 where !found.contains(String(mine.processIdentifier)) {
            let listing = childProcess(), output = Pipe()
            listing.executableURL = URL(fileURLWithPath: "/bin/zsh")
            listing.arguments = ["-c", "source \"$1\" && own_processes \"$2\"", "_", helper, base]
            listing.standardOutput = output
            listing.standardError = output
            try listing.run()
            found = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
            while listing.isRunning { usleep(5_000) }
            if !found.contains(String(mine.processIdentifier)) { usleep(50_000) }
        }
        #expect(found == [String(mine.processIdentifier)], "only the process of the folder itself, not of one that begins the same: \(found)")
    }

    /// A helper that was built before its sources changed is not the code in the checkout.
    @Test(arguments: ["test-data", "status", "app", "status-script"])
    func aProgramOlderThanItsSourcesIsRefused(which: String) throws {
        let home = try home()
        let sources = home.root.appendingPathComponent("Sources")
        let old = Date(timeIntervalSince1970: 1_577_836_800), middle = Date(timeIntervalSince1970: 1_609_459_200)
        for target in ["RunirTestRun", "runir-test-data", "RunirReaderLink", "runir-reader-status", "RunirCompanion"] {
            let file = sources.appendingPathComponent("\(target)/code.swift")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("//".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: middle], ofItemAtPath: file.path)
        }
        func stub(_ name: String, in folder: URL, stale: Bool) throws -> URL {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755, .modificationDate: stale ? old : Date()], ofItemAtPath: file.path)
            return file
        }
        let programs = home.root.appendingPathComponent("programs")
        let app = home.root.appendingPathComponent("App.app/Contents/MacOS")
        _ = try stub("RunirCompanion", in: app, stale: which == "app")
        _ = try stub("runir-reader-testrun", in: app, stale: false)
        let testData = try stub("runir-test-data", in: programs, stale: which == "test-data")
        let status = try stub("runir-reader-status", in: programs, stale: which == "status" || which == "status-script")
        let environment = ["RUNIR_SOURCES_DIR": sources.path, "RUNIR_WALKTHROUGH_APP": home.root.appendingPathComponent("App.app").path,
                           "RUNIR_WALKTHROUGH_TEST_DATA": testData.path]
        let fresh = home.root.appendingPathComponent("fresh-run")
        let said = which == "status-script"
            ? try run("reader-status.sh", [try store(in: home).path], home: home, program: status, environment: environment)
            : try run("reader-walkthrough.sh", ["--folder", fresh.path], home: home, program: status, environment: environment)
        #expect(said.status == 3 && said.said.contains("older than its sources"), "\(which): \(said.said)")
        #expect(!FileManager.default.fileExists(atPath: fresh.path), "nothing is made")
    }

    /// The same folder under another spelling of its path is the same real folder.
    @Test func theRealDataFoldersAreRefusedUnderTheSystemVolumeSpellingToo() throws {
        let home = try home()
        let spelled = "/System/Volumes/Data" + (try #require(realpath(home.activity.path, nil).map { String(cString: $0) }))
        try #require(FileManager.default.fileExists(atPath: spelled), "this system has the other spelling")
        let looked = try run("reader-status.sh", [spelled], home: home)
        #expect(looked.status == 2 && looked.said.contains("real data folder"), "\(looked.said)")
        let made = try walkthrough(["--folder", spelled + "/not-yet-made"], home: home)
        #expect(made.status == 2 && made.said.contains("real data folder"), "\(made.said)")
    }

    // MARK: prepare-runir.sh

    /// An identity the stand-ins know: its certificate, and the fingerprint that is that certificate's SHA-1. All invented.
    private struct Identity {
        let name: String, team: String, certificate: String
        var fingerprint: String { Insecure.SHA1.hash(data: Data(certificate.utf8)).map { String(format: "%02X", $0) }.joined() }
    }
    private static let developer = Identity(name: "Apple Development: Invented Person (AAAAA11111)", team: "TEAM000001", certificate: "invented certificate 1")
    private static let otherDeveloper = Identity(name: "Apple Development: Invented Other (BBBBB22222)", team: "TEAM000002", certificate: "invented certificate 2")
    private static let localSigner = Identity(name: "Invented Local Signer", team: "", certificate: "invented certificate 3")

    /// An invented checkout of this package, committed with git, for `scripts/prepare-runir.sh`. The companion builder and the
    /// SQLite check in it are stand-ins, and so are `swift`, `security` and `codesign` in a folder the script is pointed at.
    /// Every call is written to `calls`. Nothing real is built, listed or signed.
    private struct Checkout {
        let home: Home, mac: URL, tools: URL, calls: URL, keychain: URL, commit: String
        var candidate: URL { mac.appendingPathComponent(".build/candidate/Rúnir.app") }
        var built: Bool { FileManager.default.fileExists(atPath: mac.appendingPathComponent(".build").path) }
        func called() throws -> [String] { try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").map(String.init) }
    }

    private static let standInSwift = #"""
    #!/bin/zsh -f
    # Stands in for swift: a build writes an invented program, the icon script an invented menu template.
    print -r -- "swift $*" >> @CALLS@
    if [[ $1 == build && ${@[-2]} == --product ]]; then
      mkdir -p .build/release && print -r -- "invented ${@[-1]}" > .build/release/${@[-1]} && chmod 755 .build/release/${@[-1]}; exit
    fi
    if [[ ${2-} == --template && $# == 4 ]]; then print -r -- 'invented menu template' > $4; exit; fi
    print -u2 -r -- "the stand-in for swift does not know: $*"; exit 1
    """#

    private static let standInSecurity = #"""
    #!/bin/zsh -f
    # Stands in for security: lists the invented identities, and only for the keychain the test gave.
    print -r -- "security $*" >> @CALLS@
    [[ "$*" == "find-identity -v -p codesigning @KEYCHAIN@" ]] || { print -u2 -r -- "the stand-in for security does not know: $*"; exit 1 }
    cat @LISTING@
    """#

    /// A signature is the last line of a program: `#signed <identifier> <fingerprint> <runtime> <code hash> <seal>`. A bundle's is
    /// in its main program, and its seal covers every other file of the bundle, so a bundle signed before what is inside it, or
    /// changed after, does not verify; nor does unsigned code inside it.
    private static let standInCodesign = #"""
    #!/bin/zsh -f
    # Stands in for codesign. Only the invented identities in @KNOWN@ sign, and only from the keychain the test gave.
    set -eu
    print -r -- "codesign $*" >> @CALLS@
    sum() { shasum -a 256 | cut -c1-64 }
    main_of() { if [[ -d $1 ]]; then print -r -- "$1/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - -- $1/Contents/Info.plist)"; else print -r -- $1; fi }
    body() { grep -v '^#signed ' -- $1 || true }
    seal() { (cd $1 && find . -type f ! -path ./Contents/_CodeSignature/CodeResources ! -path ./Contents/MacOS/$2 | LC_ALL=C sort | while read -r f; do print -r -- "$f $(sum < $f)"; done) | sum }
    nested() { find $1/Contents/MacOS -type f ! -name $2; [[ ! -d $1/Contents/Helpers ]] || find $1/Contents/Helpers -mindepth 1 -maxdepth 1 -name '*.app' }
    valid() {
      local m=$(main_of $1) r f
      r=$(tail -n 1 -- $m)
      [[ $r == '#signed '* ]] || { print -u2 -r -- "$1: code object is not signed at all"; return 1 }
      f=(${=r})
      [[ $f[5] == $(body $m | sum) ]] || { print -u2 -r -- "$1: invalid signature (code or signature have been modified)"; return 1 }
      [[ ! -d $1 || $f[6] == $(seal $1 ${m:t}) ]] || { print -u2 -r -- "$1: a sealed resource is missing or invalid"; return 1 }
    }
    deep() { valid $1 || return 1; [[ -d $1 ]] || return 0; local m=$(main_of $1) c; for c in ${(f)"$(nested $1 ${m:t})"}; do deep $c || return 1; done }
    mode= id= fp= keychain= runtime=0 whole=0 prefix=
    while (( $# > 1 )); do
      case $1 in
        --force|--strict|--timestamp=none|--verbose=4) ;;
        --sign) mode=sign fp=$2; shift ;;
        --verify) mode=verify ;;
        --display) mode=display ;;
        --deep) whole=1 ;;
        --options) [[ $2 != runtime ]] || runtime=1; shift ;;
        --identifier) id=$2; shift ;;
        --keychain) keychain=$2; shift ;;
        --requirements) shift ;;
        --extract-certificates=*) prefix=${1#*=} ;;
        *) print -u2 -r -- "the stand-in for codesign does not know $1"; exit 1 ;;
      esac
      shift
    done
    target=$1
    case $mode in
      sign)
        [[ $whole == 0 ]] || { print -u2 'the stand-in refuses --deep when signing'; exit 1 }
        [[ $keychain == @KEYCHAIN@ && -d @KNOWN@/$fp ]] || { print -u2 'error: The specified item could not be found in the keychain.'; exit 1 }
        m=$(main_of $target) s=-
        if [[ -d $target ]]; then
          for c in ${(f)"$(nested $target ${m:t})"}; do valid $c || { print -u2 -r -- "In subcomponent: $c"; exit 1 }; done
          [[ -n $id ]] || id=$(plutil -extract CFBundleIdentifier raw -o - -- $target/Contents/Info.plist)
          s=$(seal $target ${m:t})
          mkdir -p $target/Contents/_CodeSignature && print -r -- $s > $target/Contents/_CodeSignature/CodeResources
        fi
        [[ -n $id ]] || id=${target:t}
        b=$(body $m) && print -r -- $b > $m
        print -r -- "#signed $id $fp $runtime $(body $m | sum) $s" >> $m ;;
      verify) if [[ $whole == 1 ]]; then deep $target; else valid $target; fi ;;
      display)
        valid $target
        f=(${=$(tail -n 1 -- $(main_of $target))}) flags='0x0(none)'
        [[ $f[4] == 0 ]] || flags='0x10000(runtime)'
        print -u2 -r -- "Executable=$(main_of $target)"$'\n'"Identifier=$f[2]"$'\n'"Format=invented"
        print -u2 -r -- "CodeDirectory v=20500 size=1 flags=$flags hashes=1+1 location=embedded"
        print -u2 -r -- "Authority=$(<@KNOWN@/$f[3]/name)"$'\n'"Authority=Apple Worldwide Developer Relations Certification Authority"
        print -u2 -r -- "Authority=Apple Root CA"$'\n'"TeamIdentifier=$(<@KNOWN@/$f[3]/team)"
        print -r -- "designated => identifier \"$f[2]\" and anchor apple generic and certificate leaf[subject.CN] = \"$(<@KNOWN@/$f[3]/name)\" and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */"
        [[ -z $prefix ]] || cp -- @KNOWN@/$f[3]/certificate ${prefix}0 ;;
      *) print -u2 'the stand-in for codesign was not told what to do'; exit 1 ;;
    esac
    """#

    /// What the companion builder leaves at .build/Rúnir.app, signed ad hoc, which the stand-in codesign takes as unsigned.
    private static let standInBuilder = #"""
    #!/bin/zsh -f
    set -eu
    print -r -- "build-companion.sh $*" >> @CALLS@
    root=${0:A:h:h} app=${0:A:h:h}/.build/Rúnir.app
    mkdir -p $app/Contents/{MacOS,Resources,_CodeSignature}
    for program in RunirCompanion runir-reader runir-reader-testrun; do print -r -- "invented $program" > $app/Contents/MacOS/$program; done
    chmod 755 $app/Contents/MacOS/*
    cp -- $root/Resources/Companion-Info.plist $app/Contents/Info.plist
    print -r -- 'invented icon' > $app/Contents/Resources/AppIcon.icns
    print -r -- 'ad hoc' > $app/Contents/_CodeSignature/CodeResources
    """#

    private func execute(_ program: URL, _ arguments: [String], environment: [String: String] = [:]) throws -> (status: Int32, said: String) {
        let child = childProcess(), output = Pipe()
        child.executableURL = program
        child.arguments = arguments
        child.environment?.merge(environment) { $1 }
        child.standardOutput = output
        child.standardError = output
        child.standardInput = FileHandle.nullDevice
        try child.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        while child.isRunning { usleep(5_000) }
        return (child.terminationStatus, said)
    }

    @discardableResult
    private func git(_ arguments: [String], in folder: URL, home: Home) throws -> String {
        let said = try execute(URL(fileURLWithPath: "/usr/bin/git"), ["-C", folder.path] + arguments, environment: [
            "HOME": home.root.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_AUTHOR_NAME": "Invented", "GIT_AUTHOR_EMAIL": "invented@example.invalid",
            "GIT_COMMITTER_NAME": "Invented", "GIT_COMMITTER_EMAIL": "invented@example.invalid"])
        try #require(said.status == 0, "git \(arguments): \(said.said)")
        return said.said.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A committed checkout whose stand-in `security` lists `identities` as valid.
    private func checkout(listing identities: [Identity]) throws -> Checkout {
        let home = try home(), files = FileManager.default
        let repo = home.root.appendingPathComponent("checkout"), mac = repo.appendingPathComponent("apps/mac")
        let tools = home.root.appendingPathComponent("tools"), known = home.root.appendingPathComponent("known")
        let calls = home.root.appendingPathComponent("calls"), keychain = home.root.appendingPathComponent("invented.keychain-db")
        let listing = home.root.appendingPathComponent("listing")
        for folder in [mac.appendingPathComponent("scripts"), mac.appendingPathComponent("Resources/AppIcon"), tools] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for file in [keychain, calls] { try Data().write(to: file) }
        try Data((identities.enumerated().map { "  \($0.offset + 1)) \($0.element.fingerprint) \"\($0.element.name)\"\n" }.joined()
                  + "     \(identities.count) valid identities found\n").utf8).write(to: listing)
        for identity in [Self.developer, Self.otherDeveloper, Self.localSigner] {
            let folder = known.appendingPathComponent(identity.fingerprint)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, value) in [("name", identity.name), ("team", identity.team), ("certificate", identity.certificate)] {
                try Data(value.utf8).write(to: folder.appendingPathComponent(name))
            }
        }
        func write(_ text: String, to file: URL) throws {
            let filled = text.replacingOccurrences(of: "@CALLS@", with: calls.path).replacingOccurrences(of: "@KEYCHAIN@", with: keychain.path)
                .replacingOccurrences(of: "@KNOWN@", with: known.path).replacingOccurrences(of: "@LISTING@", with: listing.path)
            try Data(filled.utf8).write(to: file)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try write(Self.standInSwift, to: tools.appendingPathComponent("swift"))
        try write(Self.standInSecurity, to: tools.appendingPathComponent("security"))
        try write(Self.standInCodesign, to: tools.appendingPathComponent("codesign"))
        try write(Self.standInBuilder, to: mac.appendingPathComponent("scripts/build-companion.sh"))
        try write("#!/bin/zsh -f\nprint -r -- \"check-sqlite.sh $*\" >> @CALLS@\n", to: mac.appendingPathComponent("scripts/check-sqlite.sh"))
        let package = Self.scripts.deletingLastPathComponent()
        for file in ["scripts/prepare-runir.sh", "scripts/release.zsh", "scripts/release-status.sh",
                     ".gitignore", "Resources/Info.plist", "Resources/Companion-Info.plist"] {
            try files.copyItem(at: package.appendingPathComponent(file), to: mac.appendingPathComponent(file))
        }
        try Data("invented logo".utf8).write(to: mac.appendingPathComponent("Resources/AppIcon/logo-1024.png"))
        for arguments in [["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "Invented"]] { try git(arguments, in: repo, home: home) }
        return Checkout(home: home, mac: mac, tools: tools, calls: calls, keychain: keychain, commit: try git(["rev-parse", "HEAD"], in: repo, home: home))
    }

    /// Runs the checkout's own `prepare-runir.sh` with the stand-ins, pinned to its commit, choosing the invented developer.
    private func prepare(_ checkout: Checkout, also: [String] = []) throws -> (status: Int32, said: String) {
        try execute(checkout.mac.appendingPathComponent("scripts/prepare-runir.sh"), ["--commit", checkout.commit, "--tools", checkout.tools.path] + also,
                    environment: ["HOME": checkout.home.root.path, "RUNIR_SIGNING_FINGERPRINT": Self.developer.fingerprint,
                                  "RUNIR_SIGNING_TEAM": Self.developer.team, "RUNIR_SIGNING_KEYCHAIN": checkout.keychain.path])
    }

    /// Plan behaviour 6: one app, the agent outside and the complete companion inside, both stamped with the commit before they
    /// were signed, inside first, with their icons and the menu template, and no login list.
    @Test func aCleanPinnedCheckoutGivesOneSealedAppWithTheCompanionInside() throws {
        let checkout = try checkout(listing: [Self.developer, Self.localSigner])
        let said = try prepare(checkout)
        #expect(said.status == 0, "\(said.said)")
        for told in [Self.developer.fingerprint, Self.developer.name, Self.developer.team] { #expect(!said.said.contains(told), "the identity is not told") }
        let app = checkout.candidate, nested = app.appendingPathComponent("Contents/Helpers/Rúnir.app")
        func info(_ bundle: URL) throws -> [String: Any] {
            try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
                                                                format: nil) as? [String: Any])
        }
        let outer = try info(app), inner = try info(nested)
        #expect(outer["CFBundleIdentifier"] as? String == "com.styrir.minni" && outer["CFBundleExecutable"] as? String == "MinniApp")
        #expect(outer["CFBundleName"] as? String == "Rúnir" && outer["CFBundleDisplayName"] as? String == "Rúnir" && outer["LSUIElement"] as? Bool == true)
        for key in ["NSAccessibilityUsageDescription", "NSScreenCaptureUsageDescription"] {
            #expect((outer[key] as? String).map { $0.hasPrefix("Rúnir ") && !$0.contains("Minni") } == true, "\(key): \(outer[key] ?? "none")")
        }
        #expect(inner["CFBundleIdentifier"] as? String == "com.styrir.runir.companion" && inner["CFBundleExecutable"] as? String == "RunirCompanion")
        #expect(outer["RunirSourceCommit"] as? String == checkout.commit && inner["RunirSourceCommit"] as? String == checkout.commit)
        for file in ["Contents/Resources/AppIcon.icns", "Contents/Resources/StatusTemplate.png", "Contents/Helpers/Rúnir.app/Contents/Resources/AppIcon.icns"] {
            #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent(file).path), "\(file)")
        }
        #expect(!FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Library").path)
                && !FileManager.default.fileExists(atPath: nested.appendingPathComponent("Contents/Library").path), "no login list")
        let inside = "Contents/Helpers/Rúnir.app/Contents/MacOS/"
        for (file, identifier) in [("Contents/MacOS/MinniApp", "com.styrir.minni"), ("Contents/MacOS/minni", "com.styrir.minni.cli"),
                                   (inside + "RunirCompanion", "com.styrir.runir.companion"),
                                   (inside + "runir-reader", "com.styrir.runir.companion.reader"),
                                   (inside + "runir-reader-testrun", "com.styrir.runir.companion.reader-testrun")] {
            let signature = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8).split(separator: "\n").last.map(String.init)
            #expect(signature?.hasPrefix("#signed \(identifier) \(Self.developer.fingerprint) 1 ") == true, "\(file): \(signature ?? "")")
        }
        let codesign = checkout.tools.appendingPathComponent("codesign"), environment = ["PATH": "\(checkout.tools.path):/usr/bin:/bin"]
        #expect(try execute(codesign, ["--verify", "--deep", "--strict", app.path], environment: environment).status == 0)
        let reader = try FileHandle(forWritingTo: app.appendingPathComponent(inside + "runir-reader"))
        try reader.seekToEnd()
        try reader.write(contentsOf: Data("changed\n".utf8))
        try reader.close()
        #expect(try execute(codesign, ["--verify", "--deep", "--strict", app.path], environment: environment).status != 0,
                "the stand-in's verify rejects unsigned code inside")
    }

    @Test func aReleaseBuildSealsOnlyTheTagForThePinnedRevision() throws {
        let c = try checkout(listing: [Self.developer])
        let tag = "v2.0.0-rc.1"
        let note = "Candidate\n\nMac-Build: 42"
        try git(["tag", "-a", tag, "-m", note], in: c.mac, home: c.home)
        try git(["tag", "-a", "v2.0.0-rc.01", "-m", note], in: c.mac, home: c.home)
        try git(["tag", "-a", "v2.0.0", "-m", "No build"], in: c.mac, home: c.home)
        try git(["commit", "-q", "--allow-empty", "-m", "Other revision"], in: c.mac, home: c.home)
        try git(["tag", "-a", "v2.0.0-rc.2", "-m", note], in: c.mac, home: c.home)
        try git(["switch", "-q", "--detach", c.commit], in: c.mac, home: c.home)
        for invalid in ["v2.0.0", "v2.0.0-rc.01", "v2.0.0-rc.2"] {
            #expect(try prepare(c, also: ["--release", invalid]).status != 0)
        }
        #expect(!c.built)
        let result = try prepare(c, also: ["--release", tag])
        try #require(result.status == 0, "\(result.said)")
        for app in [c.candidate, c.candidate.appendingPathComponent("Contents/Helpers/Rúnir.app")] {
            let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
            let info = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            #expect(info["RunirSourceCommit"] as? String == c.commit)
            #expect(info["RunirReleaseTag"] as? String == tag)
            #expect(info["RunirReleaseChannel"] as? String == "rc")
            #expect(info["CFBundleShortVersionString"] as? String == "2.0.0")
            #expect(info["CFBundleVersion"] as? String == "42")
        }
    }

    @Test func releaseStatusDistinguishesLegacyTaggedAndMismatchedBundles() throws {
        let c = try checkout(listing: []), files = FileManager.default
        let app = c.candidate, nested = app.appendingPathComponent("Contents/Helpers/Rúnir.app")
        let tag = "v2.0.0-rc.1"
        try git(["update-ref", "refs/remotes/origin/main", c.commit], in: c.mac, home: c.home)
        try git(["tag", "-a", tag, "-m", "Candidate\n\nMac-Build: 42"], in: c.mac, home: c.home)
        try git(["tag", "-a", "v2.0.0", "-m", "Stable\n\nMac-From: \(tag)"], in: c.mac, home: c.home)
        // Sign private copies ad hoc. Even the conflicting pair must pass signature verification.
        for bundle in [nested, app] {
            let bin = bundle.appendingPathComponent("Contents/MacOS")
            try files.createDirectory(at: bin, withIntermediateDirectories: true)
            try files.copyItem(at: Self.program, to: bin.appendingPathComponent("sample"))
        }
        func inspect(build: String?) throws -> (status: Int32, said: String) {
            for bundle in [nested, app] {
                var info = ["CFBundleIdentifier": bundle == app ? "com.styrir.minni" : "com.styrir.runir.companion",
                            "CFBundleExecutable": "sample", "CFBundlePackageType": "APPL", "RunirSourceCommit": c.commit,
                            "CFBundleShortVersionString": bundle == app ? "0.2.0" : "0.1.0", "CFBundleVersion": "1"]
                if let build {
                    info["RunirReleaseTag"] = tag
                    info["RunirReleaseChannel"] = "rc"
                    info["CFBundleShortVersionString"] = "2.0.0"
                    info["CFBundleVersion"] = bundle == app ? "42" : build
                }
                try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                    .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
                let signed = try execute(URL(fileURLWithPath: "/usr/bin/codesign"), ["--force", "--sign", "-", bundle.path])
                try #require(signed.status == 0, "\(signed.said)")
            }
            try #require(try execute(URL(fileURLWithPath: "/usr/bin/codesign"), ["--verify", "--deep", "--strict", app.path]).status == 0)
            return try execute(c.mac.appendingPathComponent("scripts/release-status.sh"), [app.path], environment: ["HOME": c.home.root.path])
        }
        let legacy = try inspect(build: nil)
        #expect(legacy.status == 0 && legacy.said.contains("untagged (app 0.2.0, companion 0.1.0)"))
        let candidate = try inspect(build: "42")
        #expect(candidate.status == 0 && candidate.said.contains("Mac: \(tag) (build 42)"))
        #expect(candidate.said.contains("Same Mac build recorded for v2.0.0"))
        let mismatch = try inspect(build: "43")
        #expect(mismatch.status != 0 && !mismatch.said.contains("Mac: \(tag)"))
    }

    /// Plan behaviour 7: a checkout at the right commit with a file in it that is not committed is refused before anything is built.
    @Test func aDirtyCheckoutAtThePinnedCommitIsRefusedBeforeBuilding() throws {
        let checkout = try checkout(listing: [Self.developer])
        try Data("// invented".utf8).write(to: checkout.mac.appendingPathComponent("Resources/stray.swift"))
        let said = try prepare(checkout)
        #expect(said.status != 0 && said.said.contains("not clean") && said.said.contains("Resources/stray.swift"), "\(said.said)")
        let twice = try prepare(checkout, also: ["--commit", String(repeating: "0", count: 40)])
        #expect(twice.status == 2 && twice.said.contains("Usage"), "a second --commit does not replace the first: \(twice.said)")
        let called = try checkout.called()
        #expect(!called.contains { $0.hasPrefix("swift ") || $0.hasPrefix("build-companion.sh") }, "nothing is built: \(called)")
        #expect(!checkout.built, "nothing is made")
    }

    /// Plan behaviour 8: with two valid Apple Development identities, even when the fingerprint given is one of them, nothing is
    /// chosen, built or signed, and neither identity is told.
    @Test func twoAppleDevelopmentIdentitiesAreRefusedWithoutTellingThem() throws {
        let checkout = try checkout(listing: [Self.developer, Self.otherDeveloper, Self.localSigner])
        let said = try prepare(checkout)
        #expect(said.status != 0 && said.said.contains("not exactly one"), "\(said.said)")
        for identity in [Self.developer, Self.otherDeveloper, Self.localSigner] {
            for told in [identity.fingerprint, identity.name, identity.team] where !told.isEmpty { #expect(!said.said.contains(told), "\(said.said)") }
        }
        let called = try checkout.called()
        #expect(!called.contains { !$0.hasPrefix("security ") }, "nothing is built or signed: \(called)")
        #expect(!checkout.built, "no candidate")
    }

    // MARK: install-runir.sh

    private struct Installation {
        let checkout: Checkout
        var apps: URL { checkout.home.root.appendingPathComponent("Applications") }
        var legacy: URL { apps.appendingPathComponent("Minni.app") }
        var live: URL { apps.appendingPathComponent("Rúnir.app") }
        var saved: URL { checkout.home.root.appendingPathComponent("private/Minni.app") }
        let agent = "Contents/MacOS/MinniApp"
        let updating: Bool
        let previousCommit = String(repeating: "1", count: 40)

        func recovery() throws -> URL {
            try #require(FileManager.default.contentsOfDirectory(at: apps, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(".runir-recovery-") })
        }
    }

    private func inode(_ url: URL) throws -> UInt64 {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return info.st_ino
    }

    private func installation(updating: Bool = false) throws -> Installation {
        let c = try checkout(listing: []), files = FileManager.default
        let item = Installation(checkout: c, updating: updating)
        func write(_ text: String, to url: URL, executable: Bool = false) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if executable { try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        }
        func bundle(_ app: URL, programs: [String], legacy: Bool = false, previous: Bool = false) throws {
            let companion = programs[0] == "RunirCompanion"
            let plist = c.mac.appendingPathComponent(companion ? "Resources/Companion-Info.plist" : "Resources/Info.plist")
            var info = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
            for program in programs {
                try write(legacy ? "legacy" : previous ? "previous" : "candidate", to: app.appendingPathComponent("Contents/MacOS/\(program)"), executable: true)
            }
            try write("seal", to: app.appendingPathComponent("Contents/_CodeSignature/CodeResources"))
            if !legacy {
                info["RunirSourceCommit"] = previous ? item.previousCommit : c.commit
                info["CFBundleName"] = "Rúnir"
                info["CFBundleDisplayName"] = "Rúnir"
                try write("icon", to: app.appendingPathComponent("Contents/Resources/AppIcon.icns"))
                if !companion { try write("rune", to: app.appendingPathComponent("Contents/Resources/StatusTemplate.png")) }
            } else {
                try files.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
            }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
        }
        try bundle(c.candidate, programs: ["MinniApp", "minni"])
        try bundle(c.candidate.appendingPathComponent("Contents/Helpers/Rúnir.app"), programs: ["RunirCompanion", "runir-reader", "runir-reader-testrun"])
        if updating {
            try bundle(item.live, programs: ["MinniApp", "minni"], previous: true)
            try bundle(item.live.appendingPathComponent("Contents/Helpers/Rúnir.app"),
                       programs: ["RunirCompanion", "runir-reader", "runir-reader-testrun"], previous: true)
            let renewed = c.home.root.appendingPathComponent("known/\(Self.otherDeveloper.fingerprint)")
            try Data(Self.developer.team.utf8).write(to: renewed.appendingPathComponent("team"))
        } else {
            try bundle(item.legacy, programs: ["MinniApp", "minni"], legacy: true)
        }
        try files.createDirectory(at: item.saved.deletingLastPathComponent(), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try files.copyItem(at: updating ? item.live : item.legacy, to: item.saved)
        try write("#!/bin/zsh -f\nprint '1 launchd /sbin/launchd'\nprint \"$$ ps ps\"\n", to: c.tools.appendingPathComponent("ps"), executable: true)
        try write(#"""
        #!/bin/zsh -f
        set -eu
        target=${@[-1]} companion=com.styrir.runir.companion
        case $target in
          */Contents/Helpers/*.app) id=$companion main=$target/Contents/MacOS/RunirCompanion ;;
          *.app) id=com.styrir.minni main=$target/Contents/MacOS/MinniApp ;;
          */minni) id=com.styrir.minni.cli main=$target ;;
          */runir-reader*) id=$companion.${${target:t}#runir-} main=$target ;;
          *) exit 1 ;;
        esac
        [[ -x $main ]] || exit 1
        kind=$(<$main)
        if [[ $1 == --verify ]]; then
          for arg; do
            if [[ $arg == -R=* ]]; then
              [[ $arg == "-R=identifier \"$id\" and anchor apple generic"* ]] || exit 1
              if [[ $kind == previous && $id == *.reader && $arg == *'certificate leaf[subject.OU]'* ]]; then exit 1; fi
            fi
          done
          exit 0
        fi
        [[ $1 == --display ]] || exit 1
        fp=\#(Self.developer.fingerprint)
        if [[ $kind == legacy ]]; then
          fp=\#(Self.localSigner.fingerprint)
          if [[ $main == */minni ]]; then id=minni; fi
        fi
        if [[ $kind == previous ]]; then fp=\#(Self.otherDeveloper.fingerprint); fi
        if [[ $target == */stage.app/*/runir-reader-testrun && -f $HOME/wrong-leaf ]]; then
          fp=\#(Self.otherDeveloper.fingerprint)
        fi
        identity=$HOME/known/$fp
        for arg; do
          if [[ $arg == --extract-certificates=* ]]; then cp -f $identity/certificate ${arg#*=}0; fi
        done
        print "Identifier=$id"
        print "Authority=$(<$identity/name)"
        if [[ $kind != legacy ]]; then print "Authority=Apple Root CA"; fi
        print "TeamIdentifier=$(<$identity/team)"
        print "CodeDirectory v=20500 flags=0x10000(runtime) hashes=1"
        rule="identifier \"$id\" and anchor apple generic"
        if [[ $kind == candidate && $id == *.reader && -f $HOME/restrict-reader ]]; then
          rule+=" and certificate leaf[subject.OU] = \"different\""
        fi
        print -r -- "designated => $rule"
        """#, to: c.tools.appendingPathComponent("codesign"), executable: true)
        return item
    }

    private func install(_ item: Installation) throws -> (status: Int32, said: String) {
        let c = item.checkout
        func physical(_ url: URL) throws -> String {
            let path = try #require(realpath(url.path, nil))
            defer { free(path) }
            return String(cString: path)
        }
        return try execute(URL(fileURLWithPath: "/bin/zsh"), ["-f", Self.scripts.appendingPathComponent("install-runir.sh").path,
            "--checkout", physical(c.mac), "--destination", physical(item.apps), "--commit", c.commit,
            item.updating ? "--update" : "--migrate", item.updating ? item.previousCommit : physical(item.saved),
            "--tools", c.tools.path], environment: ["HOME": c.home.root.path, "RUNIR_SIGNING_TEAM": Self.developer.team,
            "RUNIR_SIGNING_FINGERPRINT": Self.developer.fingerprint, "RUNIR_INSTALLED_FINGERPRINT": item.updating ? Self.otherDeveloper.fingerprint : Self.localSigner.fingerprint])
    }

    @Test func migrationPreservesTheOriginalPrivately() throws {
        let item = try installation(), original = try inode(item.legacy)
        let result = try install(item)
        try #require(result.status == 0, "\(result.said)")
        let recovery = try item.recovery()
        #expect(result.said.contains(recovery.lastPathComponent))
        #expect(try FileManager.default.attributesOfItem(atPath: recovery.path)[.posixPermissions] as? Int == 0o700)
        #expect(!FileManager.default.fileExists(atPath: item.legacy.path))
        #expect(try String(contentsOf: item.live.appendingPathComponent(item.agent), encoding: .utf8) == "candidate")
        let previous = recovery.appendingPathComponent("stage.app"), backup = recovery.appendingPathComponent("backup.app")
        #expect(try inode(previous) == original)
        #expect(try inode(backup) != original)
        #expect(FileManager.default.contentsEqual(atPath: previous.path, andPath: item.saved.path))
        #expect(FileManager.default.contentsEqual(atPath: backup.path, andPath: item.saved.path))
    }

    @Test func renewalExchangesWholeDirectories() throws {
        let item = try installation(updating: true), original = try inode(item.live)
        let result = try install(item)
        try #require(result.status == 0, "\(result.said)")
        let previous = try item.recovery().appendingPathComponent("stage.app")
        #expect(try inode(previous) == original)
        #expect(try inode(item.live) != original)
        #expect(try inode(item.live) != inode(item.checkout.candidate))
        #expect(FileManager.default.contentsEqual(atPath: previous.path, andPath: item.saved.path))
        #expect(FileManager.default.contentsEqual(atPath: item.live.path, andPath: item.checkout.candidate.path))
        #expect(!FileManager.default.fileExists(atPath: item.legacy.path))
    }

    @Test func incompatibleReaderRequirementBlocksRenewal() throws {
        let item = try installation(updating: true), original = try inode(item.live)
        try Data().write(to: item.checkout.home.root.appendingPathComponent("restrict-reader"))
        let result = try install(item)
        #expect(result.status != 0 && result.said.contains("Incompatible signing requirement"), "\(result.said)")
        #expect(try inode(item.live) == original)
        #expect(FileManager.default.contentsEqual(atPath: item.live.path, andPath: item.saved.path))
    }

    @Test func readerAppearingAfterStagingStopsExchange() throws {
        let item = try installation(updating: true), original = try inode(item.live)
        let ps = item.checkout.tools.appendingPathComponent("ps")
        let late = #"""
        stages=($HOME/Applications/.runir-recovery-*/stage.app(N))
        if (( ${#stages} )); then print '42 runir-reader /invented/runir-reader --window'; fi
        """#
        try Data((String(contentsOf: ps, encoding: .utf8) + late).utf8).write(to: ps)
        let result = try install(item)
        #expect(result.status != 0 && result.said.contains("reader"), "\(result.said)")
        #expect(try inode(item.live) == original)
        #expect(FileManager.default.contentsEqual(atPath: item.live.path, andPath: item.saved.path))
    }

    @Test func danglingDestinationBlocksMigrationBeforeStaging() throws {
        let item = try installation(), original = try inode(item.legacy), files = FileManager.default
        let missing = item.checkout.home.root.appendingPathComponent("missing")
        try files.createSymbolicLink(at: item.live, withDestinationURL: missing)
        let link = try inode(item.live)
        let result = try install(item)
        #expect(result.status != 0 && result.said.contains("Expected an absent path"), "\(result.said)")
        #expect(try inode(item.legacy) == original)
        #expect(files.contentsEqual(atPath: item.legacy.path, andPath: item.saved.path))
        #expect(try inode(item.live) == link)
        #expect(!files.fileExists(atPath: missing.path))
        let names = try files.contentsOfDirectory(atPath: item.apps.path)
        #expect(!names.contains { $0.hasPrefix(".runir-recovery-") })
    }

    @Test func wrongStagedReaderLeafStopsBeforeMigrationOrLaunch() throws {
        let item = try installation(), original = try inode(item.legacy), c = item.checkout
        try Data().write(to: c.home.root.appendingPathComponent("wrong-leaf"))
        let marker = c.home.root.appendingPathComponent("launched")
        try Data("#!/bin/sh\n: > '\(marker.path)'\n".utf8).write(to: c.candidate.appendingPathComponent(item.agent))
        let result = try install(item)
        #expect(result.status != 0 && result.said.contains("Signature verification failed for stage.app"), "\(result.said)")
        #expect(try inode(item.legacy) == original)
        #expect(FileManager.default.contentsEqual(atPath: item.legacy.path, andPath: item.saved.path))
        #expect(!FileManager.default.fileExists(atPath: item.live.path))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}
