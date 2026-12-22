import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MinniCore
import ScreenCaptureKit
import Vision

/// AX refs cross the OCR task only to return to CaptureService's serial
/// utility queue for confirmation; the OCR actor never dereferences them.
struct AXSnapshot: @unchecked Sendable {
    let window: AXUIElement
    let webRoot: AXUIElement?
    let webRoots: [AXUIElement]
    let usedWindowFallback: Bool
    let focusedElement: AXUIElement?
    let metadata: WindowMetadata
    let windowID: UInt32?
    let windowKey: UInt64
    let walk: AXMetadataResult
}

struct AXCheckedAreas {
    let window: AXUIElement
    let metadata: WindowMetadata
    let frames: [CGRect]
    let windowFrame: CGRect
}

enum AXSnapshotSkip { case warmup, rate }

struct SystemCaptureLockProbe: CaptureLockProbe {
    var isLockedOrScreenSaving: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        let locked = session["CGSSessionScreenIsLocked"] as? Bool ?? false
        let saverFlag = (session["CGSSessionScreenSaverIsActive"] as? Bool ?? false) ||
            (session["CGSSessionScreenSaverIsRunning"] as? Bool ?? false)
        return locked || saverFlag || CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }
}

struct SystemCaptureClock: CaptureClock {
    var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var idleSeconds: TimeInterval {
        guard let anyInputEvent = CGEventType(rawValue: ~0) else { return .infinity }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEvent)
    }
}

struct LiveAXSource: AXElementSource {
    typealias Element = AXUIElement
    let read: (AXUIElement, String) -> AnyObject?
    let currentBudget: () -> AXCaptureBudget?
    let switchBudget: (AXCaptureBudget) -> Void
    private var budget: AXCaptureBudget? { currentBudget() }
    func value(_ element: AXUIElement, key: String) -> String? {
        guard let result = read(element, key) else { return nil }
        if let text = result as? String { return text }
        if let url = result as? URL { return url.absoluteString }
        return nil
    }
    func role(_ element: AXUIElement) -> String { value(element, key: "AXRole") ?? "" }
    func subrole(_ element: AXUIElement) -> String { value(element, key: "AXSubrole") ?? "" }
    func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        guard limit > 0 else { return [] }
        AXUIElementSetMessagingTimeout(element, 0.04)
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit, &values) == .success else { return [] }
        return values as? [AXUIElement] ?? []
    }
    func childCount(_ element: AXUIElement) -> Int? {
        AXUIElementSetMessagingTimeout(element, 0.04)
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count) == .success else { return nil }
        return count
    }
    func metadataValues(_ element: AXUIElement, includeChildren: Bool, limit: Int) -> AXNodeValues<AXUIElement>? {
        var expectedChildren = 0
        if includeChildren {
            var count: CFIndex = 0
            budget?.recordAXCall()
            let countError = AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
            guard countError == .success, count >= 0, count <= limit else {
                if countError == .success && count > limit { budget?.recordNodeOverflow() }
                if countError == .cannotComplete { budget?.recordTimeout() }
                return nil
            }
            expectedChildren = count
        }
        let keys = includeChildren ? ["AXRole", "AXSubrole", "AXChildren", "AXURL"] : ["AXRole", "AXSubrole", "AXURL"]
        var raw: CFArray?
        budget?.recordAXCall()
        let error = AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw)
        guard error == .success, let values = raw as? [Any], values.count == keys.count else {
            if error == .cannotComplete { budget?.recordTimeout() }
            return nil
        }
        let role = values[0] as? String ?? ""
        guard !role.isEmpty else { return nil }
        let urlIndex = includeChildren ? 3 : 2
        let url = (values[urlIndex] as? URL)?.absoluteString ?? values[urlIndex] as? String
        let children: [AXUIElement]?
        if includeChildren {
            children = values[2] as? [AXUIElement] ?? (limit == 0 ? [] : nil)
            guard let children, AXChildBatch.complete(expected: expectedChildren, received: children.count, limit: limit) else { return nil }
        } else { children = nil }
        return AXNodeValues(role: role, subrole: values[1] as? String ?? "", url: url, children: children)
    }
    func frameSearch(_ element: AXUIElement) -> AXFrameSearch<AXUIElement> {
        let parameter: [String: Any] = [
            "AXSearchKey": "AXFrameSearchKey", "AXResultsLimit": -1,
            "AXDirection": "AXDirectionNext", "AXImmediateDescendantsOnly": false
        ]
        var raw: CFTypeRef?
        budget?.recordAXCall()
        let error = AXUIElementCopyParameterizedAttributeValue(element, "AXUIElementsForSearchPredicate" as CFString, parameter as CFDictionary, &raw)
        if error == .attributeUnsupported || error == .notImplemented { return .unsupported }
        guard error == .success else {
            if error == .cannotComplete { budget?.recordTimeout() }
            return .error
        }
        guard let frames = raw as? [AXUIElement] else { return .error }
        return .supported(frames)
    }
    func ancestryValues(_ element: AXUIElement) -> AXAncestryValues<AXUIElement>? {
        let keys = ["AXRole", "AXSubrole", "AXParent", "AXWindow"]
        var raw: CFArray?
        budget?.recordAXCall()
        let error = AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw)
        guard error == .success, let values = raw as? [Any], values.count == keys.count,
              let role = values[0] as? String else {
            if error == .cannotComplete { budget?.recordTimeout() }
            return nil
        }
        func axElement(_ value: Any) -> AXUIElement? {
            let object = value as AnyObject
            guard CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
            return (object as! AXUIElement)
        }
        return AXAncestryValues(role: role, subrole: values[1] as? String ?? "",
            parent: axElement(values[2]), window: axElement(values[3]))
    }
    func useBudget(_ budget: AXCaptureBudget) { switchBudget(budget) }
}

