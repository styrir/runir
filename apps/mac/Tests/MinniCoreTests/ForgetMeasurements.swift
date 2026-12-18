import Foundation
import TestSupport
import XCTest
@testable import MinniCore

/// What a Forget costs on large invented stores, with a capture every 20 ms beside it. Off unless asked for:
///
///     swift build --disable-sandbox -c release --product store-helper
///     RUNIR_FORGET_SIZES=174,1024,4096 RUNIR_TEST_LIMIT_SECONDS=7200 swift test --disable-sandbox --filter ForgetMeasurements
///
/// Sizes are megabytes. It needs about three times the largest in free disk space and checks every result: nothing
/// forgotten is left in any file and no capture is lost.
final class ForgetMeasurements: XCTestCase {
    private func run(_ arguments: [String]) throws -> String {
        let process = childProcess(), output = Pipe()
        let release = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/release/store-helper")
        process.executableURL = release
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
        return said.trimmingCharacters(in: .newlines)
    }

    func testLargeStores() throws {
        guard let sizes = ProcessInfo.processInfo.environment["RUNIR_FORGET_SIZES"] else { throw XCTSkip("Set RUNIR_FORGET_SIZES, see above") }
        for megabytes in sizes.split(separator: ",").compactMap({ Int($0) }) {
            let words = megabytes < 600 ? 700 : 110, root = try temporary(self), template = root.appendingPathComponent("template")
            try FileManager.default.createDirectory(at: template, withIntermediateDirectories: false)
            try JSONEncoder().encode(MinniConfig(appDecisions: nil)).write(to: template.appendingPathComponent("config.json"))
            var load = [0.0]
            getloadavg(&load, 1)
            print("MEASURED at load \(Int(load[0]))")
            print("MEASURED \(megabytes) MB: \(try run(["fill", template.path, "\(megabytes)", "\(words)"])) rows of \(words) words")
            let folder = root.appendingPathComponent("store")
            XCTAssertEqual(try Self.places(of: "xqvfive", under: template).count, 1, "the test can see the words")
            XCTAssertEqual(try Self.places(of: "xqvseven", under: template).count, 1)
            for what in [["five"], ["clean", "five"], ["seventh"], ["nothing"]] {
                try? FileManager.default.removeItem(at: folder)
                XCTAssertEqual(clonefile(template.path, folder.path, 0), 0)
                // The second five are forgotten from a store that was cleaned before.
                for step in what {
                    let agent = try Helper(["capture", folder.path, "live", "20"])
                    print("MEASURED \(megabytes) MB, \(what.joined(separator: " then ")): \(try run(["measure", folder.path, step]))")
                    let captured = agent.finish().numbers
                    print("MEASURED    captures \(Int(captured.first ?? -1)), failed \(Int(captured.dropFirst().first ?? -1)), longest wait \(String(format: "%.3f", captured.last ?? -1)) s")
                    XCTAssertEqual(captured.dropFirst().first, 0)
                    XCTAssertLessThan(captured.last ?? 99, 2)
                    XCTAssertEqual(try EventStore(directory: folder).capturedCount(app: "dev.live", start: 0, end: .max), Int(captured.first ?? -1))
                    // Between two steps the same ids would be taken again.
                    if what.count > 1, step != what.last { _ = try EventStore(directory: folder).forgetApp("dev.live") }
                }
                if let app = ["five": "five", "seventh": "app2"][what.last!] {
                    for name in ["App \(app)", "dev.\(app)", "\(app).example", app == "five" ? "xqvfive" : "xqvseven"] { XCTAssertEqual(try Self.places(of: name, under: folder), [], name) }
                }
                let start = Date()
                XCTAssertNil(try soundness(folder.appendingPathComponent("minni.sqlite")))
                print("MEASURED    SQLite's checks of the result pass, \(Int(Date().timeIntervalSince(start))) s")
            }
            try FileManager.default.removeItem(at: root)
        }
    }

    /// Only the largest of the sizes.
    func testOpeningALargeStoreThatIsNotFinished() throws {
        guard let sizes = ProcessInfo.processInfo.environment["RUNIR_FORGET_SIZES"] else { throw XCTSkip("Set RUNIR_FORGET_SIZES, see above") }
        let megabytes = sizes.split(separator: ",").compactMap { Int($0) }.max() ?? 174, folder = try temporaryBeforeConsent(self)
        _ = try run(["fill", folder.path, "\(megabytes)", "110"])
        XCTAssertTrue(try Helper(["forget", folder.path, "dev.app2", "step", "clear", "2"]).finish().wasKilled)
        let opened = try run(["open", folder.path])
        print("MEASURED \(megabytes) MB, killed while clearing: \(opened)")
        XCTAssertTrue(opened.hasSuffix("unfinished yes") && opened.hasPrefix("opened in 0.0"), opened)
        let start = Date(), store = try EventStore(directory: folder)
        try waitUntilFinished(store)
        print("MEASURED    finished by the next writer in \(Int(Date().timeIntervalSince(start))) s")
        XCTAssertEqual(try Self.places(of: "xqvseven", under: folder), [])
    }

    private static func places(of text: String, under folder: URL) throws -> [String] {
        let grep = childProcess(), output = Pipe()
        grep.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        grep.arguments = ["-rlaF", "--", text, folder.path]
        grep.environment?["LC_ALL"] = "C"
        grep.standardOutput = output
        try grep.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        grep.waitUntilExit()
        return said.split(separator: "\n").map(String.init)
    }
}
