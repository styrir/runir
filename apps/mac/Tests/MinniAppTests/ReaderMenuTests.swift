import AppKit
import Foundation
import ServiceManagement
import MinniCore
import Testing
import TestSupport
@testable import MinniApp

/// macOS answers every removal with an error: the job stays registered and keeps answering.
private actor RefusesRemoval: BackgroundReadingService {
    var status: SMAppService.Status = .notRegistered
    var changes: [String] = []
    func register() { changes.append("register"); status = .enabled }
    func unregister(completion: @escaping @Sendable (Error?) -> Void) {
        changes.append("unregister")
        completion(NSError(domain: "SMAppServiceErrorDomain", code: kSMErrorInternalFailure))
    }
    /// The owner turns the reader off in System Settings.
    func revoke() { status = .requiresApproval }
    func sample() -> (programMark: UInt32?, loginAnswered: ContinuousClock.Instant?) { (0xba7816bf, .now) }
}

/// A job that macOS already has on. A status reply can be held back, and so can the answer to the first removal.
private actor SlowJob: BackgroundReadingService {
    private(set) var changes: [String] = []
    private(set) var now = SMAppService.Status.enabled
    private var holdsReply = false
    private var reply: CheckedContinuation<Void, Never>?
    private var answer: (@Sendable (Error?) -> Void)?
    private let answersLate: Bool
    init(answersLate: Bool = false) { self.answersLate = answersLate }

    var status: SMAppService.Status {
        get async {
            if holdsReply {
                holdsReply = false
                await withCheckedContinuation { reply = $0 }
            }
            return now
        }
    }
    func holdNextReply() { holdsReply = true }
    var isHoldingReply: Bool { reply != nil }
    func releaseReply() { reply?.resume(); reply = nil }

    func register() { changes.append("register"); now = .enabled }
    func unregister(completion: @escaping @Sendable (Error?) -> Void) {
        changes.append("unregister")
        now = .notRegistered
        if answersLate, answer == nil { answer = completion } else { completion(nil) }
    }
    func enableFromOutside() { now = .enabled }
    func answerAtLast() { answer?(nil) }
    func sample() -> (programMark: UInt32?, loginAnswered: ContinuousClock.Instant?) { (0xba7816bf, .now) }
}

@Suite(.limited)
struct ReaderMenuTests {
    @MainActor private func menuAgent() -> MinniApplication {
        let agent = MinniApplication()
        agent.directory = applications.appending(path: "Capture")
        agent.defaults = defaults
        agent.bundleURL = app
        agent.menuAccess = { (true, true, false) }
        return agent
    }

    @Test @MainActor func theRuneMenuOpensOnlyItsOwnWindowAndKeepsTheCaptureLabel() throws {
        let agent = menuAgent()
        let button = NSButton(), menu = NSMenu(), rune = NSImage(size: NSSize(width: 10, height: 18))
        var requests: [URL] = []
        agent.launchWindow = { url, configuration, done in
            #expect(!configuration.allowsRunningApplicationSubstitution)
            requests.append(url)
            done(nil)
        }
        agent.attach(menu, button: button, rune: rune)
        agent.menuNeedsUpdate(menu)
        #expect(button.image === rune && rune.isTemplate)
        #expect(button.accessibilityLabel() == "Rúnir, not capturing · mac is inactive")
        let open = try #require(menu.item(withTitle: "Open Rúnir"))
        _ = open.target?.perform(open.action!, with: open)
        #expect(requests == [app.appending(path: "Contents/Helpers/Rúnir.app")])
    }

    @Test @MainActor func pressesDuringAndAfterOpeningBringOneWindowForward() throws {
        let agent = menuAgent(), menu = NSMenu()
        var launches: [URL] = [], raised: [URL] = []
        var running: URL?
        var finish: (@MainActor (String?) -> Void)?
        agent.launchWindow = { url, configuration, done in
            if running == url, !configuration.createsNewApplicationInstance {
                if configuration.activates { raised.append(url) }
                done(nil)
            } else {
                launches.append(url)
                finish = done
            }
        }
        agent.menuNeedsUpdate(menu)
        let open = try #require(menu.item(withTitle: "Open Rúnir"))
        func press() { _ = open.target?.perform(open.action!, with: open) }
        press()
        press()
        running = launches.first
        finish?(nil)
        press()
        let child = app.appending(path: "Contents/Helpers/Rúnir.app")
        #expect(launches == [child])
        #expect(raised == [child])
    }

