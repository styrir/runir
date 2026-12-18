import Foundation
import Vision
import CoreGraphics

public struct CaptureSchedule: Sendable {
    public var lastTrigger: TimeInterval = -.infinity
    public var pausedUntil: Date?
    public var locked = false
    public var screensaver = false
    public var asleep = false
    public var displayAsleep = false
    public init() {}
    public mutating func trigger(at time: TimeInterval, debounce: TimeInterval = 0.75) -> Bool {
        guard time - lastTrigger >= debounce else { return false }
        lastTrigger = time
        return true
    }
    public func stopped(at date: Date) -> Bool { locked || screensaver || asleep || displayAsleep || (pausedUntil.map { $0 > date } ?? false) }
    public func pollInterval(idleSeconds: TimeInterval) -> TimeInterval { idleSeconds >= 120 ? 30 : 4 }
}

public protocol CaptureClock {
    var uptime: TimeInterval { get }
    var idleSeconds: TimeInterval { get }
}

public struct CaptureTick {
    public private(set) var lastPoll = -Double.infinity
    public init() {}
    public mutating func shouldPoll(clock: CaptureClock, schedule: CaptureSchedule) -> Bool {
        guard clock.uptime - lastPoll >= schedule.pollInterval(idleSeconds: clock.idleSeconds) else { return false }
        lastPoll = clock.uptime
        return true
    }
}

public protocol CaptureLockProbe: Sendable {
    var isLockedOrScreenSaving: Bool { get }
}

public struct CaptureDecision: Sendable {
    public let gate: CaptureGate
    public let lock: CaptureLockProbe
    public init(gate: CaptureGate, lock: CaptureLockProbe) { self.gate = gate; self.lock = lock }
    public func beforeMetadata(app: AppIdentity) -> ExclusionReason? {
        if lock.isLockedOrScreenSaving { return .unavailableCapture }
        return gate.checkApp(app)
    }
    public func beforeContent(app: AppIdentity, window: WindowMetadata, secureFocus: Bool) -> GateDecision {
        gate.authorize(app: app, window: window, state: CaptureState(locked: lock.isLockedOrScreenSaving, secureField: secureFocus))
    }
    public func gatedRead<T>(app: AppIdentity, window: WindowMetadata, secureFocus: Bool, read: (ContentReadPermit) -> T) -> (GateDecision, T?) {
        let decision = beforeContent(app: app, window: window, secureFocus: secureFocus)
        guard case .allowed(let permit) = decision, !lock.isLockedOrScreenSaving else { return (decision, nil) }
        let value = read(permit)
        return (decision, lock.isLockedOrScreenSaving ? nil : value)
    }
    public func beforeOCR() -> Bool { !lock.isLockedOrScreenSaving }
    public func afterOCR(_ result: String?, app: AppIdentity, window: WindowMetadata, secureFocus: Bool) -> String? {
        guard !lock.isLockedOrScreenSaving, case .allowed = beforeContent(app: app, window: window, secureFocus: secureFocus) else { return nil }
        return result
    }
}

public struct LatchedCaptureLockProbe: CaptureLockProbe {
    public let signal: CaptureStopSignal
    public let direct: any CaptureLockProbe
    public init(signal: CaptureStopSignal, direct: any CaptureLockProbe) { self.signal = signal; self.direct = direct }
    public var isLockedOrScreenSaving: Bool { signal.stopped() || direct.isLockedOrScreenSaving }
}

public final class CaptureStopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var schedule = CaptureSchedule()
    private var stopGeneration = 0
    public init() {}
    public func update(_ change: (inout CaptureSchedule) -> Void) {
        lock.lock(); defer { lock.unlock() }
        let wasStopped = schedule.stopped(at: Date())
        change(&schedule)
        if !wasStopped && schedule.stopped(at: Date()) { stopGeneration += 1 }
    }
    public var generation: Int { lock.lock(); defer { lock.unlock() }; return stopGeneration }
    public func stopped(at date: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }; return schedule.stopped(at: date)
    }
    public func withRunning<T>(at date: Date = Date(), _ body: () throws -> T) rethrows -> T? {
        lock.lock(); defer { lock.unlock() }
        guard !schedule.stopped(at: date) else { return nil }
        return try body()
    }
}

extension CaptureStopSignal: CaptureLockProbe {
    public var isLockedOrScreenSaving: Bool { stopped() }
}

public struct OCRLimiter: Sendable {
    private var last: [String: (Date, String)] = [:]
    public init() {}
    public func allows(windowKey: String, title: String, now: Date, interval: TimeInterval = 20) -> Bool {
        if let prior = last[windowKey], prior.1 == title, now.timeIntervalSince(prior.0) < interval { return false }
        return true
    }
    public mutating func recordRecognition(windowKey: String, title: String, now: Date) {
        last[windowKey] = (now, title)
    }
}

/// Holds only downsampled grayscale pixels from the last accepted OCR outcome.
/// A different window, title, crop set, or capture size cannot reuse it.
public struct OCRChangeDetector {
    public enum Outcome: Equatable {
        case unchanged
        case recognized(String?)
    }
    public struct Key: Equatable {
        public let pid: Int32
        public let windowKey: UInt64
        public let title: String
        public let cropRects: [CGRect]?
        public let imageSize: CGSize
        public init(pid: Int32, windowKey: UInt64, title: String, cropRects: [CGRect]?, imageSize: CGSize) {
            self.pid = pid; self.windowKey = windowKey; self.title = title
            self.cropRects = cropRects; self.imageSize = imageSize
        }
    }
    private var last: (key: Key, bytes: [UInt8])?
    public init() {}
    public func isUnchanged(key: Key, thumbnail: [UInt8]) -> Bool {
        guard last?.key == key, let previous = last?.bytes,
              previous.count == thumbnail.count, !thumbnail.isEmpty else { return false }
        let difference = zip(previous, thumbnail).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return difference * 100 < thumbnail.count * 255 * 2
    }
    public mutating func recordOutcome(key: Key, thumbnail: [UInt8], insertion: CaptureExitReason?) {
        guard insertion == .inserted || insertion == .insertedKeyframe || insertion == .insertedDelta ||
              insertion == .dedupe || insertion == .nearDuplicate else { return }
        last = (key, thumbnail)
    }
    public mutating func run(key: Key, thumbnail: [UInt8], recognize: () -> String?) -> Outcome {
        if isUnchanged(key: key, thumbnail: thumbnail) { return .unchanged }
        return .recognized(recognize())
    }
}

public enum OCRRequestFactory {
    public static func make() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        return request
    }
}

/// Vision can fail for the rest of a process's life (macOS 27 `E5RT` code 13);
/// a new request does not recover it, a new process does.
public struct OCRRecoveryPolicy: Sendable {
    public static let failureThreshold = 5
    public static let cooldown: TimeInterval = 3_600
    private var streak = 0
    public private(set) var lastRelaunch: Date?
    public init(lastRelaunch: Date? = nil) { self.lastRelaunch = lastRelaunch }
    /// Call only for attempts that reached recognition. Returns true when the app should relaunch now.
    public mutating func record(recognitionFailed: Bool, now: Date) -> Bool {
        guard recognitionFailed else { streak = 0; return false }
        streak += 1
        guard streak >= Self.failureThreshold else { return false }
        if let lastRelaunch, now.timeIntervalSince(lastRelaunch) < Self.cooldown { return false }
        streak = 0
        lastRelaunch = now
        return true
    }
}

/// When to show the allow prompt: once per app per launch, only while the front app has no decision.
public struct ConsentPromptState: Sendable {
    public enum Action: Equatable, Sendable { case show(bundleID: String, name: String), hide, none }
    public private(set) var asked: Set<String>
    public private(set) var showing: String?
    public init(asked: Set<String> = []) { self.asked = asked }
    public mutating func front(_ app: AppIdentity, config: MinniConfig) -> Action {
        let key = app.bundleID.lowercased()
        let pending = config.appDecisions != nil && CaptureGate(config: config).checkApp(app) == .consentPending
        if pending && showing == key { return .none }
        if pending && !asked.contains(key) {
            asked.insert(key); showing = key
            return .show(bundleID: app.bundleID, name: app.name)
        }
        guard showing != nil else { return .none }
        showing = nil
        return .hide
    }
    public mutating func answered() -> Action {
        guard showing != nil else { return .none }
        showing = nil
        return .hide
    }
    /// After an OCR-recovery relaunch, apps asked within the last hour are not asked again.
    public static func carriedOver(askedAt: [String: Date], lastRecoveryRelaunch: Date?, now: Date) -> Set<String> {
        guard let lastRecoveryRelaunch, now.timeIntervalSince(lastRecoveryRelaunch) < 120 else { return [] }
        return Set(askedAt.filter { now.timeIntervalSince($0.value) < OCRRecoveryPolicy.cooldown }.keys)
    }
}

