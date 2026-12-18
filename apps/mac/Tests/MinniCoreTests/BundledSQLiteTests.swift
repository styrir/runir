import CryptoKit
import CSQLite
import TestSupport
import XCTest

/// Forget is only as good as the SQLite it was tested on, and two copies on one file in one process can drop
/// each other's locks. So everything here runs on the copy in `Sources/CSQLite`.
final class BundledSQLiteTests: XCTestCase {
    private let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func text(_ path: String) throws -> String { try String(contentsOf: package.appendingPathComponent(path), encoding: .utf8) }

    func testTheSourceIsThePublishedOne() throws {
        let record = try text("Sources/CSQLite/README.md")
        for file in ["sqlite3.c", "include/sqlite3.h"] {
            let data = try Data(contentsOf: package.appendingPathComponent("Sources/CSQLite/\(file)"))
            let sum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            XCTAssertTrue(record.contains("| SHA-256 of `\(file)` | `\(sum)` |"), "\(file) is not the recorded one")
        }
        XCTAssertTrue(record.contains("| Version | \(SQLITE_VERSION) |"))
    }

    func testThisProcessRunsTheRecordedBuild() throws {
        var lines = ["sqlite \(String(cString: sqlite3_libversion()))", "source \(String(cString: sqlite3_sourceid()))"]
        var index: Int32 = 0
        while let option = sqlite3_compileoption_get(index) { lines.append("option " + String(cString: option)); index += 1 }
        let here = lines.filter { !$0.hasPrefix("option COMPILER=") }.joined(separator: "\n") + "\n"
        XCTAssertEqual(here, try text("Sources/CSQLite/BUILD.txt"))
    }