/// AX calls run on CaptureService's utility queue. Metadata, fallback and
/// content have independent ceilings to limit the load on this Mac.
final class AccessibilityReader {
    private var enhancement = AccessibilityPreparation()
    private var walkLimiter = MetadataWalkLimiter()
    private(set) var lastSkip: AXSnapshotSkip?
    private(set) var lastFastpathCalls = 0
    private(set) var lastFastpathNoWebFocus = false
    private(set) var lastFallbackIncomplete = false
    private(set) var enhancementResults: [String] = []
    private var budget: AXCaptureBudget?
    private var messagingTimeout: Float = 0.04
    var shouldStop: () -> Bool = { false }
    func beginCapture() {
        budget = AXCaptureBudget(uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
    }
    func prepare(pid: pid_t, enabled: Bool, electronOrChromium: Bool) {
        guard !shouldStop() else { return }
        let results = enhancement.prepare(pid: pid, enabled: enabled, electronOrChromium: electronOrChromium,
            now: ProcessInfo.processInfo.systemUptime) { attribute in
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.04)
            let error = AXUIElementSetAttributeValue(application, attribute.rawValue as CFString, kCFBooleanTrue)
            return AXEnhancementResult(Self.errorName(error))
        }
        enhancementResults.append(contentsOf: results.map(\.name))
    }
    func takeEnhancementResults() -> [String] {
        let results = enhancementResults
        enhancementResults = []
        return results
    }
    private static func errorName(_ error: AXError) -> String {
        switch error {
        case .success: "success"
        case .attributeUnsupported: "attributeUnsupported"
        case .parameterizedAttributeUnsupported: "parameterizedAttributeUnsupported"
        case .notImplemented: "notImplemented"
        case .illegalArgument: "illegalArgument"
        case .cannotComplete: "cannotComplete"
        case .failure: "failure"
        case .invalidUIElement: "invalidUIElement"
        case .invalidUIElementObserver: "invalidUIElementObserver"
        case .noValue: "noValue"
        case .notEnoughPrecision: "notEnoughPrecision"
        case .actionUnsupported: "actionUnsupported"
        case .notificationUnsupported: "notificationUnsupported"
        case .notificationAlreadyRegistered: "notificationAlreadyRegistered"
        case .notificationNotRegistered: "notificationNotRegistered"
        case .apiDisabled: "apiDisabled"
        @unknown default: "unknown_\(error.rawValue)"
        }
    }
    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        guard budget?.allowsRead == true else { return nil }
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var value: CFTypeRef?
        budget?.recordAXCall()
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard error == .success else { if error == .cannotComplete { budget?.recordTimeout() }; return nil }
        return value
    }
    private func string(_ element: AXUIElement, _ name: String) -> String? {
        guard let value = attribute(element, name) else { return nil }
        if let string = value as? String { return string }
        if let url = value as? URL { return url.absoluteString }
        return nil
    }
    private func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let result = attribute(element, name), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }
    private var source: LiveAXSource { LiveAXSource(read: { [unowned self] in self.attribute($0, $1) }, currentBudget: { [unowned self] in self.budget }, switchBudget: { [unowned self] in self.budget = $0 }) }
    func snapshot(pid: pid_t, webCapable: Bool = false, purpose: AXSnapshotPurpose = .capture,
                  trustTopLevel: Bool = false, enhanceWhenEmpty: Bool = false, electronOrChromium: Bool = false) -> AXSnapshot? {
        lastSkip = nil
        lastFastpathCalls = 0
        lastFastpathNoWebFocus = false
        lastFallbackIncomplete = false
        let now = ProcessInfo.processInfo.systemUptime
        if (purpose == .capture || purpose == .clipboard) && enhancement.warming(pid: pid, now: now) { lastSkip = .warmup; return nil }
        guard let budget, budget.allowsRead else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.04)
        guard let window = element(application, "AXFocusedWindow") else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.04)
        let title = string(window, "AXTitle") ?? ""
        let number = attribute(window, "AXWindowNumber") as? NSNumber
        let windowKey = number.map { UInt64($0.uint32Value) } ?? UInt64(CFHash(window))
        guard walkLimiter.shouldWalk(pid: pid, window: windowKey, title: title, now: now, purpose: purpose) else {
            lastSkip = .rate; return nil
        }
        let document = string(window, "AXDocument").flatMap { raw -> String? in
            if let url = URL(string: raw), url.isFileURL { return url.path }
            return raw.hasPrefix("/") ? raw : nil
        }
        let preludeCalls = budget.axCalls
        let fast = webCapable && purpose != .inventory
        let limits = purpose == .inventory ? AXMetadataLimits.inventory : (fast ? AXMetadataLimits.focusedWeb : AXMetadataLimits.shallow)
        let metadataBudget = AXCaptureBudget(limits: limits, uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        let fallbackBudget = metadataBudget
        self.budget = metadataBudget
        var webRoot: AXUIElement?
        var webRoots: [AXUIElement] = []
        var focusedElement: AXUIElement?
        if fast {
            messagingTimeout = AXFocusCheck.focusedElementTimeoutSeconds
            AXUIElementSetMessagingTimeout(application, messagingTimeout)
            focusedElement = element(application, "AXFocusedUIElement")
            messagingTimeout = 0.04
            AXUIElementSetMessagingTimeout(application, messagingTimeout)
            if let focusedElement {
                webRoot = AXCaptureTraversal.focusedWebArea(focus: focusedElement, window: window, source: source,
                    budget: metadataBudget, same: { CFEqual($0, $1) })
            }
            lastFastpathCalls = metadataBudget.axCalls
            if webRoot == nil {
                lastFastpathNoWebFocus = true
                focusedElement = nil
            }
        }
        let usedWindowFallback = fast && webRoot == nil
        let walkBudget = usedWindowFallback
            ? AXCaptureBudget(limits: AXMetadataLimits.windowFallback, uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
            : metadataBudget
        self.budget = walkBudget
        let found = AXCaptureTraversal.metadata(root: webRoot ?? window, source: source, budget: walkBudget,
            fallbackBudget: usedWindowFallback ? walkBudget : fallbackBudget, trustTopLevel: trustTopLevel,
            onTopLevelWebArea: { webRoots.append($0) }, collectDocuments: !webCapable)
        if usedWindowFallback && !found.complete { lastFallbackIncomplete = true }
        if fast { lastFastpathCalls = metadataBudget.axCalls }
        let web = AXMetadataResult(urls: found.urls, complete: found.complete, primaryURL: found.primaryURL,
            unreadableURL: found.unreadableURL, treeEmpty: found.treeEmpty, endReason: found.endReason,
            predicateSupport: found.predicateSupport, predicateCounts: found.predicateCounts,
            nodesVisited: found.nodesVisited, axCalls: found.axCalls + preludeCalls,
            documentPaths: found.documentPaths)
        self.budget = AXCaptureBudget(uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        if !fast { enhancement.observeFirstSnapshot(pid: pid, empty: web.treeEmpty, complete: web.complete) }
        if !fast && enhanceWhenEmpty && !electronOrChromium && web.complete && web.treeEmpty {
            prepare(pid: pid, enabled: true, electronOrChromium: false)
        }
        return AXSnapshot(window: window, webRoot: webRoot, webRoots: webRoots,
            usedWindowFallback: usedWindowFallback, focusedElement: focusedElement,
            metadata: WindowMetadata(title: title, url: web.primaryURL, documentPath: document,
                webAreaURLs: web.urls, metadataComplete: web.complete, unreadableWebAreaURL: web.unreadableURL,
                treeEmpty: web.treeEmpty), windowID: number?.uint32Value, windowKey: windowKey, walk: web)
    }
    func focusStatus(_ window: AXUIElement, pid: pid_t) -> FocusStatus {
        // Independent small budget: a spent content walk cannot masquerade as a password field.
        let previous = budget
        budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 4, maxSeconds: AXFocusCheck.budgetSeconds), uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        messagingTimeout = AXFocusCheck.messagingTimeoutSeconds
        defer { budget = previous; messagingTimeout = 0.04 }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, AXFocusCheck.messagingTimeoutSeconds)
        let focus = element(application, "AXFocusedUIElement") ?? element(window, "AXFocusedUIElement")
        guard let focusBudget = budget else { return .unavailable }
        return AXFocusCheck.check(element: focus, source: source, budget: focusBudget)
    }
    func text(snapshot: AXSnapshot, pid: pid_t) -> (AXContentSelection, Double, Double) {
        let started = ProcessInfo.processInfo.systemUptime
        budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 4, maxSeconds: 0.15),
            uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        let application = AXUIElementCreateApplication(pid)
        if let expected = snapshot.focusedElement {
            guard let actual = element(application, "AXFocusedUIElement"), CFEqual(actual, expected) else {
                return (AXContentSelection(text: nil), 0, 0)
            }
        }
        let roots = snapshot.webRoots
        let permissions = AXWebTextPipeline.permissions(metadata: snapshot.walk, rootCount: roots.count)
        var markerMs = 0.0
        let result = AXWebTextPipeline.select(roots: roots, markerAllowed: permissions.marker,
            walkAllowed: permissions.walk, marker: { root in
                guard !self.shouldStop() else { return .error }
                let markerStarted = ProcessInfo.processInfo.systemUptime
                AXUIElementSetMessagingTimeout(root, 0.1)
                defer {
                    AXUIElementSetMessagingTimeout(root, 0.04)
                    markerMs += (ProcessInfo.processInfo.systemUptime - markerStarted) * 1_000
                }
                var range: CFTypeRef?
                let rangeError = AXUIElementCopyParameterizedAttributeValue(root,
                    "AXTextMarkerRangeForUIElement" as CFString, root, &range)
                guard rangeError == .success, let range, !self.shouldStop() else { return .error }
                var value: CFTypeRef?
                let textError = AXUIElementCopyParameterizedAttributeValue(root,
                    "AXStringForTextMarkerRange" as CFString, range, &value)
                guard textError == .success, let text = value as? String, !self.shouldStop() else { return .error }
                return .text(text)
            }, walk: {
                self.budget = AXCaptureBudget(limits: snapshot.usedWindowFallback
                    ? AXWalkBudget(maxNodes: 1_500, maxSeconds: 0.15) : AXWalkBudget(),
                    uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: self.shouldStop)
                guard let budget = self.budget, budget.allowsRead else { return nil }
                var focused = ""
                if let focus = snapshot.focusedElement,
                   !AXWalkBudget.isSecure(role: self.string(focus, "AXRole") ?? "",
                                          subrole: self.string(focus, "AXSubrole") ?? "") {
                    focused = AXCaptureTraversal.focusedText(element: focus, source: self.source, budget: budget) ?? ""
                }
                let walkRoots = roots.isEmpty ? [snapshot.window] : roots
                let walked = walkRoots.compactMap { AXCaptureTraversal.walk(root: $0, source: self.source,
                    budget: budget) }.joined(separator: "\n")
                let text = String((focused + "\n" + walked).prefix(32_000))
                return budget.stopped || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            })
        budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 4, maxSeconds: 0.15),
            uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        if let expected = snapshot.focusedElement {
            guard let actual = element(application, "AXFocusedUIElement"), CFEqual(actual, expected) else {
                return (AXContentSelection(text: nil, markerErrors: result.markerErrors,
                    markerTruncated: result.markerTruncated),
                    (ProcessInfo.processInfo.systemUptime - started) * 1_000, markerMs)
            }
        }
        return (shouldStop() ? AXContentSelection(text: nil, markerErrors: result.markerErrors,
            markerTruncated: result.markerTruncated) : result,
            (ProcessInfo.processInfo.systemUptime - started) * 1_000, markerMs)
    }
    private func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, "AXPosition"), let size = attribute(element, "AXSize"),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
    func windowFrame(_ snapshot: AXSnapshot) -> CGRect? {
        let previous = budget
        budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 4, maxSeconds: 0.15), uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        defer { budget = previous }
        return frame(snapshot.window)
    }
    func cropGeometry(_ snapshot: AXSnapshot) -> (window: CGRect, areas: [CGRect])? {
        guard !snapshot.webRoots.isEmpty else { return nil }
        let previous = budget
        budget = AXCaptureBudget(limits: AXWalkBudget(maxNodes: 32, maxSeconds: 0.15), uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        defer { budget = previous }
        guard let windowFrame = frame(snapshot.window) else { return nil }
        var frames: [CGRect] = []
        for root in snapshot.webRoots {
            guard let areaFrame = frame(root) else { return nil }
            frames.append(areaFrame)
        }
        return (windowFrame, frames)
    }
    /// Recheck only previously gated roots for cropped OCR. This does not
    /// repeat the focused-window fallback discovery inside its two-second cap.
    func confirmCheckedAreas(_ snapshot: AXSnapshot, pid: pid_t, trustTopLevel: Bool) -> AXCheckedAreas? {
        guard !snapshot.webRoots.isEmpty else { return nil }
        let checkBudget = AXCaptureBudget(limits: AXMetadataLimits.windowFallback,
            uptime: { ProcessInfo.processInfo.systemUptime }, shouldStop: shouldStop)
        budget = checkBudget
        let application = AXUIElementCreateApplication(pid)
        guard let window = element(application, "AXFocusedWindow"), CFEqual(window, snapshot.window),
              string(window, "AXTitle") == snapshot.metadata.title else { return nil }
        let document = string(window, "AXDocument").flatMap { raw -> String? in
            if let url = URL(string: raw), url.isFileURL { return url.path }
            return raw.hasPrefix("/") ? raw : nil
        }
        guard document == snapshot.metadata.documentPath else { return nil }
        var urls: [String] = []
        for root in snapshot.webRoots {
            guard let containingWindow = element(root, "AXWindow"), CFEqual(containingWindow, window) else { return nil }
            let found = AXCaptureTraversal.metadata(root: root, source: source, budget: checkBudget,
                trustTopLevel: trustTopLevel)
            guard found.complete, !found.unreadableURL, !found.urls.isEmpty else { return nil }
            urls.append(contentsOf: found.urls)
        }
        guard Set(urls) == Set(snapshot.metadata.webAreaURLs) else { return nil }
        let provisional = AXSnapshot(window: window, webRoot: snapshot.webRoot,
            webRoots: snapshot.webRoots, usedWindowFallback: snapshot.usedWindowFallback,
            focusedElement: snapshot.focusedElement, metadata: snapshot.metadata,
            windowID: snapshot.windowID, windowKey: snapshot.windowKey, walk: snapshot.walk)
        guard let geometry = cropGeometry(provisional) else { return nil }
        return AXCheckedAreas(window: window, metadata: WindowMetadata(title: snapshot.metadata.title,
            url: urls.first, documentPath: document, webAreaURLs: urls), frames: geometry.areas,
            windowFrame: geometry.window)
    }
}

