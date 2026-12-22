import AppKit
import ApplicationServices
import CoreGraphics
import CSQLite
import Foundation
import MinniCore
import ServiceManagement
import Security
import Darwin
import os

// Content-free operational events; read with `log show --predicate 'subsystem == "com.styrir.minni"'`.
let minniLog = Logger(subsystem: "com.styrir.minni", category: "app")

struct OCRAttemptAccounting {
    static func record(result: OCRRecognitionResult, rateKey: String, title: String, completion: Date,
                       limiter: inout OCRLimiter, durations: inout [Double]) {
        guard result.didAttemptRecognition else { return }
        limiter.recordRecognition(windowKey: rateKey, title: title, now: completion)
        durations.append(result.durationMs)
    }
}

struct OCRContextFence {
    private(set) var identity: [String]?
    private(set) var generation: UInt64 = 0
    mutating func observe(_ identity: [String]?) {
        if self.identity != identity {
            self.identity = identity
            generation &+= 1
        }
    }
}

final class CaptureService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "minni.capture", qos: .utility)
    private let store: EventStore
    private let directory: URL
    private let settings: AgentSettings
    private let ax = AccessibilityReader()
    private let ocr = FocusedWindowOCR()
    private let sessionProbe: any CaptureLockProbe
    private let stop = CaptureStopSignal()
    private var schedule = CaptureSchedule()
    private var captureTick = CaptureTick()
    private var limiter = OCRLimiter()
    private var ocrPending = false
    private static let ocrRelaunchKey = "ocrRecoveryLastRelaunch"
    private var ocrRecovery = OCRRecoveryPolicy(lastRelaunch: UserDefaults.standard.object(forKey: CaptureService.ocrRelaunchKey) as? Date)
    private var ocrContext = OCRContextFence()
    private var clipboardPoll = ClipboardPollState(changeCount: NSPasteboard.general.changeCount)
    private var webCapability = WebCapabilityCache()
    private var captures = 0
    private var insertedKeyframe = 0
    private var insertedDelta = 0
    private var deltaChars = 0
    private var keyframeChars = 0
    private var insertedKeyframeOCR = 0
    private var insertedDeltaOCR = 0
    private var keyframeCharsOCR = 0
    private var deltaCharsOCR = 0
    private var exits = CaptureExitCounter()
    private var metadataDurations: [Double] = []
    private var metadataTicksCapture = 0
    private var metadataTicksClipboard = 0
    private var metadataNodes = 0
    private var metadataAXCalls = 0
    private var walkSkippedRate = 0
    private var walkSkippedWarmup = 0
    private var fastpathTicks = 0
    private var fastpathNoWebFocus = 0
    private var fastpathMs = 0.0
    private var fastpathCalls = 0
    private var inventoryWalks = 0
    private var inventoryMs = 0.0
    private var inventoryIncomplete = 0
    private var textMarkerMs = 0.0
    private var textMarkerErrors = 0
    private var textMarkerTruncated = 0
    private var frontBundleTicks: [String: Int] = [:]
    private var enhanceSets = 0
    private var enhanceResults: [String: Int] = [:]
    private var walkEnds: [AXWalkEndReason: Int] = [:]
    private var predicateSupport: [String: Int] = [:]
    private var axDurations: [Double] = []
    private var ocrDurations: [Double] = []
    private var ocrThumbMs = 0.0
    private var lastPerf = Date()
    private var lastCPU = CaptureService.cpuTime()
    private var timer: DispatchSourceTimer?
    private var observerPID: pid_t = 0
    private var observerGeneration = 0
    private let observerLock = NSLock()
    var onState: @Sendable (MenuCaptureState) -> Void = { _ in }
    var onOCRRecoveryNeeded: @Sendable () -> Void = {}
    var onFront: @Sendable (pid_t, AppIdentity) -> Void = { _, _ in }
    var onSnapshot: @Sendable (pid_t, UInt64, AppIdentity, WindowMetadata) -> Void = { _, _, _, _ in }
    init(store: EventStore, settings: AgentSettings, sessionProbe: any CaptureLockProbe = SystemCaptureLockProbe()) {
        self.store = store; self.settings = settings; directory = settings.directory
        self.sessionProbe = sessionProbe
        ax.shouldStop = { [stop] in stop.stopped() }
    }
    func start() {
        queue.async {
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: 1)
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
            self.capture()
        }
    }
    func stopAndDrain() {
        stop.update { $0.pausedUntil = .distantFuture }
        queue.sync { self.timer?.cancel(); self.timer = nil }
    }
    func trigger() { queue.async { self.capture() } }
    func setPaused(until: Date?) { stop.update { $0.pausedUntil = until }; queue.async { self.schedule.pausedUntil = until; self.capture() } }
    func setLocked(_ value: Bool) { stop.update { $0.locked = value }; queue.async { self.schedule.locked = value; self.capture() } }
    func setScreensaver(_ value: Bool) { stop.update { $0.screensaver = value }; queue.async { self.schedule.screensaver = value; self.capture() } }
    func setAsleep(_ value: Bool) { stop.update { $0.asleep = value }; queue.async { self.schedule.asleep = value; self.capture() } }
    func setDisplayAsleep(_ value: Bool) { stop.update { $0.displayAsleep = value }; queue.async { self.schedule.displayAsleep = value; self.capture() } }
    private func tick() {
        if let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            frontBundleTicks[bundle, default: 0] += 1
        }
        if captureTick.shouldPoll(clock: SystemCaptureClock(), schedule: schedule) { capture() }
        clipboard()
        if Date().timeIntervalSince(lastPerf) >= 60 { flushPerf() }
    }
    private func front() -> (NSRunningApplication, AppIdentity)? {
        guard let running = NSWorkspace.shared.frontmostApplication,
              let bundleID = running.bundleIdentifier else { return nil }
        return (running, AppIdentity(bundleID: bundleID, name: running.localizedName ?? bundleID))
    }
    private func classified(_ running: NSRunningApplication, _ app: AppIdentity) -> AppIdentity {
        guard let bundle = running.bundleURL else { return AppIdentity(bundleID: app.bundleID, name: app.name, webCapable: true) }
        let capability = webCapability.classification(bundle: bundle)
        return AppIdentity(bundleID: app.bundleID, name: app.name, webCapable: capability.webCapable,
                           allowsAppSchemes: capability.allowsAppSchemes,
                           browserDocumentHandler: capability.browserDocumentHandler)
    }
    private func recordMetadata(_ snapshot: AXSnapshot?, bundleID: String, purpose: AXSnapshotPurpose) {
        if purpose == .capture { metadataTicksCapture += 1 }
        if purpose == .clipboard { metadataTicksClipboard += 1 }
        guard let walk = snapshot?.walk else { walkEnds[.axTimeout, default: 0] += 1; return }
        metadataNodes += walk.nodesVisited
        metadataAXCalls += walk.axCalls
        walkEnds[walk.endReason, default: 0] += 1
        let safeID = String(bundleID.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") ? $0 : "_" })
        for (support, count) in walk.predicateCounts {
            predicateSupport["\(safeID):\(support.rawValue)", default: 0] += count
        }
    }
    private func metadataSnapshot(_ running: NSRunningApplication, app: AppIdentity, config: MinniConfig,
                                  purpose: AXSnapshotPurpose = .capture) -> AXSnapshot? {
        let pid = running.processIdentifier
        let engine = running.bundleURL.map { webCapability.classification(bundle: $0).electronOrChromium } ?? false
        ax.prepare(pid: pid, enabled: config.enhanceAccessibilityWhenEmpty, electronOrChromium: engine)
        ax.beginCapture()
        let started = ProcessInfo.processInfo.systemUptime
        let webCapable = CaptureGate(config: config).webCapable(app)
        let snapshot = ax.snapshot(pid: pid, webCapable: webCapable, purpose: purpose,
            trustTopLevel: config.trustsTopLevelWebArea(bundleID: app.bundleID),
            enhanceWhenEmpty: config.enhanceAccessibilityWhenEmpty, electronOrChromium: engine)
        for name in ax.takeEnhancementResults() { enhanceSets += 1; enhanceResults[name, default: 0] += 1 }
        if let skip = ax.lastSkip {
            if case .rate = skip { walkSkippedRate += 1 }
            if case .warmup = skip { walkSkippedWarmup += 1 }
        } else {
            let ms = (ProcessInfo.processInfo.systemUptime - started) * 1_000
            if purpose == .inventory {
                inventoryWalks += 1; inventoryMs += ms
                if snapshot?.walk.complete != true { inventoryIncomplete += 1 }
            } else {
                metadataDurations.append(ms)
                recordMetadata(snapshot, bundleID: app.bundleID, purpose: purpose)
                if webCapable {
                    fastpathTicks += 1; fastpathMs += ms; fastpathCalls += ax.lastFastpathCalls
                    if ax.lastFastpathNoWebFocus { fastpathNoWebFocus += 1 }
                }
            }
        }
        return snapshot
    }
    private func report(_ state: MenuCaptureState) {
        switch state {
        case .checking: break
        default: ocrContext.observe(nil)
        }
        onState(state)
    }

    private func capture() {
        var exit: CaptureExitReason = .noText
        defer { exits.record(exit) }
        let now = Date()
        guard let (running, initialApp) = front() else { exit = .noFrontApp; report(.stopped); return }
        if ocrContext.identity?.first != String(running.processIdentifier) { ocrContext.observe(nil) }
        onFront(running.processIdentifier, initialApp)
        if schedule.stopped(at: now) || sessionProbe.isLockedOrScreenSaving { exit = .stopped; report(schedule.pausedUntil.map { $0 > now ? .paused($0) : .stopped } ?? .stopped); return }
        if !AXIsProcessTrusted() { exit = .axPermission; report(.permission); return }
        guard let config = try? settings.current() else { exit = .configUnavailable; report(.settingsUnreadable); return }
        let gate = CaptureGate(config: config)
        let decision = CaptureDecision(gate: gate, lock: stop)
        if let reason = decision.beforeMetadata(app: initialApp) { exit = .exclusion(reason); report(MenuCaptureState.excluded(reason, app: initialApp, window: WindowMetadata(title: ""))); return }
        let app = classified(running, initialApp)
        guard schedule.trigger(at: ProcessInfo.processInfo.systemUptime) else { exit = .debounceSkip; return }
        let observed = metadataSnapshot(running, app: app, config: config)
        if let skip = ax.lastSkip { exit = skip == .rate ? .rateSkip : .warmupSkip; return }
        guard let snapshot = observed else { exit = stop.stopped() ? .stopped : .focusUnavailable; report(stop.stopped() ? .stopped : .windowUnavailable); return }
        let window = snapshot.metadata
        ocrContext.observe([String(running.processIdentifier), String(snapshot.windowKey), window.title]
            + window.webAreaURLs.sorted())
        onSnapshot(running.processIdentifier, snapshot.windowKey, app, window)
        let nonWebIncomplete = NonWebOCRPolicy.permits(window: window, discoveredDocumentPaths: snapshot.walk.documentPaths,
            app: app, gate: gate, strict: config.strictNonWebOCR)
        if let reason = gate.checkWindow(window, app: app), !(reason == .incompleteMetadata && nonWebIncomplete) {
            exit = reason == .pageNotReadable && snapshot.usedWindowFallback ? .noWebFocus : .exclusion(reason)
            report(MenuCaptureState.excluded(reason, app: app, window: window, config: config)); return
        }
        if snapshot.walk.documentPaths.contains(where: gate.excludedDocumentPath) { exit = .personalAreas; report(.uncertainArea); return }
        guard !window.treeEmpty else { exit = .treeEmpty; report(.windowUnavailable); return }
        let focus = ax.focusStatus(snapshot.window, pid: running.processIdentifier)
        let fallbackFocus = snapshot.usedWindowFallback && focus == .unavailable && !snapshot.webRoots.isEmpty
        guard focus != .unavailable || fallbackFocus || nonWebIncomplete else { exit = .focusUnavailable; report(.windowUnavailable); return }
        let state = CaptureState(secureField: focus == .secure)
        guard focus != .secure else { exit = .secureField; report(.passwordField); return }
        let readResult: (AXContentSelection, Double, Double)?
        if nonWebIncomplete { readResult = (AXContentSelection(text: nil), 0, 0) }
        else {
            guard !sessionProbe.isLockedOrScreenSaving else { exit = .stopped; report(.stopped); return }
            let (contentDecision, result) = decision.gatedRead(app: app, window: window, secureFocus: false) { _ in
                ax.text(snapshot: snapshot, pid: running.processIdentifier)
            }
            guard case .allowed = contentDecision else { exit = .stopped; report(.stopped); return }
            readResult = result
        }
        observe(pid: running.processIdentifier)
        guard let (selection, duration, markerDuration) = readResult else { exit = .stopped; return }
        axDurations.append(duration)
        textMarkerMs += markerDuration
        textMarkerErrors += selection.markerErrors
        textMarkerTruncated += selection.markerTruncated
        guard !stop.stopped() else { exit = .stopped; return }
        let axTextObtained = !(selection.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if let text = selection.text, !selection.needsOCR {
            let confirmedFocus = ax.focusStatus(snapshot.window, pid: running.processIdentifier)
            guard confirmedFocus == .safe || (fallbackFocus && confirmedFocus == .unavailable) else {
                exit = .focusUnavailable; report(.windowUnavailable); return
            }
            exit = insert(text: text, kind: "ax", app: app, window: window, state: state)
            if selection.source == .textMarker && (exit == .inserted || exit == .insertedKeyframe || exit == .insertedDelta || exit == .dedupe) { exit = .textMarker }
            if let next = MenuCaptureState.afterRead(exit, appName: app.name) { report(next) }
            return
        }
        guard decision.beforeOCR(), !sessionProbe.isLockedOrScreenSaving else {
            exit = .stopped; report(.stopped); return
        }
        let ocrFocus = ax.focusStatus(snapshot.window, pid: running.processIdentifier)
        guard ocrFocus == .safe || (fallbackFocus && ocrFocus == .unavailable) || (nonWebIncomplete && ocrFocus == .unavailable) else {
            exit = ocrFocus == .secure ? .secureField : .focusUnavailable
            report(ocrFocus == .secure ? .passwordField : .windowUnavailable)
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            exit = .ocrNoPermission
            if let next = MenuCaptureState.afterRead(exit, appName: app.name, textObtained: axTextObtained) { report(next) }
            return
        }
        let rateKey = "\(running.processIdentifier):\(snapshot.windowKey)"
        guard !ocrPending, limiter.allows(windowKey: rateKey, title: window.title, now: now) else {
            exit = .ocrRateLimited
            if let next = MenuCaptureState.afterRead(exit, appName: app.name) { report(next) }
            return
        }
        let checkedGeometry = gate.webCapable(app) ? ax.cropGeometry(snapshot) : nil
        let checkedFrames = checkedGeometry?.areas
        let ocrInventory: AXSnapshot?
        if gate.webCapable(app) && checkedFrames != nil {
            guard let rechecked = ax.confirmCheckedAreas(snapshot, pid: running.processIdentifier,
                    trustTopLevel: config.trustsTopLevelWebArea(bundleID: app.bundleID)),
                  gate.checkWindow(rechecked.metadata, app: app) == nil,
                  rechecked.frames == checkedFrames,
                  rechecked.windowFrame == checkedGeometry?.window else {
                exit = .ocrDeniedInventory
                if let next = MenuCaptureState.afterRead(exit, appName: app.name, textObtained: axTextObtained) { report(next) }
                return
            }
            ocrInventory = nil
        } else if gate.webCapable(app) {
            ocrInventory = metadataSnapshot(running, app: app, config: config, purpose: .inventory)
            guard let inventory = ocrInventory, inventory.windowKey == snapshot.windowKey,
                  OCRInventoryPolicy.permits(fast: window, inventory: inventory.metadata, app: app, gate: gate) else {
                exit = .ocrDeniedInventory
                if let next = MenuCaptureState.afterRead(exit, appName: app.name, textObtained: axTextObtained) { report(next) }
                return
            }
            guard OCRSnapshotMatch.sameWindow(before: window, after: inventory.metadata, webCapable: true) else {
                exit = .ocrDeniedInventory
                if let next = MenuCaptureState.afterRead(exit, appName: app.name, textObtained: axTextObtained) { report(next) }
                return
            }
        } else { ocrInventory = nil }
        exit = .ocrScheduled
        if let next = MenuCaptureState.afterRead(exit, appName: app.name) { report(next) }
        ocrPending = true
        let inventoryMetadata = ocrInventory?.metadata
        let stopGeneration = stop.generation
        let contextGeneration = ocrContext.generation
        let windowID = snapshot.windowID, windowKey = snapshot.windowKey
        let focusedWindowFrame = checkedGeometry?.window ?? ax.windowFrame(snapshot)
        Task.detached(priority: .utility) { [self] in
            guard decision.beforeOCR(), !self.sessionProbe.isLockedOrScreenSaving else {
                self.queue.async { self.exits.record(.ocrCancelled); self.ocrPending = false }
                return
            }
            let result = await self.ocr.recognize(pid: running.processIdentifier,
                title: window.title, windowID: windowID, focusedWindowFrame: focusedWindowFrame, checkedFrames: checkedFrames,
                checkedWindowFrame: checkedGeometry?.window)
            self.queue.async {
                var ocrExit: CaptureExitReason = .ocrConfirmStopped
                defer {
                    self.exits.record(ocrExit)
                    self.ocrPending = false
                }
                OCRAttemptAccounting.record(result: result, rateKey: rateKey, title: window.title,
                    completion: Date(), limiter: &self.limiter, durations: &self.ocrDurations)
                if result.didAttemptRecognition,
                   self.ocrRecovery.record(recognitionFailed: result.failure == .ocrRecognitionFailed, now: Date()) {
                    UserDefaults.standard.set(self.ocrRecovery.lastRelaunch, forKey: Self.ocrRelaunchKey)
                    self.onOCRRecoveryNeeded()
                }
                guard self.ocrContext.generation == contextGeneration,
                      self.stop.generation == stopGeneration,
                      !self.schedule.stopped(at: Date()),
                      !self.stop.stopped(), !self.sessionProbe.isLockedOrScreenSaving else { return }
                guard let current = self.front(), current.0.processIdentifier == running.processIdentifier,
                      current.1.bundleID == app.bundleID else { ocrExit = .ocrConfirmFrontChanged; return }
                guard let currentConfig = try? self.settings.current() else {
                    ocrExit = .ocrConfirmConfigUnavailable; return
                }
                guard let recognized = result.text, !recognized.isEmpty else {
                    ocrExit = result.failure ?? (result.didAttemptRecognition ? .ocrEmpty : .ocrCaptureFailed)
                    let currentGate = CaptureGate(config: currentConfig)
                    guard currentGate.checkApp(app) == nil,
                          let fresh = self.metadataSnapshot(running, app: app, config: currentConfig, purpose: .confirmation),
                          fresh.windowKey == snapshot.windowKey else { return }
                    let freshIncomplete = NonWebOCRPolicy.permits(window: fresh.metadata,
                        discoveredDocumentPaths: fresh.walk.documentPaths, app: app,
                        gate: currentGate, strict: currentConfig.strictNonWebOCR)
                    guard !nonWebIncomplete || freshIncomplete,
                          !fresh.walk.documentPaths.contains(where: currentGate.excludedDocumentPath) else { return }
                    let prior = nonWebIncomplete ? WindowMetadata(title: window.title, documentPath: window.documentPath) : window
                    let confirmed = nonWebIncomplete ? WindowMetadata(title: fresh.metadata.title, documentPath: fresh.metadata.documentPath) : fresh.metadata
                    guard OCRSnapshotMatch.sameWindow(before: prior, after: confirmed, webCapable: currentGate.webCapable(app)),
                          currentGate.checkWindow(confirmed, app: app) == nil else { return }
                    if let next = MenuCaptureState.afterRead(ocrExit, appName: app.name, textObtained: axTextObtained) { self.report(next) }
                    return
                }
                let freshChecked = checkedFrames == nil ? nil : self.ax.confirmCheckedAreas(snapshot,
                    pid: running.processIdentifier,
                    trustTopLevel: currentConfig.trustsTopLevelWebArea(bundleID: app.bundleID))
                let fresh = checkedFrames == nil
                    ? self.metadataSnapshot(running, app: app, config: currentConfig,
                        purpose: gate.webCapable(app) ? .inventory : .confirmation) : nil
                guard let freshMetadata = freshChecked?.metadata ?? fresh?.metadata,
                      let freshAXWindow = freshChecked?.window ?? fresh?.window,
                      (fresh?.windowKey ?? windowKey) == windowKey,
                      freshMetadata.title == window.title else { ocrExit = .ocrConfirmWindowChanged; return }
                if windowID == nil, let focusedWindowFrame, checkedFrames == nil {
                    guard let fresh, OCRWindowMatch.confirmsGeometry(original: focusedWindowFrame,
                        captured: result.windowFrame, current: self.ax.windowFrame(fresh)) else {
                        ocrExit = .ocrConfirmWindowChanged; return
                    }
                }
                let freshNonWebIncomplete = NonWebOCRPolicy.permits(window: freshMetadata,
                    discoveredDocumentPaths: fresh?.walk.documentPaths ?? [], app: app,
                    gate: CaptureGate(config: currentConfig), strict: currentConfig.strictNonWebOCR)
                guard !nonWebIncomplete || freshNonWebIncomplete else { ocrExit = .ocrConfirmGateDenied; return }
                guard !(fresh?.walk.documentPaths ?? []).contains(where: CaptureGate(config: currentConfig).excludedDocumentPath) else {
                    ocrExit = .ocrConfirmGateDenied; return
                }
                let freshWindow = freshNonWebIncomplete
                    ? WindowMetadata(title: freshMetadata.title, documentPath: freshMetadata.documentPath)
                    : freshMetadata
                let focus = self.ax.focusStatus(freshAXWindow, pid: running.processIdentifier)
                guard focus == .safe || (focus == .unavailable &&
                    (snapshot.usedWindowFallback && checkedFrames != nil ||
                     (fresh?.usedWindowFallback == true && !(fresh?.webRoots.isEmpty ?? true)) || freshNonWebIncomplete)) else {
                    ocrExit = .ocrConfirmFocusUnavailable; return
                }
                let freshDecision = CaptureDecision(gate: CaptureGate(config: currentConfig), lock: self.stop)
                if freshDecision.gate.webCapable(app) {
                    if let checkedFrames {
                        guard freshChecked?.frames == checkedFrames,
                              freshChecked?.windowFrame == checkedGeometry?.window else {
                            ocrExit = .ocrDeniedInventory; return
                        }
                    } else {
                        guard let inventoryMetadata,
                              let fresh,
                              OCRInventoryPolicy.permits(fast: freshWindow, inventory: fresh.metadata,
                                  app: app, gate: freshDecision.gate),
                              OCRSnapshotMatch.sameWindow(before: inventoryMetadata, after: fresh.metadata,
                                  webCapable: true) else { ocrExit = .ocrDeniedInventory; return }
                    }
                }
                let priorWindow = nonWebIncomplete ? WindowMetadata(title: window.title, documentPath: window.documentPath) : window
                guard freshDecision.afterOCR(recognized, app: app, window: freshWindow, secureFocus: false) != nil,
                      OCRSnapshotMatch.sameWindow(before: priorWindow, after: freshWindow, webCapable: freshDecision.gate.webCapable(app)),
                      !freshWindow.treeEmpty else { ocrExit = .ocrConfirmGateDenied; return }
                guard let stillFront = self.front(), stillFront.0.processIdentifier == running.processIdentifier,
                      stillFront.1.bundleID == app.bundleID else { ocrExit = .ocrConfirmFrontChanged; return }
                let insertion = self.insert(text: recognized, kind: "ocr", app: app, window: freshWindow,
                                            state: CaptureState(), ocrObservation: result.observation)
                if insertion == .inserted || insertion == .insertedKeyframe || insertion == .insertedDelta {
                    ocrExit = .ocrInserted
                } else { ocrExit = insertion }
                if let next = MenuCaptureState.afterRead(ocrExit, appName: app.name) { self.report(next) }
            }
        }
    }
    @discardableResult func insert(text: String, kind: String, app: AppIdentity, window: WindowMetadata,
                                           state: CaptureState,
                                           ocrObservation: OCRObservationAcquisition? = nil) -> CaptureExitReason {
        do {
            let safeText = TextMask.credentials(text)
            guard let config = try? settings.current() else { return .configUnavailable }
            guard !stop.stopped(), !sessionProbe.isLockedOrScreenSaving else { return .stopped }
            let gate = CaptureGate(config: config)
            guard let content = try gate.capture(app: app, window: window, state: state, read: { _ in safeText }) else {
                if state.secureField { return .secureField }
                return (gate.checkApp(app) ?? gate.checkWindow(window, app: app)).map(CaptureExitReason.exclusion) ?? .insertFailed
            }
            let input = EventInput(ts: Clock.milliseconds(), app: app.name, bundleID: app.bundleID, windowTitle: window.title, url: window.url, kind: kind, text: safeText)
            // The store may have to wait for another writer. It asks the gate again after that, and only
            // then takes the stop lock: Pause never waits for the store, and once Pause returns nothing
            // more is stored.
            let stored = try store.insertCapturedEventResult(input, content: content, state: state, ocrObservation: ocrObservation,
                                                             settings: settings.current) { insert in
                try stop.withRunning { sessionProbe.isLockedOrScreenSaving ? nil : try insert() } ?? nil
            }
            let result: CaptureExitReason
            switch stored {
            case .insertedKeyframe(let chars):
                insertedKeyframe += 1; keyframeChars += chars
                if kind == "ocr" { insertedKeyframeOCR += 1; keyframeCharsOCR += chars }
                result = .insertedKeyframe
            case .insertedDelta(let chars):
                insertedDelta += 1; deltaChars += chars
                if kind == "ocr" { insertedDeltaOCR += 1; deltaCharsOCR += chars }
                result = .insertedDelta
            case .nearDuplicate: result = .nearDuplicate
            case .inserted: result = .inserted
            case .dedupe: result = .dedupe
            case .stopped: result = .stopped
            }
            if stored.didInsert { captures += 1 }
            return result
        } catch { return .insertFailed /* Fail closed. Capture errors never include content or paths. */ }
    }
    private func clipboard() {
        var exit: CaptureExitReason = .clipboardDenied
        defer { exits.record(exit) }
        let board = NSPasteboard.general
        let changeCount = board.changeCount
        guard !schedule.stopped(at: Date()), !stop.stopped(), !sessionProbe.isLockedOrScreenSaving else {
            exit = .clipboardStopped
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        guard let (running, initialApp) = front() else {
            exit = .clipboardNoFrontApp
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        guard AXIsProcessTrusted() else {
            exit = .clipboardAXUntrusted
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        guard let config = try? settings.current() else {
            exit = .clipboardConfigUnavailable
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        let gate = CaptureGate(config: config)
        guard gate.checkApp(initialApp) == nil else {
            exit = .excludedApp
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        let app = classified(running, initialApp)
        let observed = metadataSnapshot(running, app: app, config: config, purpose: .clipboard)
        if let skip = ax.lastSkip {
            exit = skip == .rate ? .rateSkip : .warmupSkip
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        guard let snapshot = observed else {
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        let walkedAt = ProcessInfo.processInfo.systemUptime
        let window = snapshot.metadata
        let current = ClipboardPolicy.Snapshot(pid: running.processIdentifier, windowKey: snapshot.windowKey, urls: window.webAreaURLs)
        let windowReason = gate.checkWindow(window, app: app)
        guard windowReason == nil, !window.treeEmpty,
              !snapshot.walk.documentPaths.contains(where: gate.excludedDocumentPath) else {
            exit = windowReason.map(CaptureExitReason.exclusion) ?? (window.treeEmpty ? .treeEmpty : .personalAreas)
            clipboardPoll.skipped(changeCount: changeCount)
            return
        }
        let focus = ax.focusStatus(snapshot.window, pid: running.processIdentifier)
        let state = CaptureState(paused: schedule.stopped(at: Date()) || stop.stopped(),
                                 locked: sessionProbe.isLockedOrScreenSaving, secureField: focus == .secure)
        guard focus == .safe else {
            exit = focus == .secure ? .secureField : .focusUnavailable
            _ = clipboardPoll.observed(changeCount: changeCount, snapshot: current, allowed: false,
                focusStatus: focus, now: walkedAt, webCapable: gate.webCapable(app))
            return
        }
        let types = board.types?.map(\.rawValue) ?? []
        guard ClipboardPolicy.eligible(types: types),
              case .allowed = gate.authorizeClipboard(app: app, window: window, pasteboardTypes: types, state: state) else {
            exit = .clipboardDenied
            _ = clipboardPoll.observed(changeCount: changeCount, snapshot: current, allowed: false,
                focusStatus: focus, now: walkedAt, webCapable: gate.webCapable(app))
            return
        }
        guard clipboardPoll.observed(changeCount: changeCount, snapshot: current, allowed: true,
            focusStatus: focus, now: walkedAt, webCapable: gate.webCapable(app)) else { exit = .clipboardUnchanged; return }
        guard board.changeCount == changeCount, !stop.stopped(), !sessionProbe.isLockedOrScreenSaving,
              let text = board.string(forType: .string), !text.isEmpty else { exit = .clipboardDenied; return }
        guard board.changeCount == changeCount,
              let stillFront = front(), stillFront.0.processIdentifier == running.processIdentifier else { exit = .clipboardDenied; return }
        exit = insert(text: text, kind: "clipboard", app: app, window: window, state: state)
    }
    private func observe(pid: pid_t) {
        guard observerPID != pid else { return }
        observerPID = pid
        observerLock.lock(); observerGeneration += 1
        let generation = observerGeneration
        observerLock.unlock()
        let thread = Thread { [weak self] in
            guard let self else { return }
            var observer: AXObserver?
            guard AXObserverCreate(pid, { _, element, notification, refcon in
                guard let refcon else { return }
                let service = Unmanaged<CaptureService>.fromOpaque(refcon).takeUnretainedValue()
                service.trigger()
            }, &observer) == .success, let observer else { return }
            let app = AXUIElementCreateApplication(pid)
            let context = Unmanaged.passUnretained(self).toOpaque()
            for name in ["AXFocusedWindowChanged", "AXTitleChanged", "AXFocusedUIElementChanged", "AXValueChanged"] {
                _ = AXObserverAddNotification(observer, app, name as CFString, context)
            }
            var rawWindow: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, "AXFocusedWindow" as CFString, &rawWindow) == .success,
               let window = rawWindow, CFGetTypeID(window) == AXUIElementGetTypeID() {
                let element = (window as! AXUIElement)
                for name in ["AXTitleChanged", "AXFocusedUIElementChanged"] {
                    _ = AXObserverAddNotification(observer, element, name as CFString, context)
                }
            }
            var rawFocus: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, "AXFocusedUIElement" as CFString, &rawFocus) == .success,
               let focus = rawFocus, CFGetTypeID(focus) == AXUIElementGetTypeID() {
                _ = AXObserverAddNotification(observer, (focus as! AXUIElement), "AXValueChanged" as CFString, context)
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
            while self.isCurrentObserver(generation) {
                CFRunLoopRunInMode(.defaultMode, 2, false)
            }
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        thread.qualityOfService = .utility
        thread.start()
    }
    private func isCurrentObserver(_ generation: Int) -> Bool {
        observerLock.lock(); defer { observerLock.unlock() }
        return observerGeneration == generation
    }
    private static func cpuTime() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ value: timeval) -> Double { Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
    private func flushPerf() {
        let now = Date(), cpu = Self.cpuTime()
        let dominant = frontBundleTicks.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key ?? "unknown"
        let minute = PerfMinute(timestamp: now, captures: captures, axDurationsMs: axDurations, ocrDurationsMs: ocrDurations, cpuSeconds: max(0, cpu - lastCPU), ocrThumbMs: ocrThumbMs, metadataDurationsMs: metadataDurations,
                                metadataTicksCapture: metadataTicksCapture, metadataTicksClipboard: metadataTicksClipboard,
                                metadataNodes: metadataNodes, metadataAXCalls: metadataAXCalls, walkEnds: walkEnds, predicateSupport: predicateSupport,
                                enhanceSets: enhanceSets, enhanceResults: enhanceResults, walkSkippedRate: walkSkippedRate,
                                walkSkippedWarmup: walkSkippedWarmup, dominantBundleID: dominant,
                                fastpathTicks: fastpathTicks, fastpathNoWebFocus: fastpathNoWebFocus,
                                fastpathMs: fastpathMs, fastpathCalls: fastpathCalls,
                                inventoryWalks: inventoryWalks, inventoryMs: inventoryMs,
                                inventoryIncomplete: inventoryIncomplete, textMarkerMs: textMarkerMs,
                                textMarkerErrors: textMarkerErrors, textMarkerTruncated: textMarkerTruncated,
                                insertedKeyframe: insertedKeyframe, insertedDelta: insertedDelta,
                                deltaChars: deltaChars, keyframeChars: keyframeChars,
                                insertedKeyframeOCR: insertedKeyframeOCR, insertedDeltaOCR: insertedDeltaOCR,
                                keyframeCharsOCR: keyframeCharsOCR, deltaCharsOCR: deltaCharsOCR,
                                exitReasons: exits.drain())
        try? PerfLog.append(minute, directory: directory)
        captures = 0; insertedKeyframe = 0; insertedDelta = 0; deltaChars = 0; keyframeChars = 0; insertedKeyframeOCR = 0; insertedDeltaOCR = 0; keyframeCharsOCR = 0; deltaCharsOCR = 0; axDurations = []; metadataDurations = []; ocrDurations = []; ocrThumbMs = 0; metadataTicksCapture = 0; metadataTicksClipboard = 0; metadataNodes = 0; metadataAXCalls = 0; walkEnds = [:]; predicateSupport = [:]; enhanceSets = 0; enhanceResults = [:]; walkSkippedRate = 0; walkSkippedWarmup = 0; fastpathTicks = 0; fastpathNoWebFocus = 0; fastpathMs = 0; fastpathCalls = 0; inventoryWalks = 0; inventoryMs = 0; inventoryIncomplete = 0; textMarkerMs = 0; textMarkerErrors = 0; textMarkerTruncated = 0; frontBundleTicks = [:]; lastPerf = now; lastCPU = cpu
    }
}

@MainActor final class ForgetSheet: NSObject, NSWindowDelegate {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let mode = NSPopUpButton(frame: NSRect(x: 22, y: 145, width: 356, height: 26))
    private let start = NSDatePicker(frame: NSRect(x: 22, y: 90, width: 170, height: 28))
    private let end = NSDatePicker(frame: NSRect(x: 205, y: 90, width: 170, height: 28))
    private let apps: [String]
    private let domains: [String]
    init(apps: [String], domains: [String]) {
        self.apps = apps; self.domains = domains
        super.init()
        panel.title = "Forget captures"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.delegate = self
        panel.contentView?.addSubview(mode)
        mode.addItems(withTitles: ["All apps and sites"] + apps.map { "App · \($0)" } + domains.map { "Site · \($0)" })
        let fromLabel = NSTextField(labelWithString: "From")
        fromLabel.frame = NSRect(x: 22, y: 121, width: 170, height: 18)
        let toLabel = NSTextField(labelWithString: "To")
        toLabel.frame = NSRect(x: 205, y: 121, width: 170, height: 18)
        panel.contentView?.addSubview(fromLabel); panel.contentView?.addSubview(toLabel)
        for picker in [start, end] {
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = [.yearMonthDay, .hourMinute]
            panel.contentView?.addSubview(picker)
        }
        start.dateValue = Date().addingTimeInterval(-3_600)
        end.dateValue = Date()
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelAction))
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: 208, y: 24, width: 80, height: 30)
        let forget = NSButton(title: "Forget", target: self, action: #selector(forgetAction))
        forget.frame = NSRect(x: 296, y: 24, width: 82, height: 30)
        forget.keyEquivalent = "\r"
        forget.hasDestructiveAction = true
        panel.contentView?.addSubview(cancel)
        panel.contentView?.addSubview(forget)
    }
    nonisolated static func apply(_ choice: (mode: Int, start: Int64, end: Int64), apps: [String], domains: [String], to store: EventStore) throws {
        if choice.mode == 0 { try store.forgetRange(start: choice.start, end: choice.end, allSources: false) }
        else if choice.mode <= apps.count { try store.forgetApp(apps[choice.mode - 1], start: choice.start, end: choice.end) }
        else { try store.forgetDomain(domains[choice.mode - 1 - apps.count], start: choice.start, end: choice.end) }
    }

    func present() -> (mode: Int, start: Int64, end: Int64)? {
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let result = NSApp.runModal(for: panel)
        panel.orderOut(nil)
        guard result == .OK else { return nil }
        return (mode.indexOfSelectedItem, Clock.milliseconds(start.dateValue), Clock.milliseconds(end.dateValue))
    }
    @objc private func forgetAction() { NSApp.stopModal(withCode: .OK) }
    @objc private func cancelAction() { NSApp.stopModal(withCode: .cancel) }
    func windowWillClose(_ notification: Notification) { NSApp.stopModal(withCode: .cancel) }
}

/// `UserDefaults` is safe to use from any thread; it is only not marked so.
private struct UncheckedDefaults: @unchecked Sendable { let value: UserDefaults; init(_ value: UserDefaults) { self.value = value } }

@MainActor final class MinniApplication: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private weak var statusButton: NSButton?
    private var rune: NSImage?
    private var openingWindow = false
    var bundleURL = Bundle.main.bundleURL
    var menuAccess = { (AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(), SMAppService.mainApp.status == .enabled) }
    var launchWindow: @MainActor (URL, NSWorkspace.OpenConfiguration, @escaping @MainActor (String?) -> Void) -> Void = { url, configuration, done in
        Task {
            if let problem = await MinniApplication.checkCompanion(url) { return done(problem) }
            do {
                let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                guard opened.bundleURL?.path == url.path else { return done("A different copy of Rúnir opened.") }
                done(nil)
            } catch { done("The Rúnir window could not be opened.") }
        }
    }

    @concurrent private static func checkCompanion(_ url: URL) async -> String? {
        let id = "com.styrir.runir.companion"
        let outer = Bundle.main.bundleURL
        let executable = url.appending(path: "Contents/MacOS/RunirCompanion")
        var code: SecStaticCode?
        guard executable.resolvingSymlinksInPath().path == executable.path,
              let child = Bundle(url: url), child.bundleIdentifier == id,
              child.executableURL?.path == executable.path,
              SecStaticCodeCreateWithPath(outer as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), nil) == errSecSuccess
        else { return "The copy of Rúnir inside this app is missing or could not be verified." }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
        guard running.count <= 1, running.allSatisfy({ $0.bundleURL?.path == url.path })
        else { return "Quit the other copy of Rúnir before opening this window." }
        return nil
    }
    private var service: CaptureService?
    private var store: EventStore?
    /// For what the main thread reads. A capture on `store` can wait seconds for another writer.
    private var menuStore: EventStore?
    /// Tests set these two first, and never use the real ones.
    var directory = DataDirectory.url()
    var defaults = UserDefaults.standard
    /// The switch for background reading. It says "not available" until a launch has found this app really signed.
    var readerSwitch = ReaderSwitch(controller: nil)
    var readerRows: [NSMenuItem] = []
    weak var readerMenu: NSMenu?
    private static let unsavedKey = "unsavedSettingsChanges"
    private(set) lazy var settings: AgentSettings = {
        let defaults = UncheckedDefaults(defaults), key = Self.unsavedKey
        let unsaved = defaults.value.data(forKey: key).flatMap { try? JSONDecoder().decode([SettingsChange].self, from: $0) } ?? []
        let settings = AgentSettings(directory: directory, unsaved: unsaved) { changes in
            if changes.isEmpty { defaults.value.removeObject(forKey: key) }
            else { defaults.value.set(try? JSONEncoder().encode(changes), forKey: key) }
        }
        settings.onUpdate = { [weak self] in Task { @MainActor in self?.settingsUpdated() } }
        return settings
    }()
    private var registry: ConsumerRegistry?
    private var server: MCPHTTPServer?
    private var state: MenuCaptureState = .stopped { didSet { updateIcon() } }
    var frontApp: AppIdentity?
    private var frontPID: pid_t?
    private var frontWindowKey: UInt64?
    private var frontWindow: WindowMetadata?
    private var browserHosts = BrowserHostCache()
    private var currentBrowserHost: String? {
        guard let app = frontApp, let pid = frontPID, let key = frontWindowKey else { return nil }
        let host = browserHosts.host(pid: pid, window: key, urls: frontWindow?.webAreaURLs ?? [])
        return MenuSiteExclusion.showsSiteItem(app: app, host: host) ? host : nil
    }
    private var flashUntil: Date?
    private var purgeTimer: Timer?
    private var snapshotTimer: Timer?
    private var startRetry: Timer?
    private var portTaken = false
    private var databaseIssue: String?
    private lazy var consentPrompt: ConsentPrompt = {
        let prompt = ConsentPrompt()
        prompt.onAnswer = { [weak self] bundleID, name, allow in self?.decide(bundleID: bundleID, name: name, allow: allow, source: .prompt) }
        return prompt
    }()
    private var appsWindowOpened = false
    private lazy var appsWindow: AppsWindow = {
        let window = AppsWindow(load: { [weak self] in
            (try? self?.settings.current(), (try? self?.menuStore?.lastCapturedByApp()) ?? [:])
        }, change: { [weak self] change in self?.change(change) })
        window.onForget = { [weak self] in self?.showForget() }
        return window
    }()
    private(set) var promptState = ConsentPromptState()
    private static let askedAtKey = "consentAskedAt"
    func startReader(_ makeController: (URL) async -> BackgroundReading?) async {
        // Even a pending Off can remove a job at launch. Without our plist keep the disabled switch.
        let job = bundleURL.appending(path: "Contents/Library/LaunchAgents/com.styrir.runir.reader.plist")
        let bundled = await Task.detached {
            (try? job.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.value
        if bundled {
            let controller = await makeController(bundleURL)
            readerSwitch = ReaderSwitch(controller: controller, openLoginItems: { SMAppService.openSystemSettingsLoginItems() })
        }
        connectReaderSwitch()
    }
    var startServices: @MainActor (MinniApplication, NSMenu) -> NSButton? = { $0.startMenuAgent(menu: $1) }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        attach(menu, button: startServices(self, menu), rune: nil)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openCompanion()
        return false
    }
    private func startMenuAgent(menu: NSMenu) -> NSButton? {
        NSApp.setActivationPolicy(.accessory)
        Task {
            await startReader { app in
                await BackgroundReading.forLaunch(of: app, arguments: CommandLine.arguments,
                    usesDefaultFolder: DataDirectory.url() == DataDirectory.standard, defaults: .standard)
            }
        }
        let askedAt = (UserDefaults.standard.dictionary(forKey: Self.askedAtKey) as? [String: Double] ?? [:]).mapValues { Date(timeIntervalSince1970: $0) }
        promptState = ConsentPromptState(asked: ConsentPromptState.carriedOver(askedAt: askedAt,
            lastRecoveryRelaunch: UserDefaults.standard.object(forKey: "ocrRecoveryLastRelaunch") as? Date, now: Date()))
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu
        Task {
            let data = await Task.detached {
                try? Data(contentsOf: Bundle.main.bundleURL.appending(path: "Contents/Resources/StatusTemplate.png"))
            }.value
            if let data, let image = NSImage(data: data) { setRune(image) }
        }
        startRuntime()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(activity), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displaySleeping), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displayWaking), name: NSWorkspace.screensDidWakeNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        for (name, selector) in [("com.apple.screenIsLocked", #selector(locked)), ("com.apple.screenIsUnlocked", #selector(unlocked)), ("com.apple.screensaver.didstart", #selector(screensaverStarted)), ("com.apple.screensaver.didstop", #selector(screensaverStopped))] {
            distributed.addObserver(self, selector: selector, name: NSNotification.Name(name), object: nil)
        }
        return item.button
    }
    /// In force before capture starts, saved or not: an app nobody was asked about is never captured
    /// because the settings could not be written.
    func startPerAppConsent(_ store: EventStore) throws {
        guard try settings.current().appDecisions == nil else { return }
        let captured = Dictionary(try store.capturedApps().map { ($0.bundleID, $0.name) }, uniquingKeysWith: { first, _ in first })
        settings.change(.startPerAppConsent(captured: captured, at: Clock.milliseconds())) {
            minniLog.notice("Per-app consent on: \(captured.count, privacy: .public) captured apps carried over")
        }
    }
    private func startRuntime() {
        // Nothing starts on settings that cannot be read. The owner may be repairing them, so look again.
        guard (try? settings.current()) != nil else {
            state = .settingsUnreadable
            minniLog.error("Start waits: the settings cannot be read")
            startRetry = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in Task { @MainActor in self?.startRuntime() } }
            return
        }
        do {
            databaseIssue = nil
            let dir = directory
            let store = try EventStore(directory: dir)
            let registry = try ConsumerRegistry(directory: dir)
            self.store = store; self.registry = registry
            menuStore = try EventStore(directory: dir)
            try startPerAppConsent(store)
            let service = CaptureService(store: store, settings: settings)
            service.onState = { [weak self] next in Task { @MainActor in
                guard let self else { return }
                if case .checking(let name) = next {
                    self.state = self.state.pendingRead(appName: name)
                    return
                }
                if case .capturing(let name) = next, let front = self.frontApp, front.name != name { return }
                if case .excluded(let name) = next, let front = self.frontApp, front.name != name { return }
                if case .waiting(let name) = next, let front = self.frontApp, front.name != name { return }
                self.state = next
            } }
            service.onFront = { [weak self] pid, app in Task { @MainActor in
                guard let self else { return }
                if self.frontPID != pid || self.frontApp?.bundleID != app.bundleID || self.frontApp?.name != app.name {
                    self.frontWindow = nil; self.frontWindowKey = nil
                    self.state = self.state.frontChanged(to: app.name)
                }
                self.frontPID = pid; self.frontApp = app
                self.updatePrompt(for: app)
            } }
            service.onSnapshot = { [weak self] pid, key, app, window in Task { @MainActor in
                if let self, self.frontPID != pid || self.frontWindowKey != key ||
                    self.frontWindow?.title != window.title ||
                    Set(self.frontWindow?.webAreaURLs ?? []) != Set(window.webAreaURLs) {
                    self.state = .checking(app.name)
                }
                self?.frontPID = pid; self?.frontApp = app; self?.frontWindow = window; self?.frontWindowKey = key
                self?.browserHosts.record(pid: pid, window: key, urls: window.webAreaURLs)
            } }
            service.onOCRRecoveryNeeded = { Task { @MainActor in MinniApplication.relaunchForOCRRecovery() } }
            self.service = service
            service.start()
            let server = MCPHTTPServer(handler: MCPHandler(store: store, registry: registry, config: try DataDirectory.loadConfig(at: dir)))
            self.server = server
            DispatchQueue.global(qos: .utility).async { [weak self] in
                do { try server.start(port: 39410) }
                catch {
                    minniLog.error("MCP server start failed: \(String(describing: error), privacy: .public)")
                    Task { @MainActor in self?.portTaken = true }
                }
            }
            // Builds before this one left deleted text in the store's file. This asks for one clean, which runs behind
            // everything else. Only the agent asks, because an older agent would go on leaving text behind.
            DispatchQueue.global(qos: .utility).async {
                do { try store.cleanOnce() }
                catch { minniLog.error("Store clean failed: \(String(describing: error), privacy: .public)") }
            }
            let purge: @Sendable () -> Void = {
                do { try store.retentionPurge(); minniLog.notice("Retention purge ok") }
                catch { minniLog.error("Retention purge failed: \(String(describing: error), privacy: .public)") }
            }
            DispatchQueue.global(qos: .utility).async(execute: purge)
            purgeTimer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { _ in
                DispatchQueue.global(qos: .utility).async(execute: purge)
            }
            let snapshotConfig = try DataDirectory.loadConfig(at: dir)
            let snapshotInterval = TimeInterval(max(1, snapshotConfig.snapshotIntervalHours)) * 3_600
            let snapshot: @Sendable () -> Void = {
                do {
                    if let info = try store.snapshotIfDue(intervalHours: snapshotConfig.snapshotIntervalHours, keep: snapshotConfig.snapshotKeep) {
                        minniLog.notice("Snapshot ok: \(info.bytes, privacy: .public) bytes")
                    }
                } catch { minniLog.error("Snapshot failed: \(String(describing: error), privacy: .public)") }
            }
            DispatchQueue.global(qos: .utility).async(execute: snapshot)
            snapshotTimer = Timer.scheduledTimer(withTimeInterval: snapshotInterval, repeats: true) { _ in
                DispatchQueue.global(qos: .utility).async(execute: snapshot)
            }
        } catch {
            databaseIssue = String(describing: error)
            minniLog.fault("Runtime start failed: \(String(describing: error), privacy: .public)")
            state = .stopped
        }
    }
    @objc private func activity() { service?.trigger() }
    @objc private func locked() { service?.setLocked(true) }
    @objc private func unlocked() { service?.setLocked(false) }
    @objc private func sleeping() { service?.setAsleep(true) }
    @objc private func waking() { service?.setAsleep(false) }
    @objc private func displaySleeping() { service?.setDisplayAsleep(true) }
    @objc private func displayWaking() { service?.setDisplayAsleep(false) }
    @objc private func screensaverStarted() { service?.setScreensaver(true) }
    @objc private func screensaverStopped() { service?.setScreensaver(false) }
    func attach(_ menu: NSMenu, button: NSButton?, rune: NSImage?) {
        menu.delegate = self
        statusButton = button
        setRune(rune)
    }
    private func setRune(_ image: NSImage?) {
        if let image, image.size.height > 0 {
            image.size = NSSize(width: 18 * image.size.width / image.size.height, height: 18)
            image.isTemplate = true
            rune = image
        }
        updateIcon()
    }
    private func updateIcon() {
        guard let button = statusButton else { return }
        let badge: String?
        switch state {
        case _ where settings.problem != nil || settings.notice != nil: badge = "exclamationmark.triangle.fill"
        case .paused: badge = "pause.fill"
        case .permission, .screenRecordingPermission, .settingsUnreadable: badge = "exclamationmark.triangle.fill"
        default: badge = nil
        }
        let mark = rune ?? NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)
        if let mark, let badge, let symbol = NSImage(systemSymbolName: badge, accessibilityDescription: nil) {
            let x = mark.size.width + 2
            button.image = NSImage(size: NSSize(width: x + 12, height: 18), flipped: false) { _ in
                mark.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
                symbol.draw(in: NSRect(x: x, y: 3, width: 12, height: 12))
                return true
            }
        } else { button.image = mark }
        button.image?.isTemplate = true
        if case .capturing = state { button.alphaValue = 1 }
        else { button.alphaValue = badge == nil ? 0.65 : 1 }
        switch state {
        case _ where settings.problem != nil: button.setAccessibilityLabel("Rúnir, a settings change is not saved yet")
        case .capturing: button.setAccessibilityLabel("Rúnir, capturing")
        case .excluded(let name): button.setAccessibilityLabel("Rúnir, not capturing: \(name) is excluded")
        case .paused(let until): button.setAccessibilityLabel("Rúnir, \(MenuCaptureState.paused(until).line.lowercased())")
        case .permission: button.setAccessibilityLabel("Rúnir needs Accessibility permission")
        default: button.setAccessibilityLabel("Rúnir, \(state.line.lowercased())")
        }
        button.toolTip = button.accessibilityLabel()
    }
    @objc private func openCompanion() {
        guard !openingWindow else { return }
        openingWindow = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.promptsUserIfNeeded = false
        launchWindow(bundleURL.appending(path: "Contents/Helpers/Rúnir.app"), configuration) { [weak self] problem in
            self?.openingWindow = false
            guard let problem else { return }
            let alert = NSAlert()
            alert.messageText = "Can’t open Rúnir"
            alert.informativeText = problem
            NSApp.activate()
            alert.runModal()
        }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ selector: Selector? = nil, enabled: Bool = true) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self; item.isEnabled = enabled; menu.addItem(item); return item
        }
        let displayed = (flashUntil.map { $0 > Date() } ?? false) ? "Forgot 15 minutes" : state.line
        add(displayed + (portTaken ? " · MCP port 39410 in use" : ""), enabled: false).toolTip = state == .settingsUnreadable ? settings.unreadable : nil
        _ = add("Open Rúnir", #selector(openCompanion))
        if let notice = settings.notice { _ = add(notice, #selector(showApps)) }
        if let databaseIssue {
            let warning = add(databaseIssue.contains("forget is incomplete") ?
                              "A restore copy could not be cleaned; forget is incomplete" :
                              "Database needs attention", enabled: false)
            warning.toolTip = databaseIssue
        }
        if let problem = settings.problem {
            add("A settings change is not saved yet · still trying", enabled: false).toolTip = problem
        }
        if case .paused = state { _ = add("Resume capture", #selector(resume)) }
        else {
            let pause = add("Pause")
            let submenu = NSMenu()
            for (title, tag) in [("Pause for 15 minutes", 15), ("Pause for 1 hour", 60), ("Pause until tomorrow", 1_440)] {
                let option = NSMenuItem(title: title, action: #selector(pauseFor(_:)), keyEquivalent: "")
                option.target = self; option.tag = tag; submenu.addItem(option)
            }
            pause.submenu = submenu
        }
        menu.addItem(.separator())
        _ = add("Forget last 15 minutes", #selector(forgetRecent))
        _ = add("Forget…", #selector(showForget))
        _ = add("Apps…", #selector(showApps))
        if case .waiting(let name) = state {
            menu.insertItem(withTitle: "Don’t allow \(name)", action: #selector(denyFront), keyEquivalent: "", at: 1).target = self
            menu.insertItem(withTitle: "Allow \(name)", action: #selector(allowFront), keyEquivalent: "", at: 1).target = self
        } else if let app = frontApp { _ = add("Never capture \(app.name)", #selector(excludeApp)) }
        if let domain = currentBrowserHost { _ = add("Never capture \(domain)", #selector(excludeDomain)) }
        menu.addItem(.separator())
        let access = add("Agents")
        let accessMenu = NSMenu()
        let consumers = (try? registry?.list()) ?? []
        let names = Dictionary(uniqueKeysWithValues: consumers.map { ($0.id, $0.client) })
        let latest = try? menuStore?.latestAccessTimes(consumerIDs: consumers.map(\.id))
        let clock = DateFormatter(); clock.dateFormat = "HH:mm"
        for title in MenuAgentRows.registrations(consumers, latest: latest, time: {
            clock.string(from: Date(timeIntervalSince1970: Double($0) / 1_000))
        }) {
            let line = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            line.isEnabled = false; accessMenu.addItem(line)
        }
        accessMenu.addItem(.separator())
        for title in MenuAgentRows.recent((try? menuStore?.recentAccessRecords(limit: 5)) ?? [], names: names, time: {
            clock.string(from: Date(timeIntervalSince1970: Double($0) / 1_000))
        }) {
            let line = NSMenuItem(title: title, action: nil, keyEquivalent: ""); line.isEnabled = false; accessMenu.addItem(line)
        }
        let showAccess = NSMenuItem(title: "Show access log…", action: #selector(showAccessLog), keyEquivalent: "")
        showAccess.target = self; accessMenu.addItem(showAccess); access.submenu = accessMenu
        menu.addItem(.separator())
        let (accessibility, recording, atLogin) = menuAccess()
        if !accessibility { _ = add("Allow Accessibility…", #selector(openAccessibility)) }
        if !recording { _ = add("Allow Screen Recording (for apps without accessibility text)…", #selector(openScreenRecording)) }
        let login = add("Start capture at login", #selector(toggleLogin))
        login.state = atLogin ? .on : .off
        readerSwitch.menuOpened()
        addReaderRows(to: menu)
        menu.addItem(.separator())
        let today = Calendar.current.startOfDay(for: Date())
        let count = (try? menuStore?.capturedCount(start: Clock.milliseconds(today), end: Clock.milliseconds())) ?? 0
        _ = add("On this Mac only · \(count) events today", enabled: false)
        _ = add("Clear all…", #selector(clearAll))
        let quit = add("Quit Rúnir", #selector(quit))
        quit.keyEquivalent = "q"; quit.keyEquivalentModifierMask = .command
    }
    @objc private func pauseFor(_ sender: NSMenuItem) {
        let now = Date()
        let until = sender.tag == 1_440 ? Calendar.current.startOfDay(for: Calendar.current.date(byAdding: .day, value: 1, to: now) ?? now) : now.addingTimeInterval(Double(sender.tag * 60))
        service?.setPaused(until: until); state = .paused(until)
    }
    @objc private func resume() { service?.setPaused(until: nil); service?.trigger() }
    @objc private func forgetRecent() {
        let store = self.store
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let store else { return }
            do {
                try store.forgetLast(minutes: 15)
                Task { @MainActor in self?.flashUntil = Date().addingTimeInterval(5); self?.databaseIssue = nil }
            } catch {
                Task { @MainActor in self?.databaseIssue = String(describing: error) }
            }
        }
    }
    @objc private func showApps() { settings.acknowledge(); appsWindowOpened = true; appsWindow.show() }
    @objc func excludeApp() {
        guard let app = frontApp else { return }
        change(.decide(bundleID: app.bundleID, name: app.name, decision: .deny, source: .menu, at: Clock.milliseconds()))
    }
    @objc private func excludeDomain() { if let domain = currentBrowserHost { change(.blockSite(domain)) } }
    /// The one way this app changes the settings. It returns at once; see `AgentSettings` for what holds meanwhile.
    func change(_ change: SettingsChange, saved: @escaping @Sendable () -> Void = {}) {
        settings.change(change, saved: saved)
        settingsUpdated()
    }
    private func settingsUpdated() {
        updateIcon()
        if settings.problem != nil, promptState.showing != nil { consentPrompt.showUnsaved() }
        if appsWindowOpened { appsWindow.reload() }
        service?.trigger()
    }
    func updatePrompt(for app: AppIdentity) {
        // The file, not `settings`: an answer counts as given only once it is saved.
        guard let config = try? DataDirectory.loadConfig(at: directory) else { return }
        switch promptState.front(app, config: config) {
        case .show(let bundleID, let name):
            var askedAt = defaults.dictionary(forKey: Self.askedAtKey) as? [String: Double] ?? [:]
            askedAt[bundleID.lowercased()] = Date().timeIntervalSince1970
            defaults.set(askedAt, forKey: Self.askedAtKey)
            let anchor = item?.button?.window.map { $0.convertToScreen(item?.button?.frame ?? .zero) }
            consentPrompt.show(bundleID: bundleID, name: name, under: anchor)
        case .hide: consentPrompt.hide()
        case .none: break
        }
    }
    func decide(bundleID: String, name: String, allow: Bool, source: AppDecisionSource) {
        change(.decide(bundleID: bundleID, name: name, decision: allow ? .allow : .deny, source: source, at: Clock.milliseconds())) { [weak self] in
            Task { @MainActor in
                guard let self, self.promptState.showing == bundleID.lowercased() else { return }
                if self.promptState.answered() == .hide { self.consentPrompt.hide() }
            }
        }
    }
    @objc private func allowFront() { if let app = frontApp { decide(bundleID: app.bundleID, name: app.name, allow: true, source: .menu) } }
    @objc private func denyFront() { if let app = frontApp { decide(bundleID: app.bundleID, name: app.name, allow: false, source: .menu) } }
    @objc private func openAccessibility() { if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) } }
    @objc private func openScreenRecording() { if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) } }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { minniLog.error("Login item toggle failed: \(String(describing: error), privacy: .public)") }
    }
    @objc private func showAccessLog() {
        let alert = NSAlert(); alert.messageText = "Agent access"
        let names = Dictionary(uniqueKeysWithValues: ((try? registry?.list()) ?? []).map { ($0.id, $0.client) })
        alert.informativeText = ((try? menuStore?.recentAccessRecords(limit: 20)) ?? []).map { "\(names[$0.consumerID] ?? "Agent") · \($0.tool) · \($0.resultCount) items · \($0.withheldCount) withheld" }.joined(separator: "\n")
        alert.addButton(withTitle: "Done"); alert.runModal()
    }
    @objc private func showForget() {
        let choices = (try? menuStore?.recentCaptureChoices()) ?? (apps: [], domains: [])
        let sheet = ForgetSheet(apps: choices.apps, domains: choices.domains)
        guard let choice = sheet.present(), choice.start <= choice.end else { return }
        let store = self.store, apps = choices.apps, domains = choices.domains
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                if let store { try ForgetSheet.apply(choice, apps: apps, domains: domains, to: store) }
                Task { @MainActor in self?.databaseIssue = nil }
            } catch {
                Task { @MainActor in self?.databaseIssue = String(describing: error) }
            }
        }
    }
    @objc private func clearAll() {
        let alert = NSAlert(); alert.messageText = "Delete everything Rúnir captured?"
        alert.informativeText = "Imported Pieces history is kept unless you choose otherwise."
        alert.addButton(withTitle: "Delete captures").hasDestructiveAction = true
        alert.addButton(withTitle: "Delete captures and Pieces import").hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        cancel.keyEquivalent = "\u{1b}"
        let choice = alert.runModal()
        guard choice != .alertThirdButtonReturn else { return }
        let store = self.store
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                try store?.clearAll(allSources: choice == .alertSecondButtonReturn)
                Task { @MainActor in self?.databaseIssue = nil }
            } catch {
                Task { @MainActor in self?.databaseIssue = String(describing: error) }
            }
        }
    }
    /// Waits for this process to exit (releasing the store lock), then reopens without taking focus.
    private static func relaunchForOCRRecovery() {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { minniLog.error("OCR recovery skipped: not running from an app bundle"); return }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open -g \"$1\"",
                              String(ProcessInfo.processInfo.processIdentifier), bundle.path]
        do {
            try relaunch.run()
            minniLog.notice("OCR recovery: relaunching after repeated recognition failures")
            NSApp.terminate(nil)
        } catch { minniLog.error("OCR recovery relaunch failed: \(String(describing: error), privacy: .public)") }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

// Exercise dyld startup in build qualification without starting capture or reading operator data.
if Array(CommandLine.arguments.dropFirst()) == ["--build-smoke"] {
    guard ProcessInfo.processInfo.environment["MINNI_DATA_DIR"] != nil else { exit(1) }
    bundled_sqlite_print()
    exit(0)
}

if OCRDebugFailure.isOn { minniLog.notice("OCR debug: every recognition in this process will fail (\(OCRDebugFailure.argument, privacy: .public))") }

let application = NSApplication.shared
let delegate = MinniApplication()
application.delegate = delegate
application.run()
