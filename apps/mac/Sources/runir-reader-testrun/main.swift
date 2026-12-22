import Darwin
import Foundation
import RunirReader
import RunirReaderLink
import RunirTestRun

// The reader on a folder made by scripts/make-test-run-folder.sh, and on no other. It always ends with the program
// that started it, so a test or script that crashes leaves none behind.
//
// --minute makes the schedule's minute shorter. --deaf loses every file event.

var arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--build-smoke"] { ReaderProgram.printBuild() }
var origin = ReaderOrigin.test, minute = Duration.seconds(60), hearsChanges = true
if let name = arguments.first, let named = ["--login": ReaderOrigin.login, "--window": .window][name] {
    origin = named
    arguments.removeFirst()
}
if arguments.count > 1, arguments[0] == "--minute", let milliseconds = Int(arguments[1]), milliseconds > 0 {
    minute = .milliseconds(milliseconds)
    arguments.removeFirst(2)
}
if arguments.first == "--deaf" {
    hearsChanges = false
    arguments.removeFirst()
}
guard arguments.count == 2, arguments[0] == "--test-run" else {
    let usage = "usage: runir-reader-testrun [--login | --window] [--minute <milliseconds>] [--deaf] --test-run <folder>\n"
    FileHandle.standardError.write(Data(usage.utf8))
    exit(64)
}
do {
    let folder = try TestRunFolder.open(path: arguments[1])
    let sessions = ReaderSessions(in: folder.root, claude: folder.claudeSessions, codex: folder.codexSessions, pi: folder.piSessions,
                                  grok: folder.grokSessions)
    ReaderProgram.run(folder: folder.activity, sessions: sessions, startedBy: origin, endsWithParent: true,
                      minute: minute, hearsChanges: hearsChanges)
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