/// Async protocol bridge for callers that already hold a stage-2 permit.
/// The live coordinator uses the same bounded reader directly to retain its
/// walk-duration sample alongside the returned text.
struct GatedAXContentAdapter: GatedContentReader, @unchecked Sendable {
    let reader: AccessibilityReader
    let pid: pid_t
    let window: AXUIElement
    let metadata: WindowMetadata
    func readContent(using permit: ContentReadPermit) async throws -> String? {
        guard permit.window.title == metadata.title,
              permit.window.url == metadata.url,
              permit.window.documentPath == metadata.documentPath,
              reader.focusStatus(window, pid: pid) == .safe else { return nil }
        guard let current = reader.snapshot(pid: pid, webCapable: metadata.webAreaURLs.count > 0,
            purpose: .confirmation), OCRSnapshotMatch.sameWindow(before: metadata, after: current.metadata,
                webCapable: metadata.webAreaURLs.count > 0) else { return nil }
        return reader.text(snapshot: current, pid: pid).0.text
    }
}

/// Only called after both exclusion stages pass and AX text is empty. The
/// screenshot remains a CGImage in memory and is released after Vision returns.
actor FocusedWindowOCR {
    private func backingScale(for frame: CGRect) -> CGFloat? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetDisplaysWithRect(frame, UInt32(displays.count), &displays, &count) == .success,
              count > 0 else { return nil }
        var scale: CGFloat?
        for display in displays.prefix(Int(count)) {
            let bounds = CGDisplayBounds(display)
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            let horizontal = CGFloat(CGDisplayPixelsWide(display)) / bounds.width
            let vertical = CGFloat(CGDisplayPixelsHigh(display)) / bounds.height
            guard horizontal.isFinite, vertical.isFinite,
                  abs(horizontal - vertical) < 0.01 else { return nil }
            if let scale, abs(scale - horizontal) >= 0.01 { return nil }
            scale = horizontal
        }
        return scale
    }
    func recognize(pid: pid_t, title: String, windowID: UInt32?, focusedWindowFrame: CGRect?, checkedFrames: [CGRect]?,
                   checkedWindowFrame: CGRect?) async -> OCRRecognitionResult {
        let started = ProcessInfo.processInfo.systemUptime
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let matches = content.windows.filter {
                $0.owningApplication?.processID == pid && OCRWindowMatch.matches(
                    id: $0.windowID, title: $0.title, frame: $0.frame,
                    expectedID: windowID, expectedTitle: title, expectedFrame: focusedWindowFrame)
            }
            guard matches.count == 1, let window = matches.first else {
                return .failed(matches.isEmpty ? .ocrWindowMissing : .ocrWindowAmbiguous)
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let configuration = SCStreamConfiguration()
            guard let backingScale = backingScale(for: window.frame),
                  let request = OCRCaptureSize.make(windowSize: window.frame.size,
                      backingScale: backingScale) else { return .failed(.ocrScaleUnavailable) }
            configuration.width = request.width
            configuration.height = request.height
            configuration.scalesToFit = true
            configuration.preservesAspectRatio = false
            let captureStartedMs = Clock.milliseconds()
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            let captureCompletedMs = Clock.milliseconds()
            guard CGSize(width: image.width, height: image.height) == request.imageSize else { return .failed(.ocrImageSizeMismatch) }
            guard !SystemCaptureLockProbe().isLockedOrScreenSaving else { return .failed(.ocrCancelled) }
            let images: [CGImage]
            let cropRects: [CGRect]?
            if let checkedFrames {
                guard let checkedWindowFrame,
                      abs(checkedWindowFrame.minX - window.frame.minX) <= 1,
                      abs(checkedWindowFrame.minY - window.frame.minY) <= 1,
                      abs(checkedWindowFrame.width - window.frame.width) <= 1,
                      abs(checkedWindowFrame.height - window.frame.height) <= 1,
                      let rects = OCRCropPolicy.rects(checkedFrames: checkedFrames,
                          windowFrame: checkedWindowFrame, request: request, imageSize: request.imageSize),
                      !rects.isEmpty else { return .failed(.ocrCropMismatch) }
                var crops: [CGImage] = []
                for rect in rects {
                    guard let crop = image.cropping(to: rect) else { return .failed(.ocrCropMismatch) }
                    crops.append(crop)
                }
                images = crops; cropRects = rects
            } else { images = [image]; cropRects = nil }
            let attempt = OCRPreparedImageRecognition.attempt(images: images) { image in
                if OCRDebugFailure.isOn { throw OCRDebugFailure.error }
                return try VisionTextRecognizer().recognize(image)
            }
            guard attempt.didAttemptRecognition else { return .failed(.ocrCaptureFailed) }
            let acquisition = attempt.text.flatMap { text -> OCRObservationAcquisition? in
                guard !text.isEmpty, let regions = attempt.regions else { return nil }
                let scope: OCRObservationCaptureScope = cropRects == nil ? .fullWindow : .checkedWebAreaRegions
                let inputs = regions.enumerated().map { index, region in
                    let rect = cropRects.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                    let boundary: OCRObservationBoundary = rect == nil ? .fullWindow : .checkedRegionInset
                    let image = images[index]
                    return OCRObservationRegionInput(
                        ordinal: index,
                        pixelSize: OCRObservationPixelSize(width: image.width, height: image.height),
                        sourceRectInCapturePixels: rect.map(Self.observationRect),
                        boundary: boundary,
                        candidateTexts: region.candidateTexts,
                        textObservations: region.observations)
                }
                return OCRObservationAcquisition(
                    fullText: text,
                    captureStartedMs: captureStartedMs,
                    captureCompletedMs: captureCompletedMs,
                    request: regions.first?.request ?? VisionTextRecognizer.settings(for: OCRRequestFactory.make()),
                    captureImagePixelSize: OCRObservationPixelSize(width: image.width, height: image.height),
                    captureScope: scope,
                    regions: inputs)
            }
            return OCRRecognitionResult(text: attempt.text,
                observation: acquisition,
                durationMs: (ProcessInfo.processInfo.systemUptime - started) * 1_000,
                didAttemptRecognition: true,
                failure: attempt.text == nil ? .ocrRecognitionFailed : nil,
                windowFrame: window.frame)
        } catch {
            return OCRRecognitionResult(text: nil, observation: nil, durationMs: (ProcessInfo.processInfo.systemUptime - started) * 1_000,
                didAttemptRecognition: false, failure: .ocrCaptureFailed)
        }
    }

    private static func observationRect(_ rect: CGRect) -> OCRObservationRect {
        OCRObservationRect(x: Double(rect.origin.x), y: Double(rect.origin.y),
                           width: Double(rect.size.width), height: Double(rect.size.height))
    }
}

