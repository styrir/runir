import MinniCore
import RunirSources
import RunirTestRun
import SwiftUI

extension EnvironmentValues {
    /// Set in a test run, so the window can say so.
    @Entry var testRun: TestRunFolder?
}

/// What the app opens, by how it was started. Without `--test-run` that is what it always was: the
/// real activity store, no capture settings, and the safety latch on. With it, everything is the
/// test-run folder's.
@MainActor enum Launch {
    /// The capture model for this launch. A refused launch gets a model on the real folder, which the latch keeps
    /// view-only, and which is never shown.
    static func captureModel(_ launch: TestRunLaunch) -> CaptureModel {
        switch launch {
        case .normal: CaptureModel()
        case .refused: CaptureModel(settings: CaptureSettings(directory: CaptureLatch.realDirectory))
        case .testRun(let folder):
            CaptureModel(settings: CaptureSettings(directory: folder.capture, unsavedStore: FileUnsavedStore(folder: folder.preferences)))
        }
    }

    #if HOLD_CHECK
    private static var normalPriority: (any NSObjectProtocol)?

    /// Times the main thread in a test run, and nothing otherwise.
    static func watch(_ launch: TestRunLaunch) -> HoldWatch? {
        guard let watch = HoldWatch.start(for: launch) else { return nil }
        TourMark.isOn = true
        listenForFileUse { [weak watch] in watch?.used($0) }
        // macOS puts an app nobody looks at on the slow cores, where the same work takes two or three times the
        // processor time, and this one is driven from a script. An owner's is in front. Ends when it is let go of.
        normalPriority = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Timing a test run")
        return watch
    }

    /// Hears of every marked use of a file or a lock on the main thread, in both packages that have them.
    static func listenForFileUse(_ used: @escaping @Sendable (String) -> Void) {
        OffMain.listen(used)
        MainThreadRule.listen(used)
    }
    #endif

    enum Opening {
        case window(WindowTurn)
        /// Another window has the store, and is in front now.
        case elsewhere
        case retryUpgrade(String)
        case refused(String)
    }

    /// What a launch begins with. If there is a window on its store already, that one is brought forward.
    static func take(_ launch: TestRunLaunch, capture: CaptureModel, reads: WindowReads? = nil, raiseOther: () -> Bool) async -> Opening {
        do { return .window(try await window(launch, capture: capture, reads: reads)) }
        catch let error as ActivityStoreError where error == .oldStoreInUse || error == .lockSyncFailed {
            return .retryUpgrade(error.description)
        }
        catch StoreWindowError.alreadyOpen where raiseOther() { return .elsewhere }
        catch { return .refused(IngestCoordinator.reason(error)) }
    }

