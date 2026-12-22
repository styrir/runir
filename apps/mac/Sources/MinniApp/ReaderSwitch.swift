import Foundation

/// What the menu shows for background reading: the switch, the line under it, and at most one button.
struct ReaderSwitchPresentation: Equatable {
    enum Button: Equatable { case repair, openLoginItems }
    var checked = false
    var enabled = true
    var line = ""
    var button: Button?

    static let title = "Read session history in the background"
    static let unavailable = ReaderSwitchPresentation(enabled: false, line: "Not available in this build")
    static let checking = "Checking…"
    static let removalRefused = "Could not turn off: macOS refused to remove the reader, so it is still on. Press the switch to try again"
    static let repairQueued = "Checking… the repair follows when the check ends"
    static let working = "Working… this can take up to half a minute"
    static let turningOff = "Turning off… waiting for macOS to confirm. Reopen this app if this stays"
    static let queued = "Waiting for macOS to finish turning off; it will turn on after"

    /// A settled answer of the controller. `on` is the choice it has saved.
    init(_ state: BackgroundReading.State, on: Bool) {
        checked = on
        switch state {
        case .off: line = "Off"
        case .running: line = "On · verified: the reader started at login answers"
        case .onWithoutChoice:
            checked = true
            line = "On in macOS, though this app has no record of turning it on. Press the switch to turn it off"
        case .busy: line = Self.working
        case .needsApproval: line = "Not reading yet: macOS needs your approval. Allow it in System Settings, under Login Items"; button = .openLoginItems
        case .needsRepair: line = "On, but the installed reader changed since it was verified"; button = .repair
        case .notVerified: line = "On in macOS, but this app has not verified the reader yet. Press Repair to do it"; button = .repair
        case .notAnswering: line = "On, but the reader is not answering"; button = .repair
        case .failed:
            // A failed On leaves the choice on. With the choice off, what failed was the removal.
            if on { line = "Could not finish: macOS did not accept or start the reader"; button = .repair }
            else { checked = true; line = Self.removalRefused }
        case .notFound:
            line = "Not reading: macOS can’t find the reader. Press Repair to register it again"
            button = .repair
        case .notRegistered:
            line = "Not reading: the reader is not registered with macOS. Press Repair to register it"
            button = .repair
        case .incomplete: line = "The reader in this app is missing or can’t be read. Install the app again"
        case .refused(let why): line = "Not reading: macOS refused the reader, \(why)"; button = .repair
        case .waitingForRemoval: line = "Waiting for macOS to finish removing the old reader. Reopen this app if this stays"
        case .adHoc: line = "Can’t turn on: this build is signed for testing only (ad hoc), and macOS won’t start it at login"
        case .otherFolder: line = "Can’t turn on: this app uses a data folder other than the standard one"
        case .outsideApplications:
            line = on ? "This app is no longer in the Applications folder. Move it back to read in the background, or turn this off"
                      : "Can’t turn on: this app is not in the Applications folder. Move it there to read in the background"
        }
    }

    init(checked: Bool = false, enabled: Bool = true, line: String = "", button: Button? = nil) {
        self.checked = checked
        self.enabled = enabled
        self.line = line
        self.button = button
    }
}

/// The switch for background reading. It asks one `BackgroundReading` controller and shows what it answers.
/// Every call to the service happens inside that controller's actor, never on the main thread.
@MainActor final class ReaderSwitch {
    private(set) var presentation: ReaderSwitchPresentation { didSet { onChange() } }
    /// Called with the line of every settled answer, to be kept where the window's Settings can show it.
    var remember: @MainActor (String) -> Void = { _ in }
    /// Called whenever what the menu shows has changed, so an open menu can follow.
    var onChange: @MainActor () -> Void = {}

    private enum Shown { case working, checking, nothing }

