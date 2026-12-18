import Darwin
import Foundation
import RunirReader

// Reads the owner's session files into the owner's activity store. No argument names a folder: anything else,
// tests included, uses runir-reader-testrun.

switch Array(CommandLine.arguments.dropFirst()) {
case ["--build-smoke"]: ReaderProgram.printBuild()
case ["--login"]: ReaderProgram.run(startedBy: .login, endsWithParent: false)
case ["--window"]: ReaderProgram.run(startedBy: .window, endsWithParent: true)
default:
    FileHandle.standardError.write(Data("usage: runir-reader --login | --window\n".utf8))
    exit(64)
}
