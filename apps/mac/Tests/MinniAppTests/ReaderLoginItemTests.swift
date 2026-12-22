import AppKit
import Foundation
import MinniCore
import os
import RunirReaderLink
import ServiceManagement
import Testing
import TestSupport
@testable import MinniApp

/// macOS's service as SMAppService.h describes it, for an invented reader that answers in a temporary folder.
private final class LoginItemStandIn: LoginItem {
    private struct Held {
        var status = SMAppService.Status.notFound // What macOS says of an agent it never heard of.
        var looks = 0
        var calls: [String] = []
        var refusals: [NSError] = []
        var reader: ReaderSubscription?
    }
    private let held = OSAllocatedUnfairLock(initialState: Held())
    private let folder: URL

    init(folder: URL, refusals: [NSError] = []) {
        self.folder = folder
        held.withLock { $0.refusals = refusals }
    }

    var status: SMAppService.Status { held.withLock { $0.looks += 1; return $0.status } }
    var looks: Int { held.withLock { $0.looks } }
    var calls: [String] { held.withLock { $0.calls } }

    func register() throws {
        try held.withLock {
            $0.calls.append("register")
            if !$0.refusals.isEmpty {
                let refusal = $0.refusals.removeFirst()
                if refusal.code == kSMErrorLaunchDeniedByUser { $0.status = .requiresApproval }
                throw refusal
            }
            $0.status = .enabled
            $0.reader = try ReaderLink(directory: folder).answerLoginPings(programMark: 0xba7816bf) // SHA-256 of "abc"
        }
    }

    /// The job goes without this app: `.notFound` as after macOS's login items were reset.
    func lose(leaving status: SMAppService.Status) { held.withLock { $0.status = status; $0.reader = nil } }

    /// The owner allows the reader in System Settings, and macOS starts it.
    @concurrent func allow() async throws {
        try held.withLock {
            $0.status = .enabled
            $0.reader = try ReaderLink(directory: folder).answerLoginPings(programMark: 0xba7816bf)
        }
    }

    func unregister(completionHandler: @escaping @Sendable (Error?) -> Void) {
        let registered = held.withLock {
            $0.calls.append("unregister")
            $0.reader = nil
            defer { if $0.status != .notFound { $0.status = .notRegistered } }
            return $0.status == .enabled || $0.status == .requiresApproval
        }
        completionHandler(registered ? nil : NSError(domain: "SMAppServiceErrorDomain", code: kSMErrorJobNotFound))
    }
}