public enum MenuCaptureState: Equatable, Sendable {
    case checking(String), capturing(String), excluded(String), waiting(String), personalAreasApp, privateWindow, excludedDomain(String), unknownPageAddress, pageNotReadable, noContent, captureUnavailable, recognitionFailed, windowTooLarge, passwordField, uncertainArea, windowUnavailable, paused(Date), permission, screenRecordingPermission, portTaken, stopped, settingsUnreadable
    /// Called only after a read path has reached its final poll outcome.
    public static func afterRead(_ outcome: CaptureExitReason, appName: String, textObtained: Bool = false) -> Self? {
        switch outcome {
        case .inserted, .insertedKeyframe, .insertedDelta, .dedupe, .nearDuplicate,
             .textMarker, .ocrUnchanged, .ocrInserted:
            return .capturing(appName)
        case .ocrScheduled, .ocrRateLimited:
            return .checking(appName)
        case .noText, .ocrEmpty:
            return textObtained ? .capturing(appName) : .noContent
        case .ocrWindowMissing, .ocrWindowAmbiguous, .ocrScaleUnavailable, .ocrImageSizeMismatch,
             .ocrCropMismatch, .ocrCaptureFailed, .ocrDeniedInventory:
            return textObtained ? .capturing(appName) : .captureUnavailable
        case .ocrRecognitionFailed:
            return textObtained ? .capturing(appName) : .recognitionFailed
        case .ocrNoPermission:
            return .screenRecordingPermission
        default:
            return nil
        }
    }
    /// Called only after the active window's gates pass. A pending read may
    /// preserve completed evidence, but cannot preserve pause/permission state.
    public func pendingRead(appName: String) -> Self {
        switch self {
        case .capturing(let name) where name == appName: return self
        case .noContent, .captureUnavailable, .recognitionFailed: return self
        default: return .checking(appName)
        }
    }
    public func frontChanged(to appName: String) -> Self {
        switch self {
        case .paused, .permission, .stopped, .portTaken, .settingsUnreadable:
            return self
        default:
            return .checking(appName)
        }
    }
    public var line: String {
        switch self {
        case .checking(let name): return "Checking · \(name)"
        case .capturing(let name): return "Capturing · \(name)"
        case .excluded(let name): return "Not capturing · \(name) is excluded"
        case .waiting(let name): return "Waiting for your answer · \(name)"
        case .personalAreasApp: return "Not capturing · Obsidian (Personal Areas)"
        case .privateWindow: return "Not capturing · private window"
        case .excludedDomain(let domain): return "Not capturing · \(domain) is excluded"
        case .unknownPageAddress: return "Not capturing · page address unknown"
        case .pageNotReadable: return "Not capturing · page not readable yet"
        case .noContent: return "Not capturing · no readable content"
        case .captureUnavailable: return "Not capturing · window capture unavailable"
        case .recognitionFailed: return "Not capturing · text recognition failed"
        case .windowTooLarge: return "Not capturing · window too large to check"
        case .passwordField: return "Not capturing · password field"
        case .uncertainArea: return "Not capturing · note may be in Personal Areas"
        case .windowUnavailable: return "Not capturing · focused window unavailable"
        case .paused(let until):
            let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
            return "Paused until \(formatter.string(from: until))"
        case .permission: return "Not capturing · Accessibility permission needed"
        case .screenRecordingPermission: return "Not capturing · Screen Recording permission needed"
        case .portTaken: return "Not capturing · MCP port 39410 is in use"
        case .stopped: return "Not capturing · Mac is inactive"
        case .settingsUnreadable: return "Not capturing · the settings cannot be read"
        }
    }
    public static func excluded(_ reason: ExclusionReason, app: AppIdentity, window: WindowMetadata, config: MinniConfig = MinniConfig()) -> Self {
        switch reason {
        case .app, .consentDenied: return .excluded(app.name)
        case .consentPending: return .waiting(app.name)
        case .personalAreasApp: return .personalAreasApp
        case .privateWindow: return .privateWindow
        case .domain: return .excludedDomain(CaptureGate(config: config).excludedHost(in: window) ?? "Site")
        case .unknownBrowserURL: return .unknownPageAddress
        case .pageNotReadable: return .pageNotReadable
        case .incompleteMetadata: return .windowTooLarge
        case .areas: return .uncertainArea
        case .secureField: return .passwordField
        default: return .stopped
        }
    }
}

public enum MenuAgentRows {
    public static func registrations(_ consumers: [Consumer], latest: [String: Int64]?,
                                     time: (Int64) -> String) -> [String] {
        consumers.map { consumer in
            let lookup = latest?[consumer.id].map { "last lookup \(time($0))" }
                ?? (latest == nil ? "lookup time unavailable" : "no lookups yet")
            return "\(consumer.client) · \(consumer.tiers.joined(separator: " + ")) · \(lookup)"
        }
    }

    public static func recent(_ records: [AccessRecord], names: [String: String],
                              time: (Int64) -> String) -> [String] {
        records.prefix(5).map { record in
            let range = [record.start, record.end].compactMap { $0.map(time) }.joined(separator: "–")
            let withheld = record.withheldCount > 0 ? " · \(record.withheldCount) local-only withheld" : ""
            return "\(names[record.consumerID] ?? "Agent") · \(record.tool) · \(range) · \(record.resultCount) items\(withheld)"
        }
    }
}

public enum ClipboardPolicy {
    public static func eligible(types: [String]) -> Bool {
        !types.contains { ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"].contains($0) }
    }
    public struct Snapshot: Equatable {
        public let pid: Int32
        public let windowKey: UInt64
        public let urls: Set<String>
        public init(pid: Int32, windowKey: UInt64, urls: [String]) {
            self.pid = pid; self.windowKey = windowKey; self.urls = Set(urls)
        }
    }
    public static func canAttribute(previous: Snapshot?, current: Snapshot?, previousAllowed: Bool, currentAllowed: Bool, webCapable: Bool) -> Bool {
        guard let previous, let current, previousAllowed, currentAllowed, previous == current else { return false }
        return !webCapable || !current.urls.isEmpty
    }
}

/// A skipped poll breaks attribution. Only consecutive, recent walked polls
/// with safe focus and matching metadata can attribute a clipboard change.
public struct ClipboardPollState {
    public private(set) var changeCount: Int
    public private(set) var snapshot: ClipboardPolicy.Snapshot?
    public private(set) var allowed = false
    public private(set) var focusStatus: FocusStatus = .unavailable
    private var walkedAt: TimeInterval?
    public init(changeCount: Int) { self.changeCount = changeCount }
    public mutating func skipped(changeCount: Int, focusStatus: FocusStatus = .unavailable) {
        self.changeCount = changeCount
        snapshot = nil
        allowed = false
        self.focusStatus = focusStatus
        walkedAt = nil
    }
    public mutating func observed(changeCount: Int, snapshot: ClipboardPolicy.Snapshot?,
                                  allowed: Bool, focusStatus: FocusStatus, now: TimeInterval,
                                  webCapable: Bool) -> Bool {
        let changed = changeCount != self.changeCount
        let adjacent = walkedAt.map { now >= $0 && now - $0 <= 1.2 } ?? false
        let attributable = changed && adjacent && self.focusStatus == .safe && focusStatus == .safe &&
            ClipboardPolicy.canAttribute(previous: self.snapshot, current: snapshot,
                previousAllowed: self.allowed, currentAllowed: allowed, webCapable: webCapable)
        self.changeCount = changeCount
        self.snapshot = snapshot
        self.allowed = allowed
        self.focusStatus = focusStatus
        walkedAt = now
        return attributable
    }
}

public enum OCRInventoryPolicy {
    /// A focused-web permit alone never authorizes pixels from the full window.
    public static func permits(fast: WindowMetadata, inventory: WindowMetadata?,
                               app: AppIdentity, gate: CaptureGate) -> Bool {
        guard gate.checkWindow(fast, app: app) == nil else { return false }
        guard !gate.webCapable(app) || inventory != nil else { return false }
        guard let inventory else { return true }
        return inventory.metadataComplete && inventory.title == fast.title &&
            inventory.documentPath == fast.documentPath && gate.checkWindow(inventory, app: app) == nil
    }
}

public enum NonWebOCRPolicy {
    public static func permits(window: WindowMetadata, discoveredDocumentPaths: [String],
                               app: AppIdentity, gate: CaptureGate, strict: Bool) -> Bool {
        guard !gate.webCapable(app), !strict, !window.metadataComplete,
              !window.unreadableWebAreaURL, window.webAreaURLs.isEmpty else { return false }
        let provisional = WindowMetadata(title: window.title, documentPath: window.documentPath)
        return gate.checkApp(app) == nil && gate.checkWindow(provisional, app: app) == nil &&
            !discoveredDocumentPaths.contains(where: gate.excludedDocumentPath)
    }
}

public struct OCRCaptureSize: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public var imageSize: CGSize { CGSize(width: width, height: height) }