enum OCRWindowMatch {
    static func matches(id: UInt32, title: String?, frame: CGRect,
                        expectedID: UInt32?, expectedTitle: String, expectedFrame: CGRect?) -> Bool {
        guard title == expectedTitle else { return false }
        if let expectedID { return id == expectedID }
        guard let expectedFrame else { return true }
        return sameFrame(frame, expectedFrame)
    }
    static func sameFrame(_ frame: CGRect, _ expectedFrame: CGRect) -> Bool {
        abs(frame.minX - expectedFrame.minX) <= 1 &&
            abs(frame.minY - expectedFrame.minY) <= 1 &&
            abs(frame.width - expectedFrame.width) <= 1 &&
            abs(frame.height - expectedFrame.height) <= 1
    }
    static func confirmsGeometry(original: CGRect, captured: CGRect?, current: CGRect?) -> Bool {
        guard let captured, let current else { return false }
        return current == original && sameFrame(current, captured)
    }
}

/// Qualification hook: a process launched with `--debug-force-ocr-failure`
/// throws instead of calling Vision, so OCR recovery can be shown end to end.
/// The recovery relaunch passes no arguments, so the new process is unaffected.
enum OCRDebugFailure {
    static let argument = "--debug-force-ocr-failure"
    static let isOn = CommandLine.arguments.contains(argument)
    static let error = NSError(domain: "MinniDebugForcedOCRFailure", code: 1)
}