@Suite(.limited) struct ReaderLoginItemTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let kept = MemoryDefaults()

    private func controller(_ app: URL, item: LoginItemStandIn) -> BackgroundReading {
        BackgroundReading(service: RegisteredReader(item: item, folder: root.appending(path: "Activity")), defaults: kept,
                          app: app, isAdHoc: false, usesDefaultFolder: true)
    }

    @Test @MainActor func withoutABundledJobLaunchAndMenuLeavePendingOffAlone() async throws {
        removedAfterTest(root)
        let agent = MinniApplication(), menu = NSMenu()
        agent.bundleURL = root.appending(path: "Applications/Capture.app")
        try FileManager.default.createDirectory(at: agent.bundleURL.appending(path: "Contents"), withIntermediateDirectories: true)
        agent.directory = root.appending(path: "Capture")
        agent.defaults = kept
        agent.menuAccess = { (true, true, false) }
        kept.set(false, forKey: "backgroundReading")
        kept.set(["plist": Data([1])], forKey: "verifiedReader")
        let folder = root.appending(path: "Activity")
        let item = LoginItemStandIn(folder: folder)
        item.lose(leaving: .enabled)
        await agent.startReader { controller($0, item: item) }
        await agent.readerSwitch.waitUntilIdle()
        agent.menuNeedsUpdate(menu)
        await agent.readerSwitch.waitUntilIdle()
        #expect(item.looks == 0 && item.calls.isEmpty)
        #expect(kept.object(forKey: "backgroundReading") as? Bool == false)
        #expect(kept.dictionary(forKey: "verifiedReader")?["plist"] as? Data == Data([1]))
        #expect(menu.item(withTitle: ReaderSwitchPresentation.title)?.isEnabled == false)
        #expect(ReaderSwitchRecord.load(from: kept)?.line == "Not available in this build")
    }

    /// The switch as the menu has it, over the adapter, in an installed app with an invented reader.
    @MainActor private func readerSwitch(refusals: [NSError] = []) throws -> (ReaderSwitch, LoginItemStandIn) {
        removedAfterTest(root)
        let app = root.appending(path: "Applications/Capture.app"), folder = root.appending(path: "Activity")
        try installReaderFiles(in: app)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: folder.appending(path: "activity.reader").path, contents: nil,
                                               attributes: [.posixPermissions: 0o600]))
        let item = LoginItemStandIn(folder: folder, refusals: refusals)
        return (launch(item), item)
    }

    /// The app started again: the job is as macOS has it, and of the preferences only the choice, if any, is left.
    @MainActor private func launch(_ item: LoginItemStandIn, savedOn: Bool = false) -> ReaderSwitch {
        let defaults = MemoryDefaults()
        if savedOn { defaults.set(true, forKey: "backgroundReading") }
        return ReaderSwitch(controller: BackgroundReading(
            service: RegisteredReader(item: item, folder: root.appending(path: "Activity")), defaults: defaults,
            app: root.appending(path: "Applications/Capture.app"), isAdHoc: false, usesDefaultFolder: true,
            applications: root.appending(path: "Applications"), interval: .milliseconds(250)))
    }

    @Test @MainActor func onRegistersAndIsShownOnceTheReaderItselfAnswersAndOffRemovesIt() async throws {
        let (reader, item) = try readerSwitch()
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, line: "On · verified: the reader started at login answers"))
        #expect(item.status == .enabled)
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(line: "Off"))
        #expect(item.calls == ["register", "unregister"])
    }

    /// Pressing the switch closes the menu, so the owner reads the answer only after opening it again.
    @Test @MainActor func aRefusalSaysMacOSsOwnReasonAlsoWhenTheMenuIsOpenedAgain() async throws {
        let refusal = NSError(domain: "SMAppServiceErrorDomain", code: kSMErrorInvalidSignature)
        let (reader, _) = try readerSwitch(refusals: [refusal, refusal])
        reader.toggle()
        await reader.waitUntilIdle()
        let refused = ReaderSwitchPresentation(checked: true, line: "Not reading: macOS refused the reader, because it does not accept how this app is signed (error 3)",
                                               button: .repair)
        #expect(reader.presentation == refused)
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == refused)
    }

    /// After an app was rebuilt in place, macOS can keep a record of the old one and refuse the new one until that is removed.
    @Test @MainActor func aRecordLeftByAnEarlierBuildIsRemovedAndRegistrationTriedOnceMore() async throws {
        let stale = NSError(domain: "SMAppServiceErrorDomain", code: 1)
        let (reader, item) = try readerSwitch(refusals: [stale])
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation.line == "On · verified: the reader started at login answers")
        #expect(item.calls == ["register", "unregister", "register"])
    }

    @Test @MainActor func approvalIsAskedForInPlainWordsAndOnceGivenTheNextLookSeesTheReader() async throws {
        let (reader, item) = try readerSwitch(refusals: [NSError(domain: "SMAppServiceErrorDomain", code: kSMErrorLaunchDeniedByUser)])
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true,
            line: "Not reading yet: macOS needs your approval. Allow it in System Settings, under Login Items", button: .openLoginItems))
        try await item.allow()
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation.line == "On · verified: the reader started at login answers")
        #expect(item.calls == ["register"])
    }

    @Test @MainActor func aReaderThatCannotBeFoundIsSaidSoInPlainWords() async throws {
        let (reader, item) = try readerSwitch()
        reader.toggle()
        await reader.waitUntilIdle()
        item.lose(leaving: .notFound)
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true,
            line: "Not reading: macOS can’t find the reader. Press Repair to register it again", button: .repair))
        try FileManager.default.removeItem(at: root.appending(path: "Applications/Capture.app/Contents/Library/LaunchAgents"))
        reader.press(.repair)
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true,
            line: "The reader in this app is missing or can’t be read. Install the app again"))
        #expect(item.calls == ["register"], "Nothing is registered without its list")
    }

    @Test @MainActor func aReaderThatMacOSHasOnIsShownOnWithoutASavedChoiceAndCanBeTurnedOff() async throws {
        let (first, item) = try readerSwitch()
        first.toggle()
        await first.waitUntilIdle()
        let reader = launch(item)
        reader.start()
        await reader.waitUntilIdle()
        let on = ReaderSwitchPresentation(checked: true,
            line: "On in macOS, though this app has no record of turning it on. Press the switch to turn it off")
        #expect(reader.presentation == on)
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == on)
        #expect(item.calls == ["register"], "A look changes nothing")
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(line: "Off"))
        #expect(item.calls == ["register", "unregister"])
    }

    @Test @MainActor func approvalGivenAfterARestartIsNotCalledAChange() async throws {
        let (first, item) = try readerSwitch(refusals: [NSError(domain: "SMAppServiceErrorDomain", code: kSMErrorLaunchDeniedByUser)])
        first.toggle()
        await first.waitUntilIdle()
        let reader = launch(item, savedOn: true)
        reader.start()
        await reader.waitUntilIdle()
        try await item.allow()
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true,
            line: "On in macOS, but this app has not verified the reader yet. Press Repair to do it", button: .repair))
        #expect(item.calls == ["register"], "A look registers nothing")
    }

    @Test @MainActor func aJobThatIsNoLongerRegisteredIsNotShownAsOnAndALookDoesNotRegisterIt() async throws {
        let (reader, item) = try readerSwitch()
        reader.toggle()
        await reader.waitUntilIdle()
        item.lose(leaving: .notRegistered)
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true,
            line: "Not reading: the reader is not registered with macOS. Press Repair to register it", button: .repair))
        #expect(item.calls == ["register"])
    }

    @Test func standaloneBuildRejectsInstallation() throws {
        let build = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../scripts/build-app.sh").standardizedFileURL
        let child = childProcess()
        child.executableURL = build
        child.arguments = ["--install"]
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        child.standardError = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()
        #expect(child.terminationStatus == 2)
    }

    /// No call to macOS's service here: a controller is only made, never asked.
    @Test func onlyAnOrdinaryLaunchOfAReallySignedAppGetsTheSwitch() async throws {
        func available(_ app: URL, _ arguments: [String] = []) async -> Bool {
            await BackgroundReading.forLaunch(of: app, arguments: ["MinniApp"] + arguments, usesDefaultFolder: true,
                                              defaults: MemoryDefaults()) != nil
        }
        removedAfterTest(root)
        let adHoc = root.appending(path: "AdHoc.app"), signed = URL(filePath: "/System/Applications/Calculator.app")
        try FileManager.default.createDirectory(at: adHoc.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: adHoc.appending(path: "Contents/MacOS/AdHoc"))
        let info = ["CFBundleExecutable": "AdHoc", "CFBundleIdentifier": "example.adhoc", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: adHoc.appending(path: "Contents/Info.plist"))
        let codesign = childProcess()
        codesign.executableURL = URL(filePath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", adHoc.path]
        try codesign.run()
        codesign.waitUntilExit()
        #expect(codesign.terminationStatus == 0)

        #expect(await available(signed))
        #expect(await !available(adHoc))
        #expect(await !available(signed, ["--test-run", "/a/folder"]))
    }
}
