import AppKit
import SwiftUI
import RunirSources
import RunirTestRun

@main
struct RunirCompanionApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var selection: AppSection = .recollection
    /// How the app was started: ordinary, or a test run on one folder given on the command line. Nothing but the
    /// command line decides it.
    private let launch: TestRunLaunch
    #if HOLD_CHECK
    /// Times the main thread, in a test run only.
    private let holds: HoldWatch?
    #endif
    /// Lives as long as the app, so a change or a Forget in progress is not lost by switching section.
    @State private var capture: CaptureModel

    /// Likewise: the search is still there after a look at another section.
    @State private var recollection: RecollectionModel?
    @State private var quickSearch: QuickSearch?
    @State private var openingProblem: String?
    @State private var retryUpgrade: String?
    /// Made before anything recorded is opened.
    @State private var turns: WindowTurn?
    @State private var isOpening = false
    /// There before the store is, which a reader may have to make first.
    @State private var reads: WindowReads

    init() {
        let launch = TestRunLaunch.parse(CommandLine.arguments)
        self.launch = launch
        #if HOLD_CHECK
        holds = Launch.watch(launch)
        #endif
        _capture = State(initialValue: Launch.captureModel(launch))
        _reads = State(initialValue: Launch.reads(launch))
        if case .refused(let reason) = launch { FileHandle.standardError.write(Data("Rúnir: test run refused. \(reason)\n".utf8)) }
    }

    private var launchRefused: Bool { if case .refused = launch { true } else { false } }
    private var testRun: TestRunFolder? { if case .testRun(let folder) = launch { folder } else { nil } }

    var body: some Scene {
        Window(Launch.windowTitle(launch), id: "main") {
            Group {
                if let ingest = capture.coordinator, let recollection, let quickSearch {
                    ShellView(selection: $selection, recollection: recollection)
                        .environment(capture)
                        .environment(ingest)
                        .environment(quickSearch)
                        .environment(\.testRun, testRun)
                } else if let problem = retryUpgrade {
                    ContentUnavailableView {
                        Label("Couldn’t open activity", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(problem)
                    } actions: {
                        Button("Retry") {
                            guard retryUpgrade != nil else { return }
                            retryUpgrade = nil
                            Task { await open() }
                        }
                    }
                } else if let openingProblem {
                    ContentUnavailableView(launchRefused ? "Test run refused" : "Couldn’t open activity", systemImage: "exclamationmark.triangle",
                                           description: Text(openingProblem))
                } else if let turns, turns.stage != nil {
                    UnfinishedForgetView(turns: turns)
                        .frame(minWidth: Theme.Metric.minWindowWidth, minHeight: Theme.Metric.minWindowHeight)
                        .preferredColorScheme(.dark)
                        .tint(Theme.accent)
                } else if let wait = reads.openingWait {
                    ProgressView(wait)
                } else if reads.isWaitingForStore {
                    NothingReadView(reads: reads)
                } else {
                    ProgressView("Opening activity…")
                }
            }
            .background(WindowChrome(isTestRun: testRun != nil))
            .task {
                delegate.capture = capture
                delegate.reads = reads
                // Goes on if the window is closed and opened again meanwhile: there is one turn and one store.
                guard !isOpening else { return }
                isOpening = true
                Task { await open() }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1360, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Go") {
                ForEach(AppSection.allCases) { section in
                    Button(section.title) { tourPressed("section " + section.title); selection = section }
                        .keyboardShortcut(KeyEquivalent(Character(String(section.shortcutDigit))), modifiers: .command)
                }
            }
        }
    }

    private func open() async {
        // A refused test run opens nothing: no store, no folder, no files.
        if case .refused(let reason) = launch { openingProblem = reason; return }
        await capture.prepare()
        switch await Launch.take(launch, capture: capture, reads: reads, raiseOther: Launch.raiseOther) {
        case .window(let taken): (turns, delegate.turns) = (taken, taken)
        case .elsewhere: NSApp.terminate(nil); return
        case .retryUpgrade(let why): retryUpgrade = why; return
        case .refused(let why): openingProblem = why; return
        }
        do {
            let ingest = try await Launch.coordinator(launch, capture: capture, turns: turns, reads: reads)
            guard !reads.hasStopped else { return }
            let recollection = RecollectionModel(ingest: ingest)
            self.recollection = recollection
            quickSearch = QuickSearch(ingest: ingest, defaults: testRun == nil ? .standard : nil) { id, search in
                recollection.words = search.words
                recollection.filters = search.filters
                selection = .recollection
                AppDelegate.showMainWindow()
                Task { await recollection.open(id) }
            }
            capture.coordinator = ingest
            ingest.start()
            #if HOLD_CHECK
            if let testRun, let holds { await TestRunTour.start(folder: testRun, watch: holds, capture: capture, ingest: ingest) }
            #endif
            #if DEBUG
            if testRun != nil { await Launch.exerciseQuit(capture) }
            #endif
        } catch {
            if !reads.hasStopped { openingProblem = IngestCoordinator.reason(error) }
        }
    }
}