    @Test @MainActor func launchingStaysInTheMenuAndReopeningRequestsTheWindow() {
        let agent = menuAgent(), button = NSButton()
        var requests: [URL] = []
        agent.startServices = { _, _ in button }
        agent.launchWindow = { url, _, done in requests.append(url); done(nil) }
        let delegate: any NSApplicationDelegate = agent
        delegate.applicationDidFinishLaunching?(Notification(name: NSApplication.didFinishLaunchingNotification))
        #expect(button.accessibilityLabel()?.hasPrefix("Rúnir, ") == true)
        #expect(requests.isEmpty)
        let handledByDefault = delegate.applicationShouldHandleReopen?(.shared, hasVisibleWindows: true)
        #expect(handledByDefault == false)
        #expect(requests == [app.appending(path: "Contents/Helpers/Rúnir.app")])
    }

    private let service = StandIn()
    private let defaults = MemoryDefaults()
    private let applications = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var app: URL { applications.appending(path: "Capture.app") }

    private func installed() throws {
        removedAfterTest(applications)
        try installReaderFiles(in: app)
    }

    private func controller(adHoc: Bool = false, defaultFolder: Bool = true, at location: URL? = nil,
                            timeout: Duration = .seconds(10), interval: Duration = .zero,
                            using other: (any BackgroundReadingService)? = nil) -> BackgroundReading {
        BackgroundReading(service: other ?? service, defaults: defaults, app: location ?? app, isAdHoc: adHoc,
                          usesDefaultFolder: defaultFolder, applications: applications, interval: interval, removalTimeout: timeout)
    }