    public static func make(windowSize: CGSize, backingScale: CGFloat) -> Self? {
        guard windowSize.width.isFinite, windowSize.height.isFinite,
              windowSize.width > 0, windowSize.height > 0,
              backingScale.isFinite, backingScale > 0 else { return nil }
        let pixelWidth = windowSize.width * backingScale
        let pixelHeight = windowSize.height * backingScale
        guard pixelWidth.isFinite, pixelHeight.isFinite,
              pixelWidth < CGFloat(Int.max), pixelHeight < CGFloat(Int.max) else { return nil }
        let scale = min(1, 1_600 / pixelWidth, 1_200 / pixelHeight)
        let width = Int((pixelWidth * scale).rounded())
        let height = Int((pixelHeight * scale).rounded())
        guard width > 0, height > 0, width <= 1_600, height <= 1_200 else { return nil }
        return Self(width: width, height: height)
    }
}

public enum OCRCropPolicy {
    /// Each checked web area is cropped separately. Pixel bounds are inset
    /// to avoid recognizing even a partial pixel outside a checked AX frame.
    public static func rects(checkedFrames: [CGRect], windowFrame: CGRect,
                             request: OCRCaptureSize, imageSize: CGSize) -> [CGRect]? {
        guard !checkedFrames.isEmpty, windowFrame.origin.x.isFinite, windowFrame.origin.y.isFinite,
              windowFrame.width.isFinite, windowFrame.height.isFinite,
              windowFrame.width > 0, windowFrame.height > 0,
              imageSize == request.imageSize else { return nil }
        let fx = imageSize.width / windowFrame.width
        let fy = imageSize.height / windowFrame.height
        var result: [CGRect] = []
        for frame in checkedFrames {
            guard frame.origin.x.isFinite, frame.origin.y.isFinite,
                  frame.width.isFinite, frame.height.isFinite,
                  frame.width > 0, frame.height > 0, windowFrame.contains(frame) else { return nil }
            let minX = ceil((frame.minX - windowFrame.minX) * fx) + 2
            let minY = ceil((frame.minY - windowFrame.minY) * fy) + 2
            let maxX = floor((frame.maxX - windowFrame.minX) * fx) - 2
            let maxY = floor((frame.maxY - windowFrame.minY) * fy) - 2
            if maxX <= minX || maxY <= minY { continue }
            let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            guard rect.minX >= 0, rect.minY >= 0, rect.maxX <= imageSize.width,
                  rect.maxY <= imageSize.height else { return nil }
            result.append(rect)
        }
        return result
    }
}

public enum OCRCropPipeline {
    public static func recognizeChecked<Image>(image: Image, checkedFrames: [CGRect], windowFrame: CGRect,
        request: OCRCaptureSize, imageSize: CGSize, crop: (Image, CGRect) -> Image?,
        recognize: (Image) throws -> String?) throws -> String? {
        guard let rects = OCRCropPolicy.rects(checkedFrames: checkedFrames, windowFrame: windowFrame,
            request: request, imageSize: imageSize) else { return nil }
        return try self.recognize(image: image, rects: rects, crop: crop, recognize: recognize)
    }
    public static func recognize<Image>(image: Image, rects: [CGRect],
        crop: (Image, CGRect) -> Image?, recognize: (Image) throws -> String?) throws -> String? {
        guard !rects.isEmpty else { return nil }
        var crops: [Image] = []
        for rect in rects {
            guard let cropped = crop(image, rect) else { return nil }
            crops.append(cropped)
        }
        return try crops.compactMap(recognize).joined(separator: "\n")
    }
}

public enum CaptureExitReason: String, CaseIterable, Equatable, Sendable {
    case noFrontApp = "no_front_app", stopped, axPermission = "ax_permission", configUnavailable = "config_unavailable"
    case excludedApp = "excluded_app", privateWindow = "private_window", excludedDomain = "excluded_domain"
    case personalAreas = "personal_areas", unknownURL = "unknown_url", pageNotReadable = "page_not_readable"
    case incompleteMetadata = "incomplete_metadata", treeEmpty = "tree_empty", focusUnavailable = "focus_unavailable"
    case secureField = "secure_field", noText = "no_text", textMarker = "ax_textmarker", dedupe, nearDuplicate = "near_duplicate", inserted, insertedKeyframe = "inserted_keyframe", insertedDelta = "inserted_delta", rateSkip = "rate_skip"
    case warmupSkip = "warmup_skip", debounceSkip = "debounce_skip", noWebFocus = "no_web_focus"
    case ocrDeniedInventory = "ocr_denied_inventory", ocrRateLimited = "ocr_rate_limited", ocrUnchanged = "ocr_unchanged"
    case ocrNoPermission = "ocr_no_permission", ocrInserted = "ocr_inserted", ocrScheduled = "ocr_scheduled"
    case ocrEmpty = "ocr_empty", ocrCancelled = "ocr_cancelled", ocrConfirmStopped = "ocr_confirm_stopped"
    case ocrWindowMissing = "ocr_window_missing", ocrWindowAmbiguous = "ocr_window_ambiguous"
    case ocrScaleUnavailable = "ocr_scale_unavailable", ocrImageSizeMismatch = "ocr_image_size_mismatch"
    case ocrCropMismatch = "ocr_crop_mismatch", ocrCaptureFailed = "ocr_capture_failed"
    case ocrRecognitionFailed = "ocr_recognition_failed"
    case ocrConfirmFrontChanged = "ocr_confirm_front_changed", ocrConfirmConfigUnavailable = "ocr_confirm_config_unavailable"
    case ocrConfirmWindowChanged = "ocr_confirm_window_changed", ocrConfirmFocusUnavailable = "ocr_confirm_focus_unavailable"
    case ocrConfirmGateDenied = "ocr_confirm_gate_denied", clipboardUnchanged = "clipboard_unchanged"
    case clipboardDenied = "clipboard_denied", clipboardStopped = "clipboard_stopped"
    case clipboardNoFrontApp = "clipboard_no_front_app", clipboardAXUntrusted = "clipboard_ax_untrusted"
    case clipboardConfigUnavailable = "clipboard_config_unavailable"
    case insertFailed = "insert_failed"
    public static func exclusion(_ reason: ExclusionReason) -> Self {
        switch reason {
        case .app, .consentPending, .consentDenied, .personalAreasApp: .excludedApp
        case .privateWindow: .privateWindow
        case .domain: .excludedDomain
        case .areas: .personalAreas
        case .unknownBrowserURL: .unknownURL
        case .pageNotReadable: .pageNotReadable
        case .incompleteMetadata: .incompleteMetadata
        case .secureField: .secureField
        case .unavailableCapture: .stopped
        case .concealedClipboard: .clipboardDenied
        }
    }
}

public struct CaptureExitCounter {
    public private(set) var counts: [CaptureExitReason: Int] = [:]
    public init() {}
    public mutating func record(_ reason: CaptureExitReason) { counts[reason, default: 0] += 1 }
    public mutating func drain() -> [CaptureExitReason: Int] {
        let result = counts
        counts = [:]
        return result
    }
}

