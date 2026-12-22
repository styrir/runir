import Foundation
import ServiceManagement
import Testing
import TestSupport
@testable import MinniApp

actor StandIn: BackgroundReadingService {
    var status: SMAppService.Status = .notRegistered
    var changes: [String] = []
    var answers = 0
    var silent = false
    func setSilent(_ value: Bool) { silent = value }
    var mark: UInt32 = 0xba7816bf // SHA-256 of "abc"

    func replaceProgram() { mark = 0x88d4266f } // SHA-256 of "abcd"

    var afterRemoval: SMAppService.Status = .notRegistered
    var dropCallback = false
    func loseCallback(leaving status: SMAppService.Status = .notFound) {
        afterRemoval = status
        dropCallback = true
    }
    func revokeOnRemoval() { afterRemoval = .requiresApproval }

    func unregister(completion: @escaping @Sendable (Error?) -> Void) {
        changes.append("unregister")
        guard status == .enabled || status == .requiresApproval else {
            return completion(NSError(domain: "SMAppServiceErrorDomain", code: kSMErrorJobNotFound))
        }
        status = afterRemoval
        if dropCallback { late = completion } else { completion(nil) }
    }

    private var late: (@Sendable (Error?) -> Void)?
    /// The callback that was lost arrives after all.
    func deliverLateCallback() { late?(nil); late = nil }

    private var started: AsyncStream<Void>.Continuation?
    private var pending: CheckedContinuation<Void, Never>?

    func pauseRegistration() -> AsyncStream<Void> {
        let (events, sender) = AsyncStream.makeStream(of: Void.self)
        started = sender
        return events
    }

    func resumeRegistration() { pending?.resume() }

    var invalidSignature = false
    func refuseRegistration() { invalidSignature = true }

    func register() async throws {
        if let started {
            await withCheckedContinuation { pending = $0; started.yield(); started.finish() }
        }
        try recordRegistration()
    }

    private func recordRegistration() throws {
        #expect(!Thread.isMainThread)
        changes.append("register")
        if invalidSignature { throw NSError(domain: "SMAppServiceErrorDomain", code: kSMErrorInvalidSignature) }
        status = .enabled
    }

    func sample() -> (programMark: UInt32?, loginAnswered: ContinuousClock.Instant?) {
        if silent || status != .enabled { return (nil, nil) }
        answers += 1
        switch answers {
        case 1: return (0xba7816bf, .now - .seconds(60))
        case 2: return (123, .now)
        default: return (mark, .now)
        }
    }
}

