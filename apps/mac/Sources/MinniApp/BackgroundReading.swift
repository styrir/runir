import CryptoKit
import Foundation
import ServiceManagement

protocol BackgroundReadingService: Sendable {
    var status: SMAppService.Status { get async }
    func register() async throws
    func unregister(completion: @escaping @Sendable (Error?) -> Void) async
    /// Supply the login word's mark and the date of its answered ping from the same observation.
    func sample() async throws -> (programMark: UInt32?, loginAnswered: ContinuousClock.Instant?)
}

actor BackgroundReading {
    enum Action: Equatable { case launch, look, repair, set(Bool) }
    enum State: Equatable {
        case off, busy, running, needsApproval, needsRepair, notAnswering, waitingForRemoval, failed
        case adHoc, otherFolder, outsideApplications
        /// macOS has the reader on although no choice is saved, as after the preferences were lost.
        case onWithoutChoice
        /// macOS has the reader on, but nothing says that it was ever verified. Not a change.
        case notVerified
        case notRegistered
        /// macOS does not know the reader.
        case notFound
        /// This app's reader or its list is missing or cannot be read.
        case incomplete
        /// macOS did not take the registration, with its reason in plain words.
        case refused(String)
    }

    private let service: any BackgroundReadingService
    private let defaults: UserDefaults
    private let app: URL
    private let applications: URL
    private let isAdHoc: Bool
    private let usesDefaultFolder: Bool
    private let interval: Duration
    private let removalTimeout: Duration
    /// Removals that macOS has not answered yet. Nothing is registered before they are, however late that is.
    private var unanswered = 0
    private var busy = false
    /// Off was pressed while something else ran. It is carried out as soon as that ends.
    private var offPressed = false

    init(service: any BackgroundReadingService, defaults: sending UserDefaults, app: URL,
         isAdHoc: Bool, usesDefaultFolder: Bool, applications: URL = URL(filePath: "/Applications"),
         interval: Duration = .seconds(2), removalTimeout: Duration = .seconds(10)) {
        self.service = service
        self.defaults = defaults
        self.app = app
        self.applications = applications
        self.isAdHoc = isAdHoc
        self.usesDefaultFolder = usesDefaultFolder
        self.interval = interval
        self.removalTimeout = removalTimeout
    }

    private let choice = "backgroundReading"
    private let verified = "verifiedReader"
    private var triedRepair = false
    /// Why the last registration of this process did not happen. A look goes on saying it until one is tried again.
    private var refusal: State?
    /// The installation this process registered while the owner had not yet allowed it. Once they do, a look is enough.
    private var awaitingApproval: [String: Data]?

    private enum RegistrationError: Error { case needsApproval }

    private func checkedStatus() async throws -> SMAppService.Status {
        let status = await service.status
        if status == .requiresApproval { throw RegistrationError.needsApproval }
        return status
    }

    var isOn: Bool { defaults.bool(forKey: choice) }

    // Keep one controller per app launch. An actor alone allows another toggle at every await.
    func apply(_ action: Action) async -> State {
        precondition(!Thread.isMainThread)
        // Record Off before the gate: if this process ends first, the next launch carries it out.
        // Absence means no removal is due.
        if action == .set(false) { defaults.set(false, forKey: choice) }
        guard !busy else {
            guard action == .set(false) else { return .busy }
            offPressed = true
            return .waitingForRemoval
        }
        busy = true
        defer { busy = false }
        var state = await perform(action)
        while offPressed {
            offPressed = false
            state = await turnOff()
        }
        return state
    }

    private func perform(_ action: Action) async -> State {
        if action != .set(true), !isOn {
            let offIsDue = defaults.object(forKey: choice) != nil
            if offIsDue, action != .look { return await turnOff() }
            guard await service.status == .enabled else {
                // Off is done, and what macOS has on later is not for this press to remove.
                if !offPressed { defaults.removeObject(forKey: choice) }
                return .off
            }
            guard offIsDue else { return .onWithoutChoice }
            return unanswered > 0 ? .waitingForRemoval : .failed
        }
        guard unanswered == 0 else { return .waitingForRemoval }
        if action == .look, let gone = await gone() { return gone }
        guard !isAdHoc else { return .adHoc }
        guard usesDefaultFolder else { return .otherFolder }
        guard app.resolvingSymlinksInPath().path.hasPrefix(applications.resolvingSymlinksInPath().path + "/")
        else { return .outsideApplications }
        if action == .set(true) { defaults.set(true, forKey: choice) }
        return await check(action)
    }

    /// What macOS says now if it does not have the reader on.
    private func gone() async -> State? {
        switch await service.status {
        case .enabled: nil
        case .requiresApproval: .needsApproval
        case .notFound: refusal ?? .notFound
        default: refusal ?? .notRegistered
        }
    }

    private func turnOff() async -> State {
        defaults.removeObject(forKey: verified)
        // Still try removal after a move. A job already gone can report job-not-found
        // instead of success. Confirm absence without releasing the registration gate.
        if await service.status != .notRegistered, let problem = await remove() {
            let status = await service.status
            guard status == .notRegistered || status == .notFound else { return problem }
        }
        defaults.removeObject(forKey: choice)
        return .off
    }

    private func check(_ action: Action) async -> State {
        do {
            func hash(_ file: String) throws -> Data {
                let bytes = try Data(contentsOf: app.appending(path: "Contents/" + file))
                return Data(SHA256.hash(data: bytes))
            }
            let program = try hash("MacOS/runir-reader")
            let fingerprint = ["path": Data(app.path.utf8), "program": program,
                               "plist": try hash("Library/LaunchAgents/com.styrir.runir.reader.plist")]
            let mark = program.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let status = try await checkedStatus()
            let mayRepair = action != .look && (action != .launch || !triedRepair)
            if status == .enabled, awaitingApproval == fingerprint
                || defaults.dictionary(forKey: verified) as? [String: Data] == fingerprint {
                let alive = try await answers(mark)
                if let gone = await gone() { return gone }
                if alive {
                    awaitingApproval = nil
                    defaults.set(fingerprint, forKey: verified)
                    return .running
                }
                if !mayRepair { return .notAnswering }
            }
            guard isOn, mayRepair else {
                return await gone() ?? (defaults.object(forKey: verified) == nil ? .notVerified : .needsRepair)
            }
            triedRepair = true
            refusal = nil
            awaitingApproval = nil
            defaults.removeObject(forKey: verified)
            if status == .enabled, let problem = await remove() { return problem }
            let ready = try await checkedStatus()
            guard isOn else { return .waitingForRemoval }
            guard ready == .notRegistered || ready == .notFound else { return .failed }
            awaitingApproval = fingerprint
            if let problem = try await register() { return problem }
            guard try await checkedStatus() == .enabled else { return .failed }
            awaitingApproval = nil
            let alive = try await answers(mark)
            if let gone = await gone() { return gone }
            guard alive else { return .notAnswering }
            defaults.set(fingerprint, forKey: verified)
            return .running
        } catch is CocoaError {
            return .incomplete
        } catch RegistrationError.needsApproval {
            return .needsApproval
        } catch {
            return await service.status == .requiresApproval ? .needsApproval : .failed
        }
    }

    /// macOS can keep a record of an earlier build of this app and refuse the new one. Removing that record first
    /// is tried once. Nothing is registered around an owner who does not allow it, or who pressed Off meanwhile.
    private func register(again: Bool = true) async throws -> State? {
        do {
            try await service.register()
            return nil
        } catch {
            let refused = error as NSError
            guard refused.code != kSMErrorLaunchDeniedByUser, await service.status != .requiresApproval else { return .needsApproval }
            let why = Self.reason(refused)
            guard again else {
                refusal = .refused(why)
                return refusal
            }
            if await remove() == .waitingForRemoval { return .waitingForRemoval }
            guard try await checkedStatus() != .enabled else { return .failed }
            guard isOn else { return .waitingForRemoval }
            return try await register(again: false)
        }
    }

    private static func reason(_ error: NSError) -> String {
        minniLog.error("macOS refused the reader: \(error.domain, privacy: .public) \(error.code, privacy: .public) \(error.localizedDescription, privacy: .public)")
        let why = error.code == kSMErrorInvalidSignature ? "because it does not accept how this app is signed"
            : "and says: " + error.localizedDescription
        return "\(why) (error \(error.code))"
    }

    // A timeout ends the wait, never grants permission to register. A late callback
    // releases the gate for a later request without resuming this repair.
    private func remove() async -> State? {
        unanswered += 1
        let (results, sender) = AsyncStream.makeStream(of: Bool.self)
        await service.unregister { [weak self] error in
            Task {
                await self?.answered()
                sender.yield(error == nil)
                sender.finish()
            }
        }
        let deadline = Task { try await Task.sleep(for: removalTimeout); sender.finish() }
        defer { deadline.cancel() }
        for await success in results { return success ? nil : .failed }
        return .waitingForRemoval
    }

    private func answered() { unanswered -= 1 }

    private func answers(_ mark: UInt32) async throws -> Bool {
        // Allow 30 seconds at the reader monitor’s two-second cadence.
        let start = ContinuousClock.now
        for attempt in 0...15 {
            guard isOn else { return false }
            if attempt > 0 { try await Task.sleep(for: interval) }
            if let answer = try? await service.sample(), let date = answer.loginAnswered,
               date > start, answer.programMark == mark { return true }
        }
        return false
    }
}