public enum WebCapability {
    public struct Classification {
        public let webCapable: Bool
        public let allowsAppSchemes: Bool
        public let electronOrChromium: Bool
        public let browserDocumentHandler: Bool
    }
    /// Called after stage 1's app exclusion. A missing or invalid plist is
    /// unknown capability, so deny as for a browser rather than trusting its UI.
    public static func classify(bundle: URL) -> Classification {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("Contents/Frameworks").path)) ?? []
        let electron = names.contains { $0.lowercased().hasSuffix(".framework") && $0.lowercased().contains("electron") }
        let chromium = containsChromium(bundle: bundle, frameworks: names)
        let engineKind = electron || chromium
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return Classification(webCapable: true, allowsAppSchemes: false, electronOrChromium: engineKind, browserDocumentHandler: false)
        }
        var handlesHTTP = false
        if let rawTypes = info["CFBundleURLTypes"] {
            guard let types = rawTypes as? [[String: Any]] else {
                return Classification(webCapable: true, allowsAppSchemes: false, electronOrChromium: engineKind, browserDocumentHandler: false)
            }
            for type in types {
                guard let schemes = type["CFBundleURLSchemes"] as? [String] else {
                    return Classification(webCapable: true, allowsAppSchemes: false, electronOrChromium: engineKind, browserDocumentHandler: false)
                }
                if schemes.contains(where: { $0.caseInsensitiveCompare("http") == .orderedSame || $0.caseInsensitiveCompare("https") == .orderedSame }) {
                    handlesHTTP = true
                }
            }
        }
        var handlesHTML = false
        if let rawDocuments = info["CFBundleDocumentTypes"] {
            guard let documents = rawDocuments as? [[String: Any]] else {
                return Classification(webCapable: true, allowsAppSchemes: false, electronOrChromium: engineKind, browserDocumentHandler: false)
            }
            for document in documents {
                if let rawTypes = document["LSItemContentTypes"] {
                    guard let types = rawTypes as? [String] else {
                        return Classification(webCapable: true, allowsAppSchemes: false, electronOrChromium: engineKind, browserDocumentHandler: false)
                    }
                    handlesHTML = handlesHTML || types.contains { ["public.html", "public.xhtml"].contains($0.lowercased()) }
                }
                if let rawExtensions = document["CFBundleTypeExtensions"] {
                    guard let extensions = rawExtensions as? [String] else {
                        return Classification(webCapable: true, allowsAppSchemes: false, electronOrChromium: engineKind, browserDocumentHandler: false)
                    }
                    handlesHTML = handlesHTML || extensions.contains { ["html", "htm"].contains($0.lowercased()) }
                }
            }
        }
        let engine = bundleContainsEngine(at: bundle, contents: names)
        return Classification(webCapable: engine || (handlesHTTP && handlesHTML),
                              allowsAppSchemes: electron && !handlesHTTP, electronOrChromium: engineKind,
                              browserDocumentHandler: handlesHTTP && handlesHTML)
    }
    private static func containsChromium(bundle: URL, frameworks: [String]) -> Bool {
        frameworks.contains { name in
            guard name.lowercased().hasSuffix(".framework") else { return false }
            // Branded Chromium helper heuristic; extend for other verified bundle layouts.
            return name.lowercased().contains("chromium") || FileManager.default.isExecutableFile(atPath:
                bundle.appendingPathComponent("Contents/Frameworks/\(name)/Helpers/chrome_crashpad_handler").path)
        }
    }
    /// Engine detection covers non-browser Electron apps too. A URL handler
    /// alone does not make an app a browser without an HTML document type.
    public static func bundleContainsEngine(at bundle: URL, contents: [String]? = nil) -> Bool {
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        let names = contents ?? (try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)) ?? []
        return containsChromium(bundle: bundle, frameworks: names) || names.contains { name in
            let lower = name.lowercased()
            return lower == "xul.framework" ||
                (lower.hasSuffix(".framework") && (lower.contains("chromium") || lower.contains("electron")))
        }
    }
}

public enum MenuSiteExclusion {
    public static func showsSiteItem(app: AppIdentity, host: String?) -> Bool {
        app.browserDocumentHandler && host != nil
    }
}

public struct WebCapabilityCache {
    private var byBundlePath: [String: WebCapability.Classification] = [:]
    public init() {}
    public mutating func classification(bundle: URL) -> WebCapability.Classification {
        let path = bundle.standardizedFileURL.path
        if let cached = byBundlePath[path] { return cached }
        let found = WebCapability.classify(bundle: bundle)
        byBundlePath[path] = found
        return found
    }
    public mutating func isWebCapable(bundle: URL) -> Bool { classification(bundle: bundle).webCapable }
}

/// Menu hint only. Never supplies URL evidence to the capture gate.
public struct BrowserHostCache {
    private struct Key: Hashable { let pid: Int32; let window: UInt64 }
    private var hosts: [Key: String] = [:]
    public init() {}
    public mutating func record(pid: Int32, window: UInt64, urls: [String]) {
        guard let host = Self.liveHost(urls) else { return }
        hosts[Key(pid: pid, window: window)] = host
    }
    public func host(pid: Int32, window: UInt64, urls: [String]) -> String? {
        Self.liveHost(urls) ?? hosts[Key(pid: pid, window: window)]
    }
    private static func liveHost(_ urls: [String]) -> String? {
        urls.first { $0.lowercased().hasPrefix("https:") || $0.lowercased().hasPrefix("http:") }.flatMap(CaptureGate.host)
    }
}

public enum AXEnhancementAttribute: String, Sendable { case manual = "AXManualAccessibility", enhanced = "AXEnhancedUserInterface" }

public struct AXEnhancementResult: Equatable, Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
    public static let success = Self("success")
    public static let attributeUnsupported = Self("attributeUnsupported")
    public static let cannotComplete = Self("cannotComplete")
}

/// Bounded, per-pid AX exposure. Only cannotComplete is retryable.
public struct AccessibilityPreparation {
    private struct State {
        var attempts = 0
        var lastAttempt: TimeInterval = -.infinity
        var settled = false
        var firstSnapshotSeen = false
        var emptyFirstSnapshot = false
        var useFallback = false
        var warmupUntil: TimeInterval = 0
    }
    private var states: [Int32: State] = [:]
    public init() {}
    public mutating func observeFirstSnapshot(pid: Int32, empty: Bool, complete: Bool = true) {
        guard complete else { return }
        var state = states[pid, default: State()]
        if !state.firstSnapshotSeen { state.firstSnapshotSeen = true; state.emptyFirstSnapshot = empty }
        states[pid] = state
    }
    @discardableResult public mutating func prepare(pid: Int32, enabled: Bool, electronOrChromium: Bool,
        now: TimeInterval, apply: (AXEnhancementAttribute) -> AXEnhancementResult) -> [AXEnhancementResult] {
        guard enabled else { return [] }
        var state = states[pid, default: State()]
        guard electronOrChromium || state.emptyFirstSnapshot else { return [] }
        guard !state.settled, state.attempts < 3, now - state.lastAttempt >= 30 else { return [] }
        state.attempts += 1
        state.lastAttempt = now
        var results: [AXEnhancementResult] = []
        let primary: AXEnhancementAttribute = electronOrChromium && !state.useFallback ? .manual : .enhanced
        var result = apply(primary)
        results.append(result)
        if electronOrChromium && primary == .manual && result == .attributeUnsupported {
            state.useFallback = true
            result = apply(.enhanced)
            results.append(result)
        }
        if result == .success { state.warmupUntil = now + 1 }
        state.settled = result != .cannotComplete || state.attempts >= 3
        states[pid] = state
        return results
    }
    public func warming(pid: Int32, now: TimeInterval) -> Bool { now < states[pid, default: State()].warmupUntil }
}

/// Denies repeated walks without caching stage-2 URL evidence.
public enum AXSnapshotPurpose: Hashable { case capture, clipboard, inventory, confirmation }
public struct MetadataWalkLimiter {
    private struct Key: Hashable { let pid: Int32; let window: UInt64; let purpose: AXSnapshotPurpose }
    private struct Sample { let title: String; let time: TimeInterval }
    private var last: [Key: Sample] = [:]
    private var lastFocused: [AXSnapshotPurpose: Key] = [:]
    public init() {}
    public mutating func shouldWalk(pid: Int32, window: UInt64, title: String, now: TimeInterval,
                                    purpose: AXSnapshotPurpose = .capture) -> Bool {
        if purpose == .inventory || purpose == .confirmation { return true }
        let key = Key(pid: pid, window: window, purpose: purpose)
        let focusChanged = lastFocused[purpose] != key
        lastFocused[purpose] = key
        let interval: TimeInterval = purpose == .clipboard ? 1 : 2
        if !focusChanged, let sample = last[key], sample.title == title, now - sample.time >= 0, now - sample.time < interval { return false }
        last[key] = Sample(title: title, time: now)
        return true
    }
}

public enum OCRSnapshotMatch {
    public static func sameWindow(before: WindowMetadata, after: WindowMetadata, webCapable: Bool = false) -> Bool {
        if webCapable && (before.webAreaURLs.isEmpty || after.webAreaURLs.isEmpty) { return false }
        return before.title == after.title && before.documentPath == after.documentPath &&
        before.metadataComplete && after.metadataComplete &&
        !before.unreadableWebAreaURL && !after.unreadableWebAreaURL &&
        Set(before.webAreaURLs) == Set(after.webAreaURLs)
    }
}

public enum FocusStatus: Equatable { case safe, secure, unavailable }
public enum AXFocusCheck {
    public static let budgetSeconds: TimeInterval = 0.03
    public static let messagingTimeoutSeconds: Float = 0.015
    public static let focusedElementTimeoutSeconds: Float = 0.05
    public static func check<Source: AXElementSource>(element: Source.Element?, source: Source, budget: AXCaptureBudget) -> FocusStatus {
        guard let element, budget.visit(), budget.allowsRead else { return .unavailable }
        let role = source.role(element)
        guard !role.isEmpty, budget.allowsRead else { return .unavailable }
        let subrole = source.subrole(element)
        guard budget.allowsRead else { return .unavailable }
        return AXWalkBudget.isSecure(role: role, subrole: subrole) ? .secure : .safe
    }
}

