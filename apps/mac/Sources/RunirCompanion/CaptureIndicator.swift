import AppKit
import ApplicationServices
import MinniCore

/// The running agent publishes this state on its menu extra. Read only that
/// label, without prompting for permission or reading any files or windows.
enum CaptureIndicator {
    static let agentID = "com.styrir.minni"
    private static let unavailable = "Check the Rúnir menu for capture status"

    static func current() -> String {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: agentID).first else {
            return "Capture agent not running"
        }
        guard AXIsProcessTrusted() else { return unavailable }
        let agent = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(agent, 0.5)
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
            return result
        }
        if let bar = attribute(agent, kAXExtrasMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
           let items = attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] {
            for item in items {
                for key in [kAXDescriptionAttribute, kAXTitleAttribute] {
                    if let text = attribute(item, key) as? String, let status = label(text) { return status }
                }
            }
        }
        return unavailable
    }

    static func label(_ text: String) -> String? {
        let value = text.lowercased()
        // An older running agent labels itself with the last part of its identifier.
        guard let name = value.hasPrefix("rúnir") ? "rúnir" : agentID.split(separator: ".").last?.lowercased() else { return nil }
        if value == "\(name) needs accessibility permission" { return "Capture needs Accessibility permission" }
        let prefix = "\(name), "
        guard value.hasPrefix(prefix) else { return nil }
        let state = value.dropFirst(prefix.count)
        if state == "capturing" { return "Capturing" }
        if state.hasPrefix("waiting for your answer · ") { return "Waiting for a choice" }
        if state.hasPrefix("paused until ") { return "Paused" }
        if state.hasPrefix("checking · ") { return "Checking capture…" }
        if state == "a settings change is not saved yet" { return "Capture settings not saved" }
        if state.hasPrefix("not capturing") {
            if state.hasSuffix(" is excluded") { return "Not capturing · excluded" }
            if state.hasSuffix("screen recording permission needed") { return "Capture needs Screen Recording permission" }
            // Only show known fixed messages. A dynamic label may name a site or app.
            let reasons: [MenuCaptureState] = [.privateWindow, .unknownPageAddress, .pageNotReadable,
                .noContent, .captureUnavailable, .recognitionFailed, .windowTooLarge, .passwordField,
                .uncertainArea, .windowUnavailable, .permission, .portTaken, .stopped]
            return reasons.first { $0.line.lowercased() == state }?.line ?? "Not capturing"
        }
        return nil
    }
}