struct OCRPreparedImageRecognition {
    struct Attempt: Sendable {
        let didAttemptRecognition: Bool
        let text: String?
        let regions: [VisionOCRRegionResult]?
    }

    static func attempt(images: [CGImage], recognize: (CGImage) throws -> VisionOCRRegionResult) -> Attempt {
        guard !images.isEmpty else { return Attempt(didAttemptRecognition: false, text: nil, regions: nil) }
        var regions: [VisionOCRRegionResult] = []
        for image in images {
            do { regions.append(try recognize(image)) }
            catch {
                let failure = error as NSError
                minniLog.error("OCR recognition failed: \(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
                return Attempt(didAttemptRecognition: true, text: nil, regions: nil)
            }
        }
        return Attempt(didAttemptRecognition: true, text: regions.map(\.text).joined(separator: "\n"), regions: regions)
    }
}

struct OCRRecognitionResult: Sendable {
    let text: String?
    let observation: OCRObservationAcquisition?
    let durationMs: Double
    let didAttemptRecognition: Bool
    var failure: CaptureExitReason? = nil
    var windowFrame: CGRect? = nil
    static let unavailable = failed(.ocrCaptureFailed)
    static func failed(_ reason: CaptureExitReason) -> Self {
        Self(text: nil, observation: nil, durationMs: 0, didAttemptRecognition: false, failure: reason)
    }
}

/// Measurement-only factory that shows what a thumbnail comparison would cost.
/// Runtime OCR routing never creates or compares a thumbnail.
enum OCRThumbnail {
    static func make(images: [CGImage]) -> [UInt8]? {
        guard !images.isEmpty else { return nil }
        var sums = [Int](repeating: 0, count: 64 * 40)
        for image in images {
            var pixels = [UInt8](repeating: 0, count: 64 * 40)
            let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: 64, height: 40,
                    bitsPerComponent: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.interpolationQuality = .low
                context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 40))
                return true
            }
            guard rendered else { return nil }
            for index in pixels.indices { sums[index] += Int(pixels[index]) }
        }
        return sums.map { UInt8($0 / images.count) }
    }
}