public struct AXWalkBudget: Sendable {
    public let maxNodes: Int
    public let maxSeconds: TimeInterval
    public let maxCalls: Int
    public init(maxNodes: Int = 1_500, maxSeconds: TimeInterval = 0.04, maxCalls: Int = .max) {
        self.maxNodes = maxNodes; self.maxSeconds = maxSeconds; self.maxCalls = maxCalls
    }
    public func allows(visited: Int, elapsed: TimeInterval) -> Bool { visited < maxNodes && elapsed < maxSeconds }
    public static func isSecure(role: String, subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole.localizedCaseInsensitiveContains("secure")
    }
}

public enum AXMetadataLimits {
    /// Focus ancestry and frame search share this ceiling on web-capable ticks.
    public static let focusedWeb = AXWalkBudget(maxNodes: 60, maxSeconds: 0.15, maxCalls: 60)
    /// Non-web window walk.
    public static let shallow = AXWalkBudget(maxNodes: 400, maxSeconds: 0.15)
    public static let windowFallback = AXWalkBudget(maxNodes: 400, maxSeconds: 0.15)
    /// Full-window inventory is reserved for imminent OCR.
    public static let inventory = AXWalkBudget(maxNodes: 3_000, maxSeconds: 0.4)
    /// Used only when frame predicate lookup is unsupported or fails.
    public static let fallback = AXWalkBudget(maxNodes: 400, maxSeconds: 0.15)
}

public protocol AXElementSource {
    associatedtype Element
    func role(_ element: Element) -> String
    func subrole(_ element: Element) -> String
    func value(_ element: Element, key: String) -> String?
    func children(_ element: Element, limit: Int) -> [Element]
    func childCount(_ element: Element) -> Int?
    func metadataValues(_ element: Element, includeChildren: Bool, limit: Int) -> AXNodeValues<Element>?
    func frameSearch(_ element: Element) -> AXFrameSearch<Element>
    func ancestryValues(_ element: Element) -> AXAncestryValues<Element>?
    func useBudget(_ budget: AXCaptureBudget)
}

public struct AXAncestryValues<Element> {
    public let role: String
    public let subrole: String
    public let parent: Element?
    public let window: Element?
    public init(role: String, subrole: String, parent: Element?, window: Element?) {
        self.role = role; self.subrole = subrole; self.parent = parent; self.window = window
    }
}

public struct AXNodeValues<Element> {
    public let role: String
    public let subrole: String
    public let url: String?
    public let children: [Element]?
    public init(role: String, subrole: String, url: String?, children: [Element]?) {
        self.role = role; self.subrole = subrole; self.url = url; self.children = children
    }
}

public enum AXFrameSearch<Element> {
    case supported([Element]), unsupported, error
}

public enum AXChildBatch {
    public static func complete(expected: Int, received: Int, limit: Int) -> Bool {
        expected >= 0 && expected <= limit && received == expected
    }
}

public extension AXElementSource {
    func metadataValues(_ element: Element, includeChildren: Bool, limit: Int) -> AXNodeValues<Element>? {
        let role = role(element)
        guard !role.isEmpty else { return nil }
        if includeChildren {
            guard let count = childCount(element), count >= 0, count <= limit else { return nil }
            let nodes = children(element, limit: count)
            guard AXChildBatch.complete(expected: count, received: nodes.count, limit: limit) else { return nil }
            return AXNodeValues(role: role, subrole: subrole(element), url: ["AXWebArea", "AXFrame"].contains(role) ? value(element, key: "AXURL") : nil, children: nodes)
        }
        return AXNodeValues(role: role, subrole: subrole(element), url: ["AXWebArea", "AXFrame"].contains(role) ? value(element, key: "AXURL") : nil, children: nil)
    }
    func frameSearch(_ element: Element) -> AXFrameSearch<Element> { .unsupported }
    func ancestryValues(_ element: Element) -> AXAncestryValues<Element>? { nil }
    func useBudget(_ budget: AXCaptureBudget) {}
}

public enum AXWalkEndReason: String, Sendable { case completed, nodeCap, timeCap, axTimeout, nonFramePredicateResult }
public enum AXPredicateSupport: String, Sendable { case supported, unsupported, error }

public struct AXMetadataResult: Sendable {
    public let urls: [String]
    public let complete: Bool
    public let primaryURL: String?
    public let unreadableURL: Bool
    public let treeEmpty: Bool
    public let endReason: AXWalkEndReason
    public let predicateSupport: AXPredicateSupport?
    public let predicateCounts: [AXPredicateSupport: Int]
    public let nodesVisited: Int
    public let axCalls: Int
    public let documentPaths: [String]
    public init(urls: [String], complete: Bool, primaryURL: String? = nil, unreadableURL: Bool = false, treeEmpty: Bool = false,
                endReason: AXWalkEndReason = .completed, predicateSupport: AXPredicateSupport? = nil,
                predicateCounts: [AXPredicateSupport: Int] = [:], nodesVisited: Int = 0, axCalls: Int = 0,
                documentPaths: [String] = []) {
        self.urls = urls; self.complete = complete; self.primaryURL = primaryURL; self.unreadableURL = unreadableURL; self.treeEmpty = treeEmpty
        self.endReason = endReason; self.predicateSupport = predicateSupport; self.predicateCounts = predicateCounts
        self.nodesVisited = nodesVisited; self.axCalls = axCalls
        self.documentPaths = documentPaths
    }
}

/// Each phase constructs its own budget. The secure-focus budget stays separate.
public final class AXCaptureBudget {
    private let started: TimeInterval
    private let uptime: () -> TimeInterval
    private let shouldStop: () -> Bool
    private let limits: AXWalkBudget
    public private(set) var visited = 0
    public private(set) var axCalls = 0
    public private(set) var timedOut = false
    public private(set) var nodeOverflow = false
    public init(limits: AXWalkBudget = AXWalkBudget(), uptime: @escaping () -> TimeInterval, shouldStop: @escaping () -> Bool) {
        self.limits = limits; self.uptime = uptime; self.shouldStop = shouldStop; started = uptime()
    }
    public var allowsRead: Bool { !shouldStop() && axCalls < limits.maxCalls && limits.allows(visited: visited, elapsed: uptime() - started) }
    public var stopped: Bool { shouldStop() }
    public var remainingNodes: Int { max(0, limits.maxNodes - visited) }
    public var endReason: AXWalkEndReason {
        if timedOut { return .axTimeout }
        if nodeOverflow { return .nodeCap }
        if visited >= limits.maxNodes { return .nodeCap }
        return .timeCap
    }
    public func recordAXCall() { axCalls += 1 }
    public func recordTimeout() { timedOut = true }
    public func recordNodeOverflow() { nodeOverflow = true }
    public func visit() -> Bool {
        guard allowsRead else { return false }
        visited += 1
        return true
    }
}