    /// The app a second time, if it can be told which one that is: with several there are windows on other stores.
    static func raiseOther() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { $0 != .current && !$0.isTerminated }
        guard others.count == 1 else { return false }
        NSApp.yieldActivation(to: others[0])
        return others[0].activate(from: .current, options: .activateAllWindows)
    }

    /// Takes the one window there is on this launch's store. Nothing recorded is looked at yet. Throws
    /// `StoreWindowError.alreadyOpen` if another window still has it after a second.
    static func window(_ launch: TestRunLaunch, capture: CaptureModel, reads: WindowReads? = nil) async throws -> WindowTurn {
        let folder: URL
        switch launch {
        case .normal: folder = ActivityStore.defaultDirectory
        case .refused(let reason): throw TestRunRefused(reason: reason)
        case .testRun(let run): folder = run.activity
        }
        let window = try await (reads ?? Self.reads(launch)).opening { try StoreWindow(directory: folder) }
        let (adapters, settings) = sources(launch, capture: capture)
        return WindowTurn(window: window, adapters: adapters, capture: settings, t3Home: await t3Home(launch))
    }

    private static func t3Home(_ launch: TestRunLaunch) async -> URL? {
        switch launch {
        case .testRun(let folder): return folder.root
        case .refused: return nil
        case .normal: return await offMain { T3Store.accountHome }
        }
    }

    /// What is read. In a test run the session files are in its own folders: the default places are the owner's own.
    private static func sources(_ launch: TestRunLaunch, capture: CaptureModel) -> (adapters: [any SourceAdapter], capture: CaptureSettings?) {
        guard case .testRun(let folder) = launch else {
            return ([ClaudeCodeAdapter(), CodexSessionAdapter(), PiSessionAdapter(), GrokBuildAdapter()], nil)
        }
        return ([ClaudeCodeAdapter(root: folder.claudeSessions), CodexSessionAdapter(root: folder.codexSessions),
                 PiSessionAdapter(sessionsFolder: folder.piSessions), GrokBuildAdapter(root: folder.grokSessions)], capture.settings)
    }

    /// The coordinator for this launch, once it knows how a Forget stands. With `turns` no store is opened before
    /// nothing is unfinished any more.
    static func coordinator(_ launch: TestRunLaunch, capture: CaptureModel, turns: WindowTurn? = nil, reads: WindowReads,
                            openStore: @escaping @Sendable (URL) throws -> ActivityStore? = { try ActivityStore(forReading: $0) }) async throws -> IngestCoordinator {
        // Whatever an earlier window left unfinished comes first, and may wait for the owner's answer.
        await turns?.settle()
        await turns?.untilClear()
        if case .refused(let reason) = launch { throw TestRunRefused(reason: reason) }
        let store = try await reads.open(openStore), (adapters, settings) = sources(launch, capture: capture)
        let ingest = IngestCoordinator(store: store, adapters: adapters, capture: settings, turns: turns, t3Home: await t3Home(launch))
        await ingest.prepare()
        await reads.follow(ingest.timeline)
        ingest.reads = reads
        return ingest
    }

    /// What this launch knows its reader by. Starts nothing.
    static func reads(_ launch: TestRunLaunch) -> WindowReads {
        // Beside the app's own program, also in a build that is not in an app yet.
        // The main window or the quick panel. The reader works harder while one of them asks.
        let isSeen = { @MainActor in NSApp?.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }
        let programs = Bundle.main.executableURL?.deletingLastPathComponent() ?? Bundle.main.bundleURL
        guard case .testRun(let run) = launch else {
            return WindowReads(directory: ActivityStore.defaultDirectory, program: .init(file: programs.appendingPathComponent("runir-reader"), arguments: ["--window"]), isSeen: isSeen)
        }
        return WindowReads(directory: run.activity, program: .init(file: programs.appendingPathComponent("runir-reader-testrun"),
                                                                   arguments: ["--window", "--test-run", run.root.path]), isSeen: isSeen)
    }

    /// The window's title.
    static func windowTitle(_ launch: TestRunLaunch) -> String {
        if case .testRun(let folder) = launch { return "Rúnir — \(folder.title)" }
        return "Rúnir"
    }
}

struct TestRunRefused: Error, LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// "Test run" in the top bar, with the folder as its help text.
struct TestRunBadge: View {
    let folder: TestRunFolder

    var body: some View {
        Text(TestRunFolder.badge)
            .font(Theme.small.weight(.semibold))
            .foregroundStyle(Theme.canvas)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.peach, in: Capsule())
            .help("A test run. Everything shown and changed here is invented, and lives in \(folder.root.path).")
            .accessibilityLabel("Test run, invented data in \(folder.root.path)")
    }
}

#if DEBUG
extension Launch {
    /// Only for a test-run child. Wait for the test to observe a nonempty
    /// write log, then exercise the actual menu or window without Accessibility.
    static func exerciseQuit(_ capture: CaptureModel) async {
        guard let action = ProcessInfo.processInfo.environment["RUNIR_TEST_QUIT"],
              await offMain({ FileHandle.standardInput.readData(ofLength: 1) == Data([1]) }) else { return }
        // While the window reads the capture folder a Forget is refused.
        while capture.coordinator?.progress != nil { try? await Task.sleep(for: .milliseconds(20)) }
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                if action == "called off" || action == "told" { capture.removeSite("example.org") }
                if action == "question" || action == "outlived" { capture.forget(.init(target: .app("dev.example.sketchpad"), start: 0, end: .max), sentence: "Test run") }
                if action == "called off" { kill(getpid(), SIGTERM) }
                if action == "told" || action == "question" {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { kill(getpid(), SIGTERM) }
                }
                if ["menu", "called off", "told", "question", "outlived"].contains(action), let menu = NSApp.mainMenu?.items.first?.submenu,
                   let index = menu.items.firstIndex(where: { $0.keyEquivalent == "q" }) {
                    menu.performActionForItem(at: index)
                } else if action == "close" || action == "forget" {
                    if action == "forget" {
                        capture.forget(.init(target: .app("dev.example.sketchpad"), start: 0, end: .max), sentence: "Test run")
                    }
                    NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.performClose(nil)
                    // macOS often closes a helper window of its own together with it, and then not always.
                    if action == "forget" {
                        let helper = NSWindow()
                        helper.isReleasedWhenClosed = false
                        helper.close()
                    }
                }
            }
        }
    }
}
#endif
