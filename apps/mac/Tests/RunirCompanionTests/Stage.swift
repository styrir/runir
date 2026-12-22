import AppKit
import SwiftUI
import TestSupport
@testable import RunirCompanion
@testable import RunirTestRun

/// Draws a screen in a window that is never shown, so that what drawing it costs, and what VoiceOver gets from it,
/// can be tested without a logged-in display.
@MainActor final class Stage {
    /// What one drawing may take in a test, in seconds. The app may hold its window for a tenth of a second, and
    /// `scripts/check-interface-holds.sh` holds it to that. The tests run a build that is not optimised, in which the
    /// app's own code takes several times as long, so here it is three tenths: building a list of hundreds of rows at
    /// once takes seconds.
    static let limit = 0.3

    let window: NSWindow
    private let host: NSView

    init(_ view: some View, width: CGFloat = 1_146, height: CGFloat = 835) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        // VoiceOver sets this on every app it reads. Until something does, SwiftUI builds nothing for Accessibility.
        NSApp.perform(Selector(("setAccessibilityEnhancedUserInterface:")), with: true as NSNumber)
        let host = NSHostingView(rootView: view)
        // As large as asked for, also when the view would do with less.
        host.sizingOptions = []
        self.host = host
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        draw()
    }

    /// Draws what is due now. The seconds of work it took, which would hold the window: as an undisturbed core would
    /// need, since other builds can make this one five times as slow. See `HoldWatch`.
    @discardableResult func draw() -> Double {
        Self.seconds {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
        }
    }

    static func seconds(_ work: () -> Void) -> Double {
        let start = HoldWatch.workOfThisThread()
        work()
        return Double(HoldWatch.workOfThisThread().time(since: start)) / 1e9
    }

    /// Waits for the event itself, however slow the Mac is. The longest any single drawing took meanwhile.
    @discardableResult func until(line: Int = #line, _ holds: () -> Bool) async throws -> Double {
        var longest = draw()
        let limit = Date().addingTimeInterval(20)
        while !holds() {
            guard Date() < limit else { throw StageError.neverCame(line: line, elements.prefix(400).map { "\($0.role) «\($0.label)» «\($0.value)»" }) }
            try await Task.sleep(for: .milliseconds(10))
            longest = max(longest, draw())
        }
        return longest
    }
    enum StageError: Error { case neverCame(line: Int, [String]), noSuchElement(String) }

    // MARK: What an assistive app sees

    struct Element {
        let object: NSObject
        let role: String
        let label: String
        let value: String

        @MainActor var frame: NSRect {
            let selector = Selector(("accessibilityFrame"))
            guard object.responds(to: selector) else { return .zero }
            typealias Frame = @convention(c) (NSObject, Selector) -> NSRect
            return unsafeBitCast(object.method(for: selector), to: Frame.self)(object, selector)
        }

        @MainActor func focus() {
            let selector = Selector(("setAccessibilityFocused:"))
            guard object.responds(to: selector) else { return }
            typealias Focus = @convention(c) (NSObject, Selector, Bool) -> Void
            unsafeBitCast(object.method(for: selector), to: Focus.self)(object, selector, true)
        }

        /// As VoiceOver does. False when it cannot be pressed.
        @MainActor @discardableResult func press() -> Bool {
            let selector = Selector(("accessibilityPerformPress"))
            guard object.responds(to: selector) else { return false }
            typealias Press = @convention(c) (NSObject, Selector) -> Bool
            return unsafeBitCast(object.method(for: selector), to: Press.self)(object, selector)
        }
    }

    /// The page, if it scrolls.
    var scroller: NSScrollView? {
        func look(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(look).first }
        return look(host)
    }

    /// What can be read in the part of the page that is on screen.
    var visibleWords: [String] {
        let frame = window.convertToScreen(host.convert(host.bounds, to: nil))
        return elements.filter { $0.frame.intersects(frame) }.flatMap { [$0.label, $0.value] }.filter { !$0.isEmpty }
    }

    /// How many pixels are blue, as the theme's accent is, within three points of an element's edge. Its exact shade
    /// depends on the display the picture is made for.
    func accent(around element: Element) -> Int {
        draw()
        guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return 0 }
        host.cacheDisplay(in: host.bounds, to: picture)
        let frame = host.convert(window.convertFromScreen(element.frame), from: nil).insetBy(dx: -3, dy: -3)
        let scale = CGFloat(picture.pixelsWide) / host.bounds.width
        var count = 0
        for x in Int(frame.minX * scale)..<Int(frame.maxX * scale) {
            for y in Int(frame.minY * scale)..<Int(frame.maxY * scale) {
                guard let color = picture.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.5 else { continue }
                if color.blueComponent > 0.8, color.blueComponent - color.redComponent > 0.3 { count += 1 }
            }
        }
        return count
    }

    /// All views of AppKit in the page.
    var viewCount: Int {
        func count(_ view: NSView) -> Int { view.subviews.reduce(1) { $0 + count($1) } }
        return scroller.map(count) ?? 0
    }

    /// The view a click at this point, from the bottom left of the window, goes to.
    func hit(_ point: CGPoint) -> NSView? { window.contentView?.superview?.hitTest(point) }

    func key(_ characters: String, code: UInt16) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                               characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { continue }
            window.sendEvent(event)
        }
    }

    var elements: [Element] {
        var found: [Element] = []
        func ask(_ object: NSObject, _ name: String) -> Any? {
            let selector = Selector((name))
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        func look(_ object: NSObject, _ depth: Int) {
            guard depth < 60 else { return }
            found.append(Element(object: object, role: ask(object, "accessibilityRole") as? String ?? "",
                                 label: ask(object, "accessibilityLabel") as? String ?? "", value: ask(object, "accessibilityValue") as? String ?? ""))
            for child in ask(object, "accessibilityChildren") as? [NSObject] ?? [] { look(child, depth + 1) }
        }
        look(host, 0)
        return found
    }

    func has(_ label: String) -> Bool { elements.contains { $0.label == label || $0.value == label } }

    /// Presses a button as VoiceOver does. The seconds of work in pressing it and in drawing what comes of it: SwiftUI
    /// does part of that at once.
    @discardableResult func press(_ label: String) throws -> Double {
        guard let element = elements.last(where: { $0.role == "AXButton" && $0.label == label }) else { throw StageError.noSuchElement(label) }
        var isPressed = false
        let pressing = Self.seconds { isPressed = element.press() }
        guard isPressed else { throw StageError.noSuchElement(label) }
        return pressing + draw()
    }
}