public enum AXCaptureTraversal {
    /// A focused iframe resolves to its outermost web area. A chain that does
    /// not reach the focused window, or reports another window, has no permit.
    public static func focusedWebArea<Source: AXElementSource>(focus: Source.Element, window: Source.Element,
        source: Source, budget: AXCaptureBudget, same: (Source.Element, Source.Element) -> Bool) -> Source.Element? {
        var current = focus
        var outermost: Source.Element?
        while budget.visit(), budget.allowsRead {
            if same(current, window) { return outermost }
            guard let values = source.ancestryValues(current), budget.allowsRead else { return nil }
            if let reportedWindow = values.window, !same(reportedWindow, window) { return nil }
            if values.role == "AXWebArea" {
                guard let reportedWindow = values.window, same(reportedWindow, window) else { return nil }
                outermost = current
            }
            guard let parent = values.parent, !same(parent, current) else { return nil }
            current = parent
        }
        return nil
    }
    /// These controls are treated as leaves during metadata inventory. An AX
    /// provider that hides a web area under one is a documented residual.
    public static func isMetadataLeaf(_ role: String) -> Bool {
        ["AXButton", "AXStaticText", "AXImage", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXLink"].contains(role)
    }
    /// The shallow pass never opens a web area's children. Frame search is
    /// mandatory unless the operator explicitly trusts this bundle ID.
    public static func metadata<Source: AXElementSource>(root: Source.Element, source: Source, budget: AXCaptureBudget,
        fallbackBudget: AXCaptureBudget? = nil, trustTopLevel: Bool = false,
        onTopLevelWebArea: ((Source.Element) -> Void)? = nil, collectDocuments: Bool = false) -> AXMetadataResult {
        let fallbackBudget = fallbackBudget ?? budget
        var pending = [root], index = 0, urls: [String] = []
        var primaryURL: String?
        var sawWebArea = false, treeEmpty = false, documents: [String] = []
        var support: AXPredicateSupport?
        var supportCounts: [AXPredicateSupport: Int] = [:]
        func result(_ complete: Bool, _ reason: AXWalkEndReason = .completed, unreadable: Bool = false) -> AXMetadataResult {
            AXMetadataResult(urls: urls, complete: complete, primaryURL: primaryURL, unreadableURL: unreadable,
                             treeEmpty: treeEmpty, endReason: reason, predicateSupport: support, predicateCounts: supportCounts,
                             nodesVisited: budget === fallbackBudget ? budget.visited : budget.visited + fallbackBudget.visited,
                             axCalls: budget === fallbackBudget ? budget.axCalls : budget.axCalls + fallbackBudget.axCalls,
                             documentPaths: documents)
        }
        while index < pending.count {
            let node = pending[index]
            index += 1
            guard budget.visit(), budget.allowsRead else { return result(false, budget.endReason) }
            guard let header = source.metadataValues(node, includeChildren: false, limit: 0), budget.allowsRead else {
                if budget.allowsRead { budget.recordTimeout() }
                return result(false, budget.endReason)
            }
            if collectDocuments, let path = source.value(node, key: "AXDocument"), !path.isEmpty { documents.append(path) }
            guard budget.allowsRead else { return result(false, budget.endReason) }
            if header.role == "AXWebArea" {
                onTopLevelWebArea?(node)
                if !sawWebArea { primaryURL = header.url; sawWebArea = true }
                guard let url = header.url, !url.isEmpty else { return result(true, unreadable: true) }
                urls.append(url)
                if trustTopLevel { continue }
                let frames = source.frameSearch(node)
                guard budget.allowsRead else { return result(false, budget.endReason) }
                switch frames {
                case .supported(let matches):
                    support = .supported
                    supportCounts[.supported, default: 0] += 1
                    for frame in matches {
                        guard budget.visit(), budget.allowsRead else { return result(false, budget.endReason) }
                        guard let found = source.metadataValues(frame, includeChildren: false, limit: 0), budget.allowsRead else {
                            if budget.allowsRead { budget.recordTimeout() }
                            return result(false, budget.endReason)
                        }
                        guard found.role == "AXWebArea" || found.role == "AXFrame" else { return result(false, .nonFramePredicateResult) }
                        guard let url = found.url, !url.isEmpty else { return result(true, unreadable: true) }
                        urls.append(url)
                    }
                case .unsupported, .error:
                    if case .unsupported = frames { support = .unsupported } else { support = .error }
                    if let support { supportCounts[support, default: 0] += 1 }
                    source.useBudget(fallbackBudget)
                    defer { source.useBudget(budget) }
                    var nested = [node], offset = 0
                    while offset < nested.count {
                        let current = nested[offset]; offset += 1
                        guard fallbackBudget.visit(), fallbackBudget.allowsRead else { return result(false, fallbackBudget.endReason) }
                        guard let header = source.metadataValues(current, includeChildren: false, limit: 0), fallbackBudget.allowsRead else {
                            if fallbackBudget.allowsRead { fallbackBudget.recordTimeout() }
                            return result(false, fallbackBudget.endReason)
                        }
                        if isMetadataLeaf(header.role) { continue }
                        guard let values = source.metadataValues(current, includeChildren: true, limit: fallbackBudget.remainingNodes),
                              let children = values.children, fallbackBudget.allowsRead else {
                            if fallbackBudget.allowsRead && !fallbackBudget.nodeOverflow { fallbackBudget.recordTimeout() }
                            return result(false, fallbackBudget.endReason)
                        }
                        for child in children {
                            guard let found = source.metadataValues(child, includeChildren: false, limit: 0), fallbackBudget.allowsRead else {
                                if fallbackBudget.allowsRead { fallbackBudget.recordTimeout() }
                                return result(false, fallbackBudget.endReason)
                            }
                            if found.role == "AXWebArea" || found.role == "AXFrame" {
                                guard let url = found.url, !url.isEmpty else { return result(true, unreadable: true) }
                                urls.append(url)
                            }
                            nested.append(child)
                        }
                    }
                }
                continue
            }
            if isMetadataLeaf(header.role) { continue }
            guard let values = source.metadataValues(node, includeChildren: true, limit: budget.remainingNodes),
                  let children = values.children, budget.allowsRead else {
                if budget.allowsRead && !budget.nodeOverflow { budget.recordTimeout() }
                return result(false, budget.endReason)
            }
            if index == 1 { treeEmpty = children.isEmpty }
            pending.append(contentsOf: children)
        }
        return result(true)
    }
    public static func walk<Source: AXElementSource>(root: Source.Element, source: Source, budget: AXCaptureBudget) -> String? {
        var pending = [root], strings: [String] = [], count = 0
        while let node = pending.popLast() {
            guard budget.visit() else { break }
            let role = source.role(node)
            guard budget.allowsRead else { break }
            if AXWalkBudget.isSecure(role: role, subrole: source.subrole(node)) { continue }
            if ["AXStaticText", "AXTextArea", "AXTextField", "AXWebArea"].contains(role) {
                for key in ["AXValue", "AXSelectedText"] where budget.allowsRead {
                    if let text = source.value(node, key: key), !text.isEmpty {
                        let bounded = String(text.prefix(8_000)); strings.append(bounded); count += bounded.count
                    }
                }
            }
            if count >= 32_000 || !budget.allowsRead { break }
            pending.append(contentsOf: source.children(node, limit: min(50, budget.remainingNodes)))
        }
        guard !budget.stopped else { return nil }
        let result = String(strings.joined(separator: "\n").prefix(32_000))
        return result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : result
    }
    public static func focusedText<Source: AXElementSource>(element: Source.Element, source: Source, budget: AXCaptureBudget) -> String? {
        guard budget.allowsRead else { return nil }
        if AXWalkBudget.isSecure(role: source.role(element), subrole: source.subrole(element)) { return nil }
        var strings: [String] = []
        for key in ["AXSelectedText", "AXValue"] where budget.allowsRead {
            if let value = source.value(element, key: key), !value.isEmpty { strings.append(String(value.prefix(8_000))) }
        }
        return budget.allowsRead ? strings.joined(separator: "\n") : nil
    }
}

public enum AXTextMarkerValue {
    case text(String), error
}

public struct AXContentSelection {
    public enum Source { case textMarker, walk, none }
    public let text: String?
    public let source: Source
    public let markerErrors: Int
    public let markerTruncated: Int
    public var needsOCR: Bool { (text?.filter(\.isLetter).count ?? 0) < 3 }
    public init(text: String?, source: Source = .none, markerErrors: Int = 0, markerTruncated: Int = 0) {
        self.text = text; self.source = source; self.markerErrors = markerErrors; self.markerTruncated = markerTruncated
    }
}

enum AXTextNormalization {
    static func lineBoundaries(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{FFFC}", with: "\n")
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
    }
}

public enum AXWebTextPipeline {
    public static let maxCharacters = 60_000
    public static func permissions(metadata: AXMetadataResult, rootCount: Int) -> (marker: Bool, walk: Bool) {
        let support = metadata.predicateCounts
        let searched = support.values.reduce(0, +)
        let walk = metadata.complete && !metadata.unreadableURL &&
            (rootCount == 0 || searched == rootCount)
        return (walk && rootCount > 0 && support[.supported, default: 0] == rootCount, walk)
    }
    /// Marker text includes nested frames, so only a complete, gated frame
    /// search can permit it. A complete descendant fallback permits the walk.
    public static func select<Root>(roots: [Root], markerAllowed: Bool, walkAllowed: Bool,
        marker: (Root) -> AXTextMarkerValue, walk: () -> String?) -> AXContentSelection {
        var errors = 0, truncated = 0
        if markerAllowed && !roots.isEmpty {
            var parts: [String] = []
            for root in roots {
                switch marker(root) {
                case .error: errors += 1
                case .text(let value):
                    if value.count > maxCharacters { truncated += 1 }
                    parts.append(String(value.prefix(maxCharacters)))
                }
            }
            if errors == 0 {
                let joined = parts.joined(separator: "\n")
                if joined.count > maxCharacters { truncated += 1 }
                let text = AXTextNormalization.lineBoundaries(String(joined.prefix(maxCharacters)))
                if text.contains(where: \.isLetter) && text.filter(\.isLetter).count >= 3 {
                    return AXContentSelection(text: text, source: .textMarker,
                        markerErrors: errors, markerTruncated: truncated)
                }
            }
        }
        guard walkAllowed else { return AXContentSelection(text: nil, markerErrors: errors, markerTruncated: truncated) }
        let text = walk()
        return AXContentSelection(text: text, source: text == nil ? .none : .walk,
            markerErrors: errors, markerTruncated: truncated)
    }
}

/// The recognizer receives an in-memory image. The pipeline has no file URL or
/// persistence API, so screenshots cannot enter the data directory through it.
public protocol OCRRecognizer {
    associatedtype Image
    func recognize(_ image: Image) throws -> String?
}

public enum InMemoryOCRPipeline {
    public static func run<Recognizer: OCRRecognizer>(capture: () throws -> Recognizer.Image, recognizer: Recognizer) throws -> String? {
        let image = try capture()
        return try recognizer.recognize(image)
    }
}

public struct PerfMinute: Sendable {
    public let timestamp: Date
    public let captures: Int
    public let axDurationsMs: [Double]
    public let metadataDurationsMs: [Double]
    public let ocrDurationsMs: [Double]
    public let ocrThumbMs: Double
    public let cpuSeconds: Double
    public let metadataTicksCapture: Int
    public let metadataTicksClipboard: Int
    public let metadataNodes: Int
    public let metadataAXCalls: Int
    public let walkEnds: [AXWalkEndReason: Int]
    public let predicateSupport: [String: Int]
    public let enhanceSets: Int
    public let enhanceResults: [String: Int]
    public let walkSkippedRate: Int
    public let walkSkippedWarmup: Int
    public let dominantBundleID: String
    public let fastpathTicks: Int
    public let fastpathNoWebFocus: Int
    public let fastpathMs: Double
    public let fastpathCalls: Int
    public let inventoryWalks: Int
    public let inventoryMs: Double
    public let inventoryIncomplete: Int
    public let textMarkerMs: Double
    public let textMarkerErrors: Int
    public let textMarkerTruncated: Int
    public let insertedKeyframe: Int
    public let insertedDelta: Int
    public let deltaChars: Int
    public let keyframeChars: Int
    public let insertedKeyframeOCR: Int
    public let insertedDeltaOCR: Int
    public let keyframeCharsOCR: Int
    public let deltaCharsOCR: Int
    public let exitReasons: [CaptureExitReason: Int]
    public init(timestamp: Date, captures: Int, axDurationsMs: [Double], ocrDurationsMs: [Double], cpuSeconds: Double,
                ocrThumbMs: Double = 0,
                metadataDurationsMs: [Double] = [], metadataTicksCapture: Int = 0, metadataTicksClipboard: Int = 0,
                metadataNodes: Int = 0,
                metadataAXCalls: Int = 0, walkEnds: [AXWalkEndReason: Int] = [:], predicateSupport: [String: Int] = [:],
                enhanceSets: Int = 0, enhanceResults: [String: Int] = [:], walkSkippedRate: Int = 0,
                walkSkippedWarmup: Int = 0, dominantBundleID: String = "unknown", fastpathTicks: Int = 0,
                fastpathNoWebFocus: Int = 0, fastpathMs: Double = 0, fastpathCalls: Int = 0,
                inventoryWalks: Int = 0, inventoryMs: Double = 0, inventoryIncomplete: Int = 0,
                textMarkerMs: Double = 0, textMarkerErrors: Int = 0, textMarkerTruncated: Int = 0,
                insertedKeyframe: Int = 0, insertedDelta: Int = 0, deltaChars: Int = 0, keyframeChars: Int = 0,
                insertedKeyframeOCR: Int = 0, insertedDeltaOCR: Int = 0, keyframeCharsOCR: Int = 0, deltaCharsOCR: Int = 0,
                exitReasons: [CaptureExitReason: Int] = [:]) {
        self.timestamp = timestamp; self.captures = captures; self.axDurationsMs = axDurationsMs
        self.ocrDurationsMs = ocrDurationsMs; self.ocrThumbMs = ocrThumbMs; self.cpuSeconds = cpuSeconds; self.metadataDurationsMs = metadataDurationsMs
        self.metadataTicksCapture = metadataTicksCapture; self.metadataTicksClipboard = metadataTicksClipboard
        self.metadataNodes = metadataNodes; self.metadataAXCalls = metadataAXCalls
        self.walkEnds = walkEnds; self.predicateSupport = predicateSupport
        self.enhanceSets = enhanceSets; self.enhanceResults = enhanceResults; self.walkSkippedRate = walkSkippedRate
        self.walkSkippedWarmup = walkSkippedWarmup; self.dominantBundleID = dominantBundleID
        self.fastpathTicks = fastpathTicks; self.fastpathNoWebFocus = fastpathNoWebFocus
        self.fastpathMs = fastpathMs; self.fastpathCalls = fastpathCalls
        self.inventoryWalks = inventoryWalks; self.inventoryMs = inventoryMs; self.inventoryIncomplete = inventoryIncomplete
        self.textMarkerMs = textMarkerMs; self.textMarkerErrors = textMarkerErrors
        self.textMarkerTruncated = textMarkerTruncated
        self.insertedKeyframe = insertedKeyframe; self.insertedDelta = insertedDelta
        self.deltaChars = deltaChars; self.keyframeChars = keyframeChars
        self.insertedKeyframeOCR = insertedKeyframeOCR; self.insertedDeltaOCR = insertedDeltaOCR
        self.keyframeCharsOCR = keyframeCharsOCR; self.deltaCharsOCR = deltaCharsOCR
        self.exitReasons = exitReasons
    }
    public static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded(.up)))]
    }
    public var line: String {
        let minute = Int(timestamp.timeIntervalSince1970 / 60)
        let base = String(format: "t=%d captures=%d ax_p50_ms=%.1f ax_p95_ms=%.1f metadata_ms=%.1f content_ms=%.1f ocr=%d ocr_ms=%.1f cpu_s=%.3f metadata_ticks_capture=%d metadata_ticks_clipboard=%d metadata_nodes=%d metadata_ax_calls=%d walk_completed=%d walk_nodeCap=%d walk_timeCap=%d walk_axTimeout=%d walk_nonFramePredicateResult=%d enhance_sets=%d walk_skipped_rate=%d",
            minute, captures, Self.percentile(axDurationsMs, 0.5), Self.percentile(axDurationsMs, 0.95), metadataDurationsMs.reduce(0,+), axDurationsMs.reduce(0,+), ocrDurationsMs.count, ocrDurationsMs.reduce(0,+), cpuSeconds,
            metadataTicksCapture, metadataTicksClipboard, metadataNodes, metadataAXCalls, walkEnds[.completed, default: 0], walkEnds[.nodeCap, default: 0], walkEnds[.timeCap, default: 0], walkEnds[.axTimeout, default: 0], walkEnds[.nonFramePredicateResult, default: 0], enhanceSets, walkSkippedRate)
        let support = predicateSupport.keys.sorted().map { key -> String in
            let parts = key.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, ["supported", "unsupported", "error"].contains(String(parts[1])),
                  parts[0].count <= 128, parts[0].contains("."),
                  parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }) else { return "" }
            return " predicate_\(parts[1])=\(parts[0]):\(predicateSupport[key, default: 0])"
        }.joined()
        let results = enhanceResults.keys.sorted().map { " enhance_results=\($0):\(enhanceResults[$0, default: 0])" }.joined()
        let safeBundle = dominantBundleID.count <= 128 && dominantBundleID.contains(".") &&
            dominantBundleID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") })
            ? dominantBundleID : "unknown"
        let extra = String(format: " dominant_bundle=%@ fastpath_ticks=%d fastpath_no_web_focus=%d fastpath_ms=%.1f fastpath_calls=%d inventory_walks=%d inventory_ms=%.1f inventory_incomplete=%d walk_skipped_warmup=%d textmarker_ms=%.1f textmarker_errors=%d textmarker_truncated=%d ocr_thumb_ms=%.1f",
            safeBundle, fastpathTicks, fastpathNoWebFocus, fastpathMs, fastpathCalls,
            inventoryWalks, inventoryMs, inventoryIncomplete, walkSkippedWarmup,
            textMarkerMs, textMarkerErrors, textMarkerTruncated, ocrThumbMs)
        let exits = CaptureExitReason.allCases.map { " reason_\($0.rawValue)=\(exitReasons[$0, default: 0])" }.joined()
        let frames = " inserted_keyframe=\(insertedKeyframe) inserted_delta=\(insertedDelta) delta_chars=\(deltaChars) keyframe_chars=\(keyframeChars) inserted_keyframe_ocr=\(insertedKeyframeOCR) inserted_delta_ocr=\(insertedDeltaOCR) keyframe_chars_ocr=\(keyframeCharsOCR) delta_chars_ocr=\(deltaCharsOCR)"
        return base + extra + frames + exits + results + support + "\n"
    }
}

