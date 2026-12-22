import Foundation
import RunirTestRun

// Makes a test-run folder for the companion: `runir-test-data fill <folder> [--large]`, and adds to one:
// `runir-test-data grow <folder> <session records>`.
// Everything it writes is invented, and it only writes below <folder>, which for `fill` must be new or empty, for
// `grow` must have been made by `fill`, and must not touch the real activity store or the real capture agent's folder.

let arguments = Array(CommandLine.arguments.dropFirst())
func usage() -> Never {
    FileHandle.standardError.write(Data("usage: runir-test-data fill <folder> [--large]\n       runir-test-data grow <folder> <session records>\n".utf8))
    exit(2)
}
do {
    switch arguments.first {
    case "fill" where arguments.count == 2 || arguments.count == 3 && arguments[2] == "--large":
        let folder = try TestRunFolder.create(path: arguments[1])
        let summary = try TestRunFiller.fill(folder, plan: arguments.count == 3 ? .large : .init())
        // One line for each session source, so that a test run shows which sources it holds.
        let sources = ["  \(summary.sessionRecords) session records in \(summary.sessions) sessions of Claude Code"]
            + summary.otherSources.map { "  \($0.records) session records in \($0.sessions) sessions of \($0.name)" }
        print("""
        Made the test run in \(folder.root.path)
          \(summary.events) capture events from \(summary.apps) apps and \(summary.sites) sites, \
        on \(summary.daysWithActivity) days (\(summary.daysWithoutActivity) days without any)
        \(sources.joined(separator: "\n"))
          \(summary.readers) readers and \(summary.reads) reads in the access history
        Start it with:  open -n "<path to Rúnir.app>" --args --test-run \(folder.root.path)
        """)
    case "grow" where arguments.count == 3:
        guard let records = Int(arguments[2]), records > 0 else { usage() }
        try TestRunFiller.grow(try TestRunFolder.open(path: arguments[1]), records: records)
    default: usage()
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