    private let controller: BackgroundReading?
    private let openLoginItems: @MainActor () -> Void
    private let settleInterval: Duration
    private let settleAttempts: Int
    /// What the owner last asked for. It can run ahead of the controller while macOS finishes a removal.
    private var wanted = false
    /// The controller answered that a removal is not finished.
    private var waiting = false
    /// On or Repair was pressed while another request was running; it follows that request, unless the owner presses Off.
    private var queued: BackgroundReading.Action?
    private var inFlight = 0
    private var attempts = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    init(controller: BackgroundReading?, openLoginItems: @escaping @MainActor () -> Void = {},
         settleInterval: Duration = .seconds(3), settleAttempts: Int = 10) {
        self.controller = controller
        self.openLoginItems = openLoginItems
        self.settleInterval = settleInterval
        self.settleAttempts = settleAttempts
        presentation = controller == nil ? .unavailable : ReaderSwitchPresentation(.off, on: false)
    }

    /// At launch: carry out a pending Off, or repair what changed. The switch shows the saved choice meanwhile.
    func start() {
        guard let controller else { return remember(presentation.line) }
        inFlight += 1
        Task {
            let on = await controller.isOn
            wanted = on
            presentation = ReaderSwitchPresentation(checked: on, enabled: true, line: presentation.line)
            inFlight -= 1
            send(.launch, show: .checking)
        }
    }

    func press(_ button: ReaderSwitchPresentation.Button) {
        switch button {
        case .repair:
            guard presentation.button == .repair else { return }
            if inFlight == 0 { send(.repair, show: .working) }
            else {
                queued = .repair
                presentation = ReaderSwitchPresentation(checked: presentation.checked, enabled: presentation.enabled,
                                                        line: ReaderSwitchPresentation.repairQueued)
            }
        case .openLoginItems: openLoginItems()
        }
    }

    /// The press asks for the opposite of what the switch shows. Off is sent at once, whatever is running.
    /// On follows what is running, because the controller takes no On then.
    func toggle() {
        guard controller != nil, presentation.enabled else { return }
        wanted = !presentation.checked
        queued = nil
        attempts = 0
        guard wanted, inFlight > 0 else { return send(.set(wanted), show: .working) }
        queued = .set(true)
        presentation = ReaderSwitchPresentation(checked: true, line: ReaderSwitchPresentation.working)
    }

    /// Opening the menu only looks, also while an Off is not finished or after macOS refused one: only a press removes.
    /// An On that waits for macOS to finish a removal is still the owner's last press, and is sent again.
    func menuOpened() {
        guard inFlight == 0 else { return }
        attempts = 0
        send(waiting ? nil : .look, show: waiting ? .nothing : .checking)
    }

    func waitUntilIdle() async {
        if inFlight > 0 { await withCheckedContinuation { idleWaiters.append($0) } }
    }

    /// With no action given, the last press is followed up after the pause: an On is sent again, an Off only looked at.
    private func send(_ action: BackgroundReading.Action? = nil, show: Shown = .nothing, after delay: Duration = .zero) {
        guard let controller else { return }
        inFlight += 1
        switch show {
        case .working:
            presentation = ReaderSwitchPresentation(checked: wanted, enabled: wanted, line: ReaderSwitchPresentation.working)
        case .checking:
            presentation = ReaderSwitchPresentation(checked: presentation.checked, enabled: presentation.enabled,
                                                    line: ReaderSwitchPresentation.checking, button: presentation.button)
        case .nothing: break
        }
        Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            let state = await controller.apply(action ?? (wanted ? .set(true) : .look))
            finish(state, on: await controller.isOn)
        }
    }

    private func finish(_ state: BackgroundReading.State, on saved: Bool) {
        inFlight -= 1
        // A request that overlapped this one answers last, and what it saw is the truth.
        guard inFlight == 0 else { return }
        if let next = queued {
            queued = nil
            wanted = saved || next == .set(true)
            if wanted { return send(next, show: .working) }
        }
        waiting = state == .waitingForRemoval && !saved
        if waiting {
            presentation = ReaderSwitchPresentation(checked: wanted, enabled: wanted, line: wanted
                ? ReaderSwitchPresentation.queued : ReaderSwitchPresentation.turningOff)
            if attempts < settleAttempts { attempts += 1; send(show: .nothing, after: settleInterval) }
        } else {
            wanted = saved
            presentation = ReaderSwitchPresentation(state, on: saved)
        }
        guard inFlight == 0 else { return }
        remember(presentation.line)
        let idle = idleWaiters
        idleWaiters = []
        for waiter in idle { waiter.resume() }
    }
}