/// Closing a window waits for outstanding work. An explicit Quit also has
/// a deadline, so a blocked filesystem cannot prevent logout.
enum QuitPolicy {
    /// Closing the last window quits the app only when nothing is running and nothing is waiting to be saved.
    static func quitsWithLastWindow(pendingJobs: Int, unsavedTightenings: Int = 0) -> Bool {
        pendingJobs == 0 && unsavedTightenings == 0
    }

    enum AfterWork: Equatable {
        case quit
        /// Something failed: show it, and do not quit.
        case stayAndTell(String)
    }

    @MainActor static func finish(within limit: Duration = .seconds(3),
                                  _ work: @escaping @MainActor () async -> AfterWork) async -> AfterWork {
        let (answers, sender) = AsyncStream.makeStream(of: AfterWork.self)
        let drain = Task { _ = sender.yield(await work()) }
        let deadline = Task.detached { try await Task.sleep(for: limit); sender.finish() }
        defer { drain.cancel(); deadline.cancel(); sender.finish() }
        for await answer in answers { return answer }
        return .quit
    }

    static func afterWork(problem: String?) -> AfterWork {
        problem.map(AfterWork.stayAndTell) ?? .quit
    }

    /// What quitting does: let a running Forget or save finish when asked to, then end the window's own reader, which
    /// merges the store's write log into its file, so that the file is whole when the app is gone. A reader that macOS
    /// started goes on. A problem stops the quit, unless it is forced (a termination signal): then the app goes anyway. So it
    /// does with a problem that is `known`, to the owner who said to quit all the same: staying for that one would mean
    /// staying for good. Without it, what there is now is known.
    @MainActor static func stopForQuit(ingest: IngestCoordinator?, capture: CaptureModel?, settle: Bool,
                                       forced: Bool = false, known: Set<String>? = nil, openingReads: WindowReads? = nil) async -> AfterWork {
        let known = known ?? Set(capture?.quitProblems.map(\.id) ?? [])
        if settle, let capture {
            await capture.settle()
            if !forced, let problem = capture.quitProblems.first(where: { !known.contains($0.id) }) { return .stayAndTell(problem.text) }
        }
        // The reader can be creating the first store before there is a coordinator.
        // The coordinator may also have become ready while the capture jobs settled.
        if let coordinator = ingest ?? capture?.coordinator { await coordinator.stop() }
        else { await openingReads?.stop() }
        return .quit
    }
}

/// A termination signal is a request to quit, not an order to die on the spot: it goes through the normal
/// quit path, so the store is closed properly. Without this SIGTERM ends the process with the store's log unmerged.
@MainActor final class QuitSignals {
    static let defaultSignals: [Int32] = [SIGTERM, SIGINT]
    private var sources: [any DispatchSourceSignal] = []

    init(signals: [Int32] = QuitSignals.defaultSignals, handler: @escaping @MainActor (Int32) -> Void) {
        for number in signals {
            // The default action would end the process before anything could run.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { handler(number) } }
            source.resume()
            sources.append(source)
        }
    }

