import Foundation
import RunirHarness

// swift run runir-harness accept <scenario>

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 2, arguments[0] == "accept" else {
    FileHandle.standardError.write(Data("""
        usage: runir-harness accept <source>/<era>/<scenario>

        Writes expected.json of that one scenario, if every other check of its source passes,
        and prints what changed. Review it like code.

        """.utf8))
    exit(64)
}
do {
    let changes = try Accept.accept(arguments[1])
    print(changes.isEmpty ? "Nothing changed." : changes.joined(separator: "\n"))
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