    func testEveryConnectionErasesWhatItDeletesUnlessToldOtherwise() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA secure_delete", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 1)
    }

    /// The lines of a source file that would bring in another copy. Looks at code and not at what a line says in quotes or
    /// in a comment, so neither hides an import nor looks like one.
    static func otherCopies(in text: String) -> [String] {
        let system = "SQLite" + "3", name = "sqlite" + "3"
        guard text.range(of: name, options: .caseInsensitive) != nil else { return [] }
        // Strings and comments first, in one pass from the left, so that a quote in a comment is no string.
        let quiet = #/"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|\/\*[\s\S]*?\*\/|\/\/[^\n]*/#
        let strings = text.matches(of: quiet).map { String($0.output) }.filter { $0.hasPrefix("\"") }
        let code = text.replacing(quiet) { $0.output.hasPrefix("\"") ? "\"\"" : " " }
        var found = code.split(separator: "\n").map(String.init).filter { line in
            line.contains(try! Regex("\\bimport\\s+(?:(?:struct|class|enum|protocol|typealias|func|let|var)\\s+)?\(system)\\b"))
                || line.contains(try! Regex("#\\s*(?:include|import)\\s*<\(name)(?:ext)?\\.h>"))
                || line.contains(try! Regex("-l\(name)\\b"))
        }
        // Linked by name in a manifest or a module map, or loaded at run time.
        found += strings.filter { $0 == "\"\(name)\"" || $0.contains("lib\(name)") || $0.contains("-l\(name)") }
        return found
    }

    func testTheSourceScanSeesEveryWayIn() {
        let system = "SQLite" + "3", name = "sqlite" + "3"
        for line in ["import \(system)", "import \(system) // \"the system module\"", "@preconcurrency import \(system)", "import Foundation; import \(system)", "  @_implementationOnly import  \(system)",
                     "import func \(system).sqlite3_open", "let a = \"x\"; import \(system)", "#include <\(name).h>", "  # include <\(name).h> /* \" */", "#import <\(name)ext.h>",
                     ".linkedLibrary(\"\(name)\")", ".unsafeFlags([\"-l\(name)\"])", "link \"\(name)\"", "dlopen(\"/usr/lib/lib\(name).dylib\", 2)", "/* \" */ import \(system)"] {
            XCTAssertEqual(Self.otherCopies(in: "let before = 1\n\(line)\nlet after = 2").count, 1, line)
        }
        for line in ["import CSQLite", "// import \(system)", "/* import \(system) */", "let needles = [\"import \(system)\", \"\(name)_\"]", "#include \"\(name).h\"", "\(name)_open(path, &db)", "let import\(system) = 1"] {
            XCTAssertEqual(Self.otherCopies(in: line), [], line)
        }
    }

    func testNoSourceFileNamesAnotherSQLite() throws {
        // This one loads the system's on purpose, to play an older agent. This file has the samples above.
        let exceptions = ["Tests/SystemSQLite/main.c", "Tests/MinniCoreTests/BundledSQLiteTests.swift"]
        var scanned: [String: Int] = [:]
        for folder in ["Sources", "Tests"] {
            for path in try FileManager.default.subpathsOfDirectory(atPath: package.appendingPathComponent(folder).path).map({ "\(folder)/\($0)" }) {
                let file = URL(fileURLWithPath: path)
                // Every kind that a compiler or the package manager reads.
                guard ["swift", "c", "h", "m", "mm", "cc", "cpp", "hpp", "modulemap", "xcconfig"].contains(file.pathExtension),
                      !path.hasPrefix("Sources/CSQLite/"), !exceptions.contains(path) else { continue }
                scanned[file.pathExtension, default: 0] += 1
                XCTAssertEqual(Self.otherCopies(in: try text(path)), [], path)
            }
        }
        XCTAssertEqual(Self.otherCopies(in: try text("Package.swift")), [])
        XCTAssertGreaterThan(scanned["swift"] ?? 0, 150)
        XCTAssertGreaterThan(scanned["c"] ?? 0, 1)
    }

    /// Every program and test bundle that the package makes, by its own account, and every other one that was built.
    private func programs() throws -> [URL] {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let manifest = try text("Package.swift")
        func names(_ kind: String) -> [String] {
            manifest.matches(of: try! Regex("\\.\(kind)\\(\\s*name:\\s*\"([^\"]+)\"", as: (Substring, Substring).self)).map { String($0.output.1) }
        }
        func bundled(_ name: String) -> URL { products.appendingPathComponent("\(name).xctest/Contents/MacOS/\(name)") }
        // A target can make a program of another name.
        let renamed = Dictionary(manifest.matches(of: #/\.executable\(\s*name:\s*"([^"]+)"\s*,\s*targets:\s*\[\s*"([^"]+)"/#).map { (String($0.output.2), String($0.output.1)) }, uniquingKeysWith: { $1 })
        var found = Set(names("executableTarget").map { products.appendingPathComponent(renamed[$0] ?? $0).path })
        XCTAssertGreaterThanOrEqual(found.count, 5)
        let tests = names("testTarget").map { bundled($0).path }
        XCTAssertGreaterThanOrEqual(tests.count, 4)
        found.formUnion(tests)
        for path in found { XCTAssertTrue(FileManager.default.isExecutableFile(atPath: path), "\(path) was not built, so it is not checked") }
        for item in try FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: [.isRegularFileKey]) {
            let program = item.pathExtension == "xctest" ? bundled(item.deletingPathExtension().lastPathComponent) : item
            let isFile = try item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            guard item.pathExtension == "xctest" || isFile && ["", "dylib"].contains(item.pathExtension),
                  let start = try? FileHandle(forReadingFrom: program).read(upToCount: 4), [[0xcf, 0xfa, 0xed, 0xfe], [0xca, 0xfe, 0xba, 0xbe]].contains(Array(start)) else { continue }
            found.insert(program.path)
        }
        return found.sorted().map { URL(fileURLWithPath: $0) }
    }

    /// As they were built, through the same check the app builds use.
    func testNoProgramLinksAnotherSQLite() throws {
        let programs = try programs(), products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        XCTAssertEqual(try check(programs.map(\.path)), 0)
        XCTAssertEqual(try check(["--smoke"] + ["minni", "runir-reader"].map { products.appendingPathComponent($0).path }), 0)
        // And the check can fail.
        let other = try temporary(self).appendingPathComponent("other")
        let compiler = childProcess(), source = Pipe()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compiler.arguments = ["-w", "-x", "c", "-", "-lsqlite" + "3", "-o", other.path]
        compiler.standardInput = source
        try compiler.run()
        try source.fileHandleForWriting.write(contentsOf: Data("int sqlite3_libversion_number(void); int main(void) { return sqlite3_libversion_number() == 0; }".utf8))
        try source.fileHandleForWriting.close()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        XCTAssertNotEqual(try check([other.path]), 0)
    }

    private func check(_ arguments: [String]) throws -> Int32 {
        let process = childProcess()
        process.environment?["MINNI_DATA_DIR"] = NSTemporaryDirectory() + "unused"
        process.executableURL = package.appendingPathComponent("scripts/check-sqlite.sh")
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus != 0 { print(said) }
        return process.terminationStatus
    }
}