struct VisionOCRRegionResult: Sendable {
    let text: String
    let candidateTexts: [String]
    let observations: [OCRObservationTextInput]
    let request: OCRObservationRequestSettings
}

private struct VisionTextRecognizer {
    static func settings(for request: VNRecognizeTextRequest) -> OCRObservationRequestSettings {
        OCRObservationRequestSettings(
            revision: Int(request.revision),
            recognitionLevel: request.recognitionLevel == .accurate ? "accurate" : "fast",
            usesLanguageCorrection: request.usesLanguageCorrection,
            automaticallyDetectsLanguage: request.automaticallyDetectsLanguage,
            recognitionLanguages: request.recognitionLanguages)
    }

    func recognize(_ image: CGImage) throws -> VisionOCRRegionResult {
        let request = OCRRequestFactory.make()
        try VNImageRequestHandler(cgImage: image).perform([request])
        let candidates = request.results?.compactMap { observation in
            observation.topCandidates(1).first.map { (observation, $0) }
        } ?? []
        let texts = candidates.map { $0.1.string }
        let observations = candidates.enumerated().map { index, pair in
            let result = pair.0
            let candidate = pair.1
            let box = OCRObservationRect(x: Double(result.boundingBox.origin.x),
                                         y: Double(result.boundingBox.origin.y),
                                         width: Double(result.boundingBox.size.width),
                                         height: Double(result.boundingBox.size.height))
            return OCRObservationTextInput(ordinal: index, text: candidate.string,
                                           boundingBox: box, confidence: Double(candidate.confidence))
        }
        return VisionOCRRegionResult(text: texts.joined(separator: "\n"), candidateTexts: texts.isEmpty ? [""] : texts,
                                     observations: observations, request: Self.settings(for: request))
    }
}