public enum PerfLog {
    public static func append(_ minute: PerfMinute, directory: URL) throws {
        try DataDirectory.prepare(directory)
        let url = directory.appendingPathComponent("perf.log")
        rotate(url)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(minute.line.utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    // About 2 MB/day: keeps roughly 15-30 days across perf.log and perf.log.1.
    static let rotateBytes: Int64 = 32 * 1_024 * 1_024
    static func rotate(_ url: URL, limit: Int64 = rotateBytes) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
              size >= limit else { return }
        let old = url.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
    }
    public static func summary(directory: URL) -> String {
        let url = directory.appendingPathComponent("perf.log")
        guard let lines = try? String(contentsOf: url, encoding: .utf8).split(separator: "\n"), !lines.isEmpty else { return "No performance samples" }
        var captures = 0, ocr = 0, cpu = 0.0, captureTicks = 0, clipboardTicks = 0, legacyTicks = 0, nodes = 0, calls = 0, sets = 0, skipped = 0
        var fastTicks = 0, noWeb = 0, fastCalls = 0, inventory = 0, incomplete = 0, warmup = 0
        var fastMs = 0.0, inventoryMs = 0.0, textMarkerMs = 0.0
        var textMarkerErrors = 0, textMarkerTruncated = 0
        var insertedKeyframe = 0, insertedDelta = 0, deltaChars = 0, keyframeChars = 0
        var insertedKeyframeOCR = 0, insertedDeltaOCR = 0, keyframeCharsOCR = 0, deltaCharsOCR = 0
        var dominant = "unknown"
        var reasons: [String: Int] = [:]
        var ends: [String: Int] = [:], predicates: [String: Int] = [:], results: [String: Int] = [:]
        var axP50: [Double] = [], axP95: [Double] = []
        for line in lines {
            for field in line.split(separator: " ") {
                let parts = field.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                if parts[0] == "captures" { captures += Int(parts[1]) ?? 0 }
                if parts[0] == "ocr" { ocr += Int(parts[1]) ?? 0 }
                if parts[0] == "cpu_s" { cpu += Double(parts[1]) ?? 0 }
                if parts[0] == "ax_p50_ms" { axP50.append(Double(parts[1]) ?? 0) }
                if parts[0] == "ax_p95_ms" { axP95.append(Double(parts[1]) ?? 0) }
                if parts[0] == "metadata_ticks_capture" { captureTicks += Int(parts[1]) ?? 0 }
                if parts[0] == "metadata_ticks_clipboard" { clipboardTicks += Int(parts[1]) ?? 0 }
                if parts[0] == "metadata_ticks" { legacyTicks += Int(parts[1]) ?? 0 }
                if parts[0] == "metadata_nodes" { nodes += Int(parts[1]) ?? 0 }
                if parts[0] == "metadata_ax_calls" { calls += Int(parts[1]) ?? 0 }
                if parts[0] == "enhance_sets" { sets += Int(parts[1]) ?? 0 }
                if parts[0] == "walk_skipped_rate" { skipped += Int(parts[1]) ?? 0 }
                if parts[0] == "walk_skipped_warmup" { warmup += Int(parts[1]) ?? 0 }
                if parts[0] == "dominant_bundle" { dominant = String(parts[1]) }
                if parts[0] == "fastpath_ticks" { fastTicks += Int(parts[1]) ?? 0 }
                if parts[0] == "fastpath_no_web_focus" { noWeb += Int(parts[1]) ?? 0 }
                if parts[0] == "fastpath_ms" { fastMs += Double(parts[1]) ?? 0 }
                if parts[0] == "fastpath_calls" { fastCalls += Int(parts[1]) ?? 0 }
                if parts[0] == "inventory_walks" { inventory += Int(parts[1]) ?? 0 }
                if parts[0] == "inventory_ms" { inventoryMs += Double(parts[1]) ?? 0 }
                if parts[0] == "inventory_incomplete" { incomplete += Int(parts[1]) ?? 0 }
                if parts[0] == "textmarker_ms" { textMarkerMs += Double(parts[1]) ?? 0 }
                if parts[0] == "textmarker_errors" { textMarkerErrors += Int(parts[1]) ?? 0 }
                if parts[0] == "textmarker_truncated" { textMarkerTruncated += Int(parts[1]) ?? 0 }
                if parts[0] == "inserted_keyframe" { insertedKeyframe += Int(parts[1]) ?? 0 }
                if parts[0] == "inserted_delta" { insertedDelta += Int(parts[1]) ?? 0 }
                if parts[0] == "delta_chars" { deltaChars += Int(parts[1]) ?? 0 }
                if parts[0] == "keyframe_chars" { keyframeChars += Int(parts[1]) ?? 0 }
                if parts[0] == "inserted_keyframe_ocr" { insertedKeyframeOCR += Int(parts[1]) ?? 0 }
                if parts[0] == "inserted_delta_ocr" { insertedDeltaOCR += Int(parts[1]) ?? 0 }
                if parts[0] == "keyframe_chars_ocr" { keyframeCharsOCR += Int(parts[1]) ?? 0 }
                if parts[0] == "delta_chars_ocr" { deltaCharsOCR += Int(parts[1]) ?? 0 }
                if parts[0].hasPrefix("reason_") { reasons[String(parts[0].dropFirst(7)), default: 0] += Int(parts[1]) ?? 0 }
                if parts[0] == "enhance_results" {
                    let item = parts[1].split(separator: ":", maxSplits: 1)
                    if item.count == 2 { results[String(item[0]), default: 0] += Int(item[1]) ?? 0 }
                }
                if parts[0].hasPrefix("walk_") { ends[String(parts[0])] = ends[String(parts[0]), default: 0] + (Int(parts[1]) ?? 0) }
                if parts[0] == "predicate" { predicates[String(parts[1]), default: 0] += 1 }
                if parts[0].hasPrefix("predicate_") {
                    let item = parts[1].split(separator: ":", maxSplits: 1)
                    if item.count == 2 { predicates["\(item[0]):\(parts[0].dropFirst(10))", default: 0] += Int(item[1]) ?? 0 }
                }
            }
        }
        let base = String(format: "%d minutes · %d captures · AX p50 %.1f ms / p95 %.1f ms · %d OCR · %.3f CPU seconds · metadata %d capture ticks / %d clipboard ticks / %d legacy ticks / %d nodes / %d AX calls / %d rate skips · enhancement %d sets · walks completed %d / nodeCap %d / timeCap %d / axTimeout %d / nonFramePredicateResult %d",
            lines.count, captures, PerfMinute.percentile(axP50, 0.5), PerfMinute.percentile(axP95, 0.95), ocr, cpu, captureTicks, clipboardTicks, legacyTicks, nodes, calls,
            skipped, sets, ends["walk_completed", default: 0], ends["walk_nodeCap", default: 0], ends["walk_timeCap", default: 0], ends["walk_axTimeout", default: 0], ends["walk_nonFramePredicateResult", default: 0])
        let support = predicates.keys.sorted().map { "\($0) \(predicates[$0, default: 0])" }.joined(separator: ", ")
        let outcome = results.keys.sorted().map { "\($0) \(results[$0, default: 0])" }.joined(separator: ", ")
        let extra = String(format: " · dominant frontmost bundle %@ · fast path %d ticks / %d no web focus / %.1f ms / %d AX calls · inventory %d walks / %.1f ms / %d incomplete · text markers %.1f ms / %d errors / %d truncated · %d warm-up skips",
            dominant, fastTicks, noWeb, fastMs, fastCalls, inventory, inventoryMs, incomplete,
            textMarkerMs, textMarkerErrors, textMarkerTruncated, warmup)
        let reasonSummary = reasons.keys.sorted().map { "\($0) \(reasons[$0, default: 0])" }.joined(separator: ", ")
        let frames = " · keyframes \(insertedKeyframe) / \(keyframeChars) chars · deltas \(insertedDelta) / \(deltaChars) chars · OCR keyframes \(insertedKeyframeOCR) / \(keyframeCharsOCR) chars · OCR deltas \(insertedDeltaOCR) / \(deltaCharsOCR) chars"
        return base + extra + frames + (reasonSummary.isEmpty ? "" : " · capture exits " + reasonSummary) +
            (outcome.isEmpty ? "" : " · enhance results " + outcome) + (support.isEmpty ? "" : " · predicate " + support)
    }
}
