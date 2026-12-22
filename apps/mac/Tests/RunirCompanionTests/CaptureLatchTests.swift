import Dispatch
import Foundation
import MinniCore
import Testing
import TestSupport
@testable import RunirCompanion

/// The safety latch: while it is on, the Capture screen cannot change the real capture settings or
/// delete real captured data. "Real" is stood in for by a temporary directory; no test touches the
/// actual data directory.
@Suite(.limited) struct CaptureLatchTests {
    /// Every way the type can write or forget.
    private static let operations: [(String, @Sendable (CaptureSettings) throws -> Void)] = [
        ("allow", { try $0.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow) }),
        ("deny", { try $0.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .deny) }),
        ("ask again", { try $0.resetDecision(bundleID: "dev.example.sketchpad") }),
        ("add site", { _ = try $0.addBlockedSite("wallet.example") }),
        ("remove site", { try $0.removeBlockedSite("bank.example") }),
        ("forget everything", { try $0.forget(ForgetRequest(target: .everything, start: 0, end: 1_000)) }),
        ("forget app", { try $0.forget(ForgetRequest(target: .app("Sketchpad"), start: 0, end: 1_000)) }),
        ("forget site", { try $0.forget(ForgetRequest(target: .site("bank.example"), start: 0, end: 1_000)) }),
        ("generic update", { _ = try $0.update { $0.excludedDomains.append("x.example") } }),
    ]

    @Test func theSwitchIsOnAndTheRealDirectoryIsViewOnly() {
        #expect(CaptureLatch.isOn, "removed only by the qualification contract")
        // Nothing is read or written: this only compares paths.
        #expect(CaptureSettings(directory: CaptureLatch.realDirectory).isViewOnly)
        #expect(CaptureSettings(directory: CaptureLatch.realDirectory.appendingPathComponent("../Minni/")).isViewOnly)
    }

    @Test func everyWriteAndForgetIsRefusedOnTheRealDirectory() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let settings = box.latched()
        let before = box.rawConfig
        #expect(settings.isViewOnly)
        for (name, run) in Self.operations {
            #expect(throws: CaptureSettingsError.viewOnly, "\(name)") { try run(settings) }
        }
        #expect(box.rawConfig == before, "the settings file is untouched")
        #expect(box.recorder.calls.isEmpty, "the store was never asked to forget")
    }

    @Test func rapidAndConcurrentInputGetsThroughNothing() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let settings = box.latched()
        let before = box.rawConfig
        let succeeded = LockedCounter()
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            let (_, run) = Self.operations[index % Self.operations.count]
            if (try? run(settings)) != nil { succeeded.increment() }
        }
        #expect(succeeded.value == 0)
        #expect(box.rawConfig == before)
        #expect(box.recorder.calls.isEmpty)
    }

    @Test func readingStillWorksWhileLatched() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let snapshot = box.latched().load()
        #expect(snapshot.config != nil && snapshot.perAppChoicesStarted)
        #expect(snapshot.blockedSites == ["bank.example"])
    }

    @Test func anyOtherDirectoryStaysFullyUsable() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("not-real-\(UUID().uuidString)")
        let settings = box.latched(real: elsewhere)
        #expect(!settings.isViewOnly)
        try settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow)
        _ = try settings.addBlockedSite("wallet.example")
        try settings.forget(ForgetRequest(target: .app("Sketchpad"), start: 0, end: 1_000))
        #expect(try box.loaded().appDecision(bundleID: "dev.example.sketchpad")?.decision == .allow)
        #expect(box.recorder.calls == [.app("Sketchpad", allSources: false, start: 0, end: 1_000)])
    }

    @Test func withTheSwitchOffTheRealDirectoryIsUsable() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let settings = CaptureSettings(directory: box.directory, openStore: { _ in box.recorder },
                                       realDirectory: box.directory, latched: false)
        #expect(!settings.isViewOnly)
        try settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .deny)
    }

    @Test func linksAndSpellingsOfTheRealDirectoryAreStillTheRealDirectory() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: box.directory)
        defer { try? FileManager.default.removeItem(at: link) }
        let before = box.rawConfig
        let spellings = [
            link,
            box.directory.appendingPathComponent("tokens/.."),
            URL(fileURLWithPath: box.directory.path.uppercased()),
            URL(fileURLWithPath: box.directory.path + "/"),
        ]
        for spelling in spellings {
            let recorder = box.recorder
            let settings = CaptureSettings(directory: spelling, openStore: { _ in recorder }, realDirectory: box.directory, latched: true)
            #expect(settings.isViewOnly, "\(spelling.path)")
            #expect(throws: CaptureSettingsError.viewOnly) { try settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow) }
        }
        #expect(box.rawConfig == before)
    }

    @MainActor @Test func theModelReportsViewOnlyAndChangesNothing() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let before = box.rawConfig
        let model = CaptureModel(settings: box.latched())
        #expect(model.isViewOnly)

        model.choose(.allow, bundleID: "dev.example.sketchpad", name: "Sketchpad")
        await model.settleSaved()
        #expect(model.pendingChange(for: .app("dev.example.sketchpad"))?.state == .failed(CaptureLatch.message), "shown, and never retried")
        model.askAgain(bundleID: "dev.example.sketchpad")
        model.newSite = "wallet.example"
        model.addSite()
        await model.settleSaved()
        #expect(model.pendingChange(for: .site("wallet.example"))?.state == .failed(CaptureLatch.message))
        model.removeSite("bank.example")
        model.forget(ForgetRequest(target: .everything, start: 0, end: 1_000), sentence: "Forget everything.")
        await model.settleSaved()
        if case .failed(let text) = model.forgetStatus { #expect(text.contains("view-only")) } else { Issue.record("a latched Forget must fail visibly") }

        #expect(box.rawConfig == before)
        #expect(box.recorder.calls.isEmpty)
    }

    /// A call that skips `CaptureSettings` would skip the latch, so nothing else in the target may
    /// write the settings file or call the store's forget functions.
    @Test func onlyCaptureSettingsWritesOrForgets() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RunirCompanion")
        let walker = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let file as URL in walker where file.pathExtension == "swift" && file.lastPathComponent != "CaptureSettings.swift" {
            scanned += 1
            let text = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }.joined(separator: "\n")
            for needle in [".write(to:", "forgetRange(", "forgetApp(", "forgetDomain(", "clearAll(", "retentionPurge(", "ConsumerRegistry(directory", "createFile(", "removeItem(", "updateConfig(", "loadConfig(", "EventStore(directory"] {
                #expect(!text.contains(needle), "\(file.lastPathComponent) uses \(needle) outside CaptureSettings")
            }
        }
        #expect(scanned > 10)
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