    @Test @MainActor func turningOnShowsWhatWasVerified() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller())
        var remembered: [String] = []
        reader.remember = { remembered.append($0) }
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, enabled: true,
            line: "On · verified: the reader started at login answers", button: nil))
        #expect(remembered == ["On · verified: the reader started at login answers"], "Only the settled line is kept")
    }

    @Test @MainActor func onPressedWhileOffIsFinishingWaitsForMacOSThenTurnsOn() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller(timeout: .zero), settleAttempts: 0)
        reader.toggle()
        await reader.waitUntilIdle()
        await service.loseCallback()
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: false, enabled: true, line: "Off"))

        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation.checked, "The choice is kept while macOS finishes")
        #expect(reader.presentation.line == "Waiting for macOS to finish turning off; it will turn on after")
        #expect(await service.changes == ["register", "unregister"], "Nothing is registered around the unfinished removal")

        // The controller hears of the callback on a task of its own; a look at the next opening finds it.
        await service.deliverLateCallback()
        for _ in 0..<200 where !reader.presentation.line.hasPrefix("On") {
            reader.menuOpened()
            await reader.waitUntilIdle()
        }
        #expect(reader.presentation.line == "On · verified: the reader started at login answers")
        #expect(await service.changes == ["register", "unregister", "register"])
    }

    @Test(arguments: [
        ("adHoc", "Can’t turn on: this build is signed for testing only (ad hoc), and macOS won’t start it at login"),
        ("otherFolder", "Can’t turn on: this app uses a data folder other than the standard one"),
        ("outside", "Can’t turn on: this app is not in the Applications folder. Move it there to read in the background"),
    ]) @MainActor func refusalsSayWhyAndLeaveTheSwitchOff(reason: String, line: String) async throws {
        try installed()
        let outside = removedAfterTest(applications.appendingPathExtension("copy").appendingPathExtension("app"))
        try installReaderFiles(in: outside)
        let reader = ReaderSwitch(controller: controller(adHoc: reason == "adHoc", defaultFolder: reason != "otherFolder",
                                                         at: reason == "outside" ? outside : nil))
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: false, enabled: true, line: line))
        #expect(await service.changes.isEmpty)
    }

    @Test @MainActor func aChangedInstallationIsFoundWhenTheMenuOpensAndRepairedOnRequest() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller())
        reader.toggle()
        await reader.waitUntilIdle()
        try Data("two".utf8).write(to: app.appending(path: "Contents/Library/LaunchAgents/com.styrir.runir.reader.plist"))
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, enabled: true,
            line: "On, but the installed reader changed since it was verified", button: .repair))
        #expect(await service.changes == ["register"], "Opening the menu only looks")
        reader.press(.repair)
        await reader.waitUntilIdle()
        #expect(reader.presentation.button == nil)
        #expect(await service.changes == ["register", "unregister", "register"])
    }

    @Test @MainActor func approvalTakenAwayOffersLoginItemsAndNeverRegistersAround() async throws {
        try installed()
        var opened = 0
        let first = ReaderSwitch(controller: controller())
        first.toggle()
        await first.waitUntilIdle()
        await service.setSilent(true)
        await service.revokeOnRemoval()
        let reader = ReaderSwitch(controller: controller(), openLoginItems: { opened += 1 })
        reader.start()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, enabled: true,
            line: "Not reading yet: macOS needs your approval. Allow it in System Settings, under Login Items", button: .openLoginItems))
        reader.press(.openLoginItems)
        #expect(opened == 1)
        #expect(await service.changes == ["register", "unregister"])
    }

    @Test @MainActor func theMainThreadStaysFreeWhileTheServiceWorksAndOffStillWorks() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller())
        let inside = await service.pauseRegistration()
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        reader.toggle()
        for await _ in inside { break }
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, enabled: true,
            line: "Working… this can take up to half a minute"))
        reader.toggle()
        #expect(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start < 100_000_000)
        await service.resumeRegistration()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: false, enabled: true, line: "Off"))
        #expect(await service.changes == ["register", "unregister"])
    }

    @Test @MainActor func menuRowsShowTheSwitchTheLineAndTheButton() {
        let target = NSObject()
        func rows(_ presentation: ReaderSwitchPresentation) -> [(String, NSControl.StateValue, Bool, Bool)] {
            presentation.menuItems(target: target, toggle: #selector(NSObject.copy), button: #selector(NSObject.mutableCopy))
                .map { ($0.title, $0.state, $0.isEnabled, $0.action != nil) }
        }
        let title = "Read session history in the background"
        let repair = rows(ReaderSwitchPresentation(.needsRepair, on: true))
        #expect(repair.map(\.0) == [title, "On, but the installed reader changed since it was verified", "Repair"])
        #expect(repair.map(\.1) == [.on, .off, .off])
        #expect(repair.map(\.2) == [true, false, true])
        let approval = rows(ReaderSwitchPresentation(.needsApproval, on: true))
        #expect(approval.last?.0 == "Open Login Items…")
        let off = ReaderSwitch(controller: nil)
        var remembered: [String] = []
        off.remember = { remembered.append($0) }
        off.start()
        #expect(remembered == ["Not available in this build"], "Settings is told the same")
        let unavailable = rows(off.presentation)
        #expect(unavailable.map(\.0) == [title, "Not available in this build"])
        #expect(unavailable.map(\.2) == [false, false])
    }

    @Test @MainActor func afterTheAppMovedOutOfApplicationsOffStillRemovesTheJob() async throws {
        try installed()
        let first = ReaderSwitch(controller: controller())
        first.toggle()
        await first.waitUntilIdle()
        let outside = removedAfterTest(applications.appendingPathExtension("copy").appendingPathExtension("app"))
        try FileManager.default.moveItem(at: app, to: outside)

        let reader = ReaderSwitch(controller: controller(at: outside))
        reader.start()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, enabled: true,
            line: "This app is no longer in the Applications folder. Move it back to read in the background, or turn this off"))
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: false, enabled: true, line: "Off"))
        #expect(await service.status == .notRegistered, "Off is shown only once the job is gone")
    }

    /// A look at a silent reader lasts as long as the controller waits for an answer: here 0.75 s, in the app 30 s.
    @Test @MainActor func repairPressedDuringTheMenusLookIsCarriedOutAfterIt() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller(interval: .milliseconds(50)))
        reader.toggle()
        await reader.waitUntilIdle()
        await service.setSilent(true)
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation.button == .repair)

        reader.menuOpened()
        try await Task.sleep(for: .milliseconds(150))
        reader.press(.repair)
        #expect(reader.presentation.line == ReaderSwitchPresentation.repairQueued, "The line says what is going to happen")
        await reader.waitUntilIdle()
        #expect(await service.changes == ["register", "unregister", "register"], "The repair was tried, not dropped")
    }

    @Test @MainActor func offAfterAQueuedRepairCancelsTheRepair() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller(interval: .milliseconds(50)))
        reader.toggle()
        await reader.waitUntilIdle()
        await service.setSilent(true)
        reader.menuOpened()
        await reader.waitUntilIdle()
        reader.menuOpened()
        try await Task.sleep(for: .milliseconds(150))
        reader.press(.repair)
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: false, enabled: true, line: "Off"))
        #expect(await service.changes == ["register", "unregister"], "No repair after the owner turned it off")
    }

    @Test @MainActor func aRefusedOffSaysTheReaderIsStillOnAndTheNextPressTriesOffAgain() async throws {
        try installed()
        let stuck = RefusesRemoval()
        let reader = ReaderSwitch(controller: controller(using: stuck))
        var remembered: [String] = []
        reader.remember = { remembered.append($0) }
        reader.toggle()
        await reader.waitUntilIdle()
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, enabled: true, line: ReaderSwitchPresentation.removalRefused))
        #expect(remembered.last == ReaderSwitchPresentation.removalRefused, "Settings is told the same")

        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(await stuck.changes == ["register", "unregister"], "Opening the menu only looks")
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(await stuck.changes == ["register", "unregister", "unregister"], "The next press asks for Off, never On")
    }

    @Test @MainActor func afterARefusedOffALookSeesThatTheOwnerTurnedItOffInSystemSettings() async throws {
        try installed()
        let stuck = RefusesRemoval()
        let reader = ReaderSwitch(controller: controller(using: stuck))
        reader.toggle()
        await reader.waitUntilIdle()
        reader.toggle()
        await reader.waitUntilIdle()
        await stuck.revoke()
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(line: "Off"))
        #expect(await stuck.changes == ["register", "unregister"])
    }

    @Test @MainActor func offPressedWhileALookWaitsForMacOSIsCarriedOutWhenTheLookEnds() async throws {
        try installed()
        let job = SlowJob()
        let reader = ReaderSwitch(controller: controller(using: job))
        reader.start()
        await reader.waitUntilIdle()
        await job.holdNextReply()
        reader.menuOpened()
        while await !job.isHoldingReply { await Task.yield() }
        reader.toggle()
        while defaults.object(forKey: "backgroundReading") == nil { await Task.yield() }
        await job.releaseReply()
        await reader.waitUntilIdle()
        #expect(await job.now == .notRegistered)
        #expect(await job.changes == ["unregister"])
        #expect(reader.presentation == ReaderSwitchPresentation(line: "Off"))
    }

    @Test @MainActor func onPressedWhileALookWaitsForMacOSIsCarriedOutWhenTheLookEnds() async throws {
        try installed()
        let job = SlowJob()
        let reader = ReaderSwitch(controller: controller(using: job))
        reader.toggle()
        await reader.waitUntilIdle()
        reader.toggle()
        await reader.waitUntilIdle()
        let before = await job.changes
        await job.holdNextReply()
        reader.menuOpened()
        while await !job.isHoldingReply { await Task.yield() }
        reader.toggle()
        await job.releaseReply()
        await reader.waitUntilIdle()
        #expect(await job.changes == before + ["register"])
        #expect(reader.presentation == ReaderSwitchPresentation(checked: true, line: "On · verified: the reader started at login answers"))
    }

    @Test @MainActor func aLateAnswerToASettledOffRemovesNothingAndLooksGoOnAskingMacOS() async throws {
        try installed()
        let job = SlowJob(answersLate: true)
        let reader = ReaderSwitch(controller: controller(timeout: .milliseconds(20), using: job), settleInterval: .milliseconds(20))
        reader.start()
        await reader.waitUntilIdle()
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(line: "Off"))

        await job.enableFromOutside()
        reader.menuOpened()
        while reader.presentation.line == ReaderSwitchPresentation.checking { await Task.yield() }
        let on = ReaderSwitchPresentation(.onWithoutChoice, on: false)
        #expect(reader.presentation == on, "The look asks macOS although the first answer is still out")
        await job.answerAtLast()
        await reader.waitUntilIdle()
        reader.menuOpened()
        await reader.waitUntilIdle()
        #expect(reader.presentation == on)
        #expect(await job.changes == ["unregister"], "Only the press removed anything")
    }

    @Test @MainActor func offPressedAfterAQueuedOnIsNotOverriddenByTheRetry() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller(timeout: .zero), settleInterval: .milliseconds(300))
        reader.toggle()
        await reader.waitUntilIdle()
        await service.loseCallback()
        reader.toggle()
        await reader.waitUntilIdle()
        reader.toggle()
        while reader.presentation.line != ReaderSwitchPresentation.queued { try await Task.sleep(for: .milliseconds(5)) }
        reader.toggle()
        await service.deliverLateCallback()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: false, enabled: true, line: "Off"))
        #expect(await service.changes.filter { $0 == "register" }.count == 1, "The retry did not register against the last press")
        #expect(await service.status != .enabled)
    }

    @Test @MainActor func theMenuSaysCheckingWhileALookRunsAndNeverShowsTheOldAnswerAsCurrent() async throws {
        try installed()
        let reader = ReaderSwitch(controller: controller(interval: .milliseconds(50)))
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation.line == "On · verified: the reader started at login answers")
        await service.setSilent(true)
        var shown: [String] = []
        reader.onChange = { shown.append(reader.presentation.line) }
        reader.menuOpened()
        #expect(reader.presentation.line == ReaderSwitchPresentation.checking)
        await reader.waitUntilIdle()
        #expect(shown == [ReaderSwitchPresentation.checking, "On, but the reader is not answering"], "The open menu is told when the look ends")
    }

    @Test @MainActor func offPressedWhileTheLaunchCheckRunsIsCarriedOut() async throws {
        try installed()
        let first = ReaderSwitch(controller: controller())
        first.toggle()
        await first.waitUntilIdle()
        await service.setSilent(true)
        let reader = ReaderSwitch(controller: controller(interval: .milliseconds(50)))
        reader.start()
        while !reader.presentation.checked { try await Task.sleep(for: .milliseconds(5)) }
        #expect(reader.presentation.line == ReaderSwitchPresentation.checking, "Reading is on, and the switch says so")
        reader.toggle()
        await reader.waitUntilIdle()
        #expect(reader.presentation == ReaderSwitchPresentation(checked: false, enabled: true, line: "Off"))
        #expect(await service.status == .notRegistered)
    }

    /// A press on the row the app built, to the controller, to the open menu's rows and to the line kept for Settings.
    @Test @MainActor func aPressOnTheMenuRowReachesTheControllerThenTheMenuAndTheStoredLine() async throws {
        try installed()
        let agent = MinniApplication()
        let kept = MemoryDefaults()
        agent.defaults = kept
        agent.readerSwitch = ReaderSwitch(controller: controller())
        agent.connectReaderSwitch()
        await agent.readerSwitch.waitUntilIdle()
        let menu = NSMenu()
        agent.addReaderRows(to: menu)
        func press(_ index: Int) throws {
            let row = try #require(menu.items.indices.contains(index) ? menu.items[index] : nil)
            _ = row.target?.perform(row.action!, with: row)
        }
        #expect(menu.items.map(\.title) == [ReaderSwitchPresentation.title, "Off"])

        try press(0)
        await agent.readerSwitch.waitUntilIdle()
        #expect(menu.items.map(\.title) == [ReaderSwitchPresentation.title, "On · verified: the reader started at login answers"])
        #expect(menu.items.first?.state == .on)
        #expect(ReaderSwitchRecord.load(from: kept)?.line == "On · verified: the reader started at login answers")

        try Data("two".utf8).write(to: app.appending(path: "Contents/Library/LaunchAgents/com.styrir.runir.reader.plist"))
        agent.readerSwitch.menuOpened()
        await agent.readerSwitch.waitUntilIdle()
        #expect(menu.items.map(\.title).last == "Repair", "The open menu follows the look")
        try press(2)
        await agent.readerSwitch.waitUntilIdle()
        #expect(await service.changes == ["register", "unregister", "register"], "The Repair row's own action repaired")
        #expect(menu.items.map(\.title) == [ReaderSwitchPresentation.title, "On · verified: the reader started at login answers"])
    }
}