/// The two files of a reader installation, with the contents the stand-in's marks are made from.
func installReaderFiles(in app: URL) throws {
    for (path, bytes) in [("MacOS/runir-reader", "abc"), ("Library/LaunchAgents/com.styrir.runir.reader.plist", "one")] {
        let url = app.appending(path: "Contents/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: url)
    }
}

@Suite(.limited)
struct BackgroundReadingTests {
    private let service = StandIn()
    private let defaults = MemoryDefaults()
    private let applications = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var app: URL { applications.appending(path: "Capture.app") }

    @concurrent private func installOffMain() async throws { try install() }

    private func install() throws {
        removedAfterTest(applications)
        try installReaderFiles(in: app)
    }

    private func launch(at location: URL? = nil, adHoc: Bool = false, defaultFolder: Bool = true,
                        timeout: Duration = .seconds(10)) -> BackgroundReading {
        BackgroundReading(service: service, defaults: defaults, app: location ?? app, isAdHoc: adHoc,
                          usesDefaultFolder: defaultFolder, applications: applications, interval: .zero, removalTimeout: timeout)
    }

    @Test func firstRegistrationAndHealthyRelaunch() async throws {
        try install()
        let reader = launch()
        #expect(await reader.apply(.launch) == .off)
        #expect(await service.changes.isEmpty)
        #expect(await reader.apply(.set(true)) == .running)
        #expect(await service.answers == 3, "Neither a stale beat nor another program proves registration")
        #expect(await launch().apply(.launch) == .running)
        #expect(await service.changes == ["register"])
    }

    @Test func eachInstallationChangeNeedsRepairEvenWhenTheReaderAnswers() async throws {
        try install()
        #expect(await launch().apply(.set(true)) == .running)
        let plist = app.appending(path: "Contents/Library/LaunchAgents/com.styrir.runir.reader.plist")
        try Data("two".utf8).write(to: plist)
        let updated = launch()
        #expect(await updated.apply(.look) == .needsRepair)
        #expect(await service.changes == ["register"])
        #expect(await updated.apply(.launch) == .running)
        #expect(await service.changes == ["register", "unregister", "register"])

        let moved = applications.appending(path: "Moved.app")
        try FileManager.default.moveItem(at: app, to: moved)
        #expect(await launch(at: moved).apply(.launch) == .running)
        #expect(await service.changes.suffix(4) == ["unregister", "register", "unregister", "register"])

        try Data("abcd".utf8).write(to: moved.appending(path: "Contents/MacOS/runir-reader"))
        await service.replaceProgram()
        #expect(await launch(at: moved).apply(.launch) == .running)
        #expect(await service.changes.count == 7)
    }

    @Test func silentJobGetsOneAutomaticRepairThenWaitsForRepair() async throws {
        try install()
        #expect(await launch().apply(.set(true)) == .running)
        await service.setSilent(true)
        let reader = launch()
        #expect(await reader.apply(.look) == .notAnswering)
        #expect(await service.changes == ["register"])
        #expect(await reader.apply(.launch) == .notAnswering)
        #expect(await reader.apply(.launch) != .running)
        #expect(await service.changes == ["register", "unregister", "register"])
        await service.setSilent(false)
        #expect(await reader.apply(.look) == .notVerified, "A failed verification must not save the fingerprint")
        #expect(await reader.apply(.repair) == .running)
        #expect(await service.changes.count == 5)
    }

    @Test func revokedApprovalStopsRepairEvenDuringTheCallback() async throws {
        try install()
        #expect(await launch().apply(.set(true)) == .running)
        await service.setSilent(true)
        await service.revokeOnRemoval()
        let reader = launch()
        #expect(await reader.apply(.launch) == .needsApproval)
        #expect(await reader.apply(.repair) == .needsApproval)
        #expect(await launch().apply(.launch) == .needsApproval)
        #expect(await service.changes == ["register", "unregister"])
    }

    @Test func missingCallbackBlocksRegistrationUntilRelaunchAfterInterruptedRepair() async throws {
        try install()
        #expect(await launch().apply(.set(true)) == .running)
        await service.setSilent(true)
        await service.loseCallback()
        let reader = launch(timeout: .zero)
        let repair = Task { await reader.apply(.launch) }
        let watchdog = Task { try await Task.sleep(for: .seconds(2)); repair.cancel() }
        defer { watchdog.cancel() }
        #expect(await repair.value == .waitingForRemoval)
        #expect(await reader.apply(.repair) == .waitingForRemoval)
        #expect(await service.changes == ["register", "unregister"])

        // The first process died after removal. Only the choice and service state survive.
        await service.setSilent(false)
        #expect(await launch().apply(.launch) == .running)
        #expect(await service.changes == ["register", "unregister", "register"])
    }

    @Test func offAfterLostRepairCallbackSurvivesRelaunch() async throws {
        try install()
        #expect(await launch().apply(.set(true)) == .running)
        try Data("two".utf8).write(to: app.appending(path: "Contents/Library/LaunchAgents/com.styrir.runir.reader.plist"))
        await service.loseCallback(leaving: .notRegistered)
        let reader = launch(timeout: .zero)
        #expect(await reader.apply(.launch) == .waitingForRemoval)
        #expect(await reader.apply(.set(false)) == .off, "macOS no longer has it, whether or not it ever answers")
        #expect(await reader.isOn == false)
        #expect(await launch().apply(.launch) == .off)
        #expect(await service.changes == ["register", "unregister"])
    }

    @Test func offCompletesWhenTheJobCannotBeFound() async throws {
        try install()
        let reader = launch(timeout: .zero)
        #expect(await reader.apply(.set(true)) == .running)
        await service.loseCallback()
        _ = await reader.apply(.set(false))
        let next = launch()
        #expect(await next.apply(.launch) == .off)

        // The job is still absent after an unsuccessful attempt to turn it back on.
        await service.refuseRegistration()
        #expect(await next.apply(.set(true)) == .refused("because it does not accept how this app is signed (error 3)"))
        #expect(await next.apply(.set(false)) == .off)
        #expect(await next.apply(.look) == .off)
        #expect(await launch().apply(.launch) == .off)
    }

    @Test func onlyAnEligibleInstallationCanEnableButOffWorksAfterMovingAway() async throws {
        try install()
        #expect(await launch(adHoc: true).apply(.set(true)) == .adHoc)
        #expect(await launch(defaultFolder: false).apply(.set(true)) == .otherFolder)
        #expect(await launch().apply(.launch) == .off)
        #expect(await service.changes.isEmpty)
        #expect(await launch().apply(.set(true)) == .running)

        let outside = removedAfterTest(applications.appendingPathExtension("copy").appendingPathExtension("app"))
        try FileManager.default.moveItem(at: app, to: outside)
        let moved = launch(at: outside)
        #expect(await moved.apply(.launch) == .outsideApplications)
        #expect(await moved.apply(.set(false)) == .off)
        #expect(await service.changes == ["register", "unregister"])
        #expect(await launch(at: outside).apply(.launch) == .off)
    }

    @Test @MainActor func secondToggleCannotOvertakeARegistration() async throws {
        try await installOffMain()
        let reader = launch()
        let started = await service.pauseRegistration()
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let first = Task { await reader.apply(.set(true)) }
        for await _ in started { break }
        #expect(await reader.apply(.set(false)) == .waitingForRemoval)
        #expect(await reader.isOn == false)
        #expect(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start < 100_000_000)
        await service.resumeRegistration()
        #expect(await first.value == .off)
        #expect(await reader.apply(.look) == .off)
        #expect(await service.changes == ["register", "unregister"])
    }
}