    deinit { sources.forEach { $0.cancel() } }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the window; asked before quitting so a running Forget is not cut off.
    var capture: CaptureModel?
    var reads: WindowReads?
    /// Likewise, as soon as there is one.
    var turns: WindowTurn?
    private var quitSignals: QuitSignals?
    /// A quit asked for by a termination signal: nobody is there to answer a question, so none is asked.
    private var quittingBySignal = false
    /// The store is being closed and AppKit is waiting for the answer. Asked to terminate once more, it would not wait
    /// any longer and end the app in the middle of that.
    private var isStopping = false
    /// The owner is being asked whether to quit. AppKit waits for that answer too.
    private var isAsking = false
    /// Somebody already waits for the work to be over. A window of macOS's own often closes together with ours.
    private var isWaitingForWork = false

    private func quit() {
        onRunLoop { [self] in if !isStopping, !isAsking { NSApp.terminate(nil) } }
    }

    /// Shows a question until it is answered, and takes it away again. A test puts something else in their place, to
    /// ask without a window.
    var ask: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    var stopAsking: @MainActor () -> Void = {
        NSApp.stopModal(withCode: .abort)
        // The loop of an alert looks at that only after an event.
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                          context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(event, atStart: true) }
    }

    /// Whether the owner wants the app to stay. A termination signal answers for them: no. So does the end of what the
    /// question is about: another app can have asked for the quit, with nobody there to answer.
    private func staysOpen(_ question: NSAlert, while reason: @escaping @MainActor () -> Bool) -> Bool {
        isAsking = true
        var isOver = false
        let watch = Task {
            while reason(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            // Answered meanwhile.
            if Task.isCancelled { return }
            isOver = true
            stopAsking()
        }
        defer { isAsking = false; watch.cancel() }
        return ask(question) == .alertFirstButtonReturn && !quittingBySignal && !isOver
    }

    // AppKit enters a nested run loop for termination and modal alerts. Give
    // the main queue back first so the work answering them can still run.
    private func onRunLoop(_ action: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { action() } }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        quitSignals = QuitSignals { [weak self] _ in
            guard let self, !self.quittingBySignal else { return }
            self.quittingBySignal = true
            if self.isAsking { self.stopAsking() }
            self.quit()
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowClosed() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        QuitPolicy.quitsWithLastWindow(pendingJobs: capture?.pendingJobs ?? 0, unsavedTightenings: capture?.unsavedTightenings.count ?? 0)
    }

    /// The window was closed while something is still running or unsaved: the app stays open, marked in
    /// the Dock, and when the work is over it quits by itself, unless something failed, in which case the
    /// window comes back with the failure.
    private func windowClosed() {
        guard let capture, !isWaitingForWork, capture.pendingJobs > 0 || !capture.unsavedTightenings.isEmpty else { return }
        isWaitingForWork = true
        NSApp.dockTile.badgeLabel = capture.isForgetting ? "Forgetting" : "Not saved"
        Task { @MainActor in
            await capture.waitUntilQuiet()
            isWaitingForWork = false
            NSApp.dockTile.badgeLabel = nil
            onRunLoop { [self] in
                switch QuitPolicy.afterWork(problem: capture.outstandingProblem) {
                case .stayAndTell(let text): tell(text)
                case .quit: if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { quit() }
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !isStopping, !isAsking else { return false }
        return !Self.showMainWindow()
    }

    @discardableResult static func showMainWindow() -> Bool {
        NSApp.activate()
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// Brings the window back and says what failed.
    private func tell(_ text: String) {
        Self.showMainWindow()
        let alert = NSAlert()
        alert.messageText = "Something did not finish"
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func stopIngest(_ capture: CaptureModel, settle: Bool = false, known: Set<String> = []) -> NSApplication.TerminateReply {
        let ingest = capture.coordinator
        let forced = quittingBySignal
        isStopping = true
        Task {
            let answer = await QuitPolicy.finish {
                await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: settle, forced: forced, known: known,
                                             openingReads: self.reads)
            }
            switch answer {
            case .quit: NSApp.reply(toApplicationShouldTerminate: true)
            case .stayAndTell(let text):
                isStopping = false
                NSApp.reply(toApplicationShouldTerminate: false)
                // Not before AppKit has come back from the quit that is called off, which it waits for in a mode of its
                // own: asked to terminate within that, it ends the app at once. A signal that came meanwhile found the
                // app already quitting, and no other will be listened to.
                RunLoop.main.perform(inModes: [.default]) { [self] in
                    MainActor.assumeIsolated { if quittingBySignal { quit() } else { tell(text) } }
                }
            }
        }
        return .terminateLater
    }

    /// Quitting says what will happen and lets the owner choose. With a "Don't allow" not yet saved: keep
    /// trying, or quit and leave that app being captured. With a Forget running: quit after a short wait, or keep
    /// open. If the work then fails, the app does not quit and shows why.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let capture else { return .terminateNow }
        // Asked to end by a signal: no question, but the same orderly stop, within the same deadline.
        if quittingBySignal { return stopIngest(capture, settle: true) }
        // Before the rest: what quitting means for a Forget. Its own turn can end while the question is there, and leave
        // another one or none.
        var isForgetKnown = false
        // What is on the screen already. What comes up while a question is there has not been said.
        var known = Set(capture.quitProblems.map(\.id))
        while let turns, let words = turns.quitQuestion {
            let alert = NSAlert()
            alert.messageText = words.title
            alert.informativeText = words.text
            alert.addButton(withTitle: "Keep open")
            alert.addButton(withTitle: "Quit anyway")
            if staysOpen(alert, while: { turns.quitQuestion == words }) {
                // The quit may have come from closing the window.
                if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { Self.showMainWindow() }
                return .terminateCancel
            }
            isForgetKnown = true
            known.insert(words.text)
            if quittingBySignal || turns.quitQuestion == words { break }
        }
        let unsaved = capture.unsavedTightenings
        if !unsaved.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Not everything is saved."
            alert.informativeText = unsaved.map(\.label).joined(separator: ", ") + " is not saved yet, so capture of it continues. Rúnir remembers it and saves it the next time it opens, but until then capture goes on."
            alert.addButton(withTitle: "Keep open and keep trying")
            alert.addButton(withTitle: "Quit anyway")
            if staysOpen(alert, while: { !capture.unsavedTightenings.isEmpty }) { return .terminateCancel }
            known.formUnion(unsaved.map { CaptureModel.QuitProblem($0).id })
            return stopIngest(capture, settle: quittingBySignal || isForgetKnown, known: known)
        }
        guard capture.pendingJobs > 0 else { return stopIngest(capture, settle: isForgetKnown, known: known) }
        if capture.isForgetting, !isForgetKnown {
            let alert = NSAlert()
            alert.messageText = "Rúnir is still removing stored activity."
            alert.informativeText = "Rúnir will wait up to three seconds before quitting. Some activity may still be stored if removal has not finished."
            alert.addButton(withTitle: "Keep open")
            alert.addButton(withTitle: "Quit anyway")
            if staysOpen(alert, while: { capture.isForgetting }) { return .terminateCancel }
        }
        return stopIngest(capture, settle: true, known: known)
    }
}

/// How the window behaves as a window. It is not dragged by its background: macOS would then work out the area that
/// drags it again, over every piece of text, whenever anything in it moves. `WindowDragArea` drags it.
struct WindowChrome: NSViewRepresentable {
    /// A test run keeps nothing outside its folder, and macOS keeps a window's place in the app's preferences,
    /// so a test run's window does not remember its place.
    let isTestRun: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if isTestRun { view.window?.setFrameAutosaveName("") }
        }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Drags the window, and does what the title bar does on a double click. Put behind the top bar, since the title bar
/// itself is hidden.
struct WindowDragArea: NSViewRepresentable {
    final class Area: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2 else { window?.performDrag(with: event); return }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "None": break
            case "Minimize": window?.performMiniaturize(nil)
            default: window?.performZoom(nil)
            }
        }
    }

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) {}
}
