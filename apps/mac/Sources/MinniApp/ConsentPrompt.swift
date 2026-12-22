import AppKit

/// Clicks land on the first try even though the panel is never key.
private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The allow prompt. A non-activating panel: showing it or clicking its buttons
/// never changes the app in front, which is the app being asked about.
@MainActor final class ConsentPrompt {
    private static let width: CGFloat = 320, inset: CGFloat = 14, iconSize: CGFloat = 32, gap: CGFloat = 10
    private static var textWidth: CGFloat { width - inset * 2 - iconSize - gap }
    private let panel: NSPanel
    private let material = NSVisualEffectView()
    private let icon = NSImageView()
    private let question = NSTextField(wrappingLabelWithString: "")
    private static let explanation = "Rúnir reads this app’s text on this Mac. You can change this from the Rúnir menu."
    private let detail = NSTextField(wrappingLabelWithString: explanation)
    private let deny = FirstClickButton(title: "Don’t allow", target: nil, action: nil)
    private let allow = FirstClickButton(title: "Allow", target: nil, action: nil)
    private var bundleID = ""
    private var name = ""
    var onAnswer: (_ bundleID: String, _ name: String, _ allow: Bool) -> Void = { _, _, _ in }

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.setAccessibilityLabel("Rúnir capture permission")

        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 12
        material.layer?.masksToBounds = true
        panel.contentView = material

        icon.imageScaling = .scaleProportionallyUpOrDown
        question.font = .systemFont(ofSize: 13, weight: .semibold)
        question.maximumNumberOfLines = 3
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        deny.target = self; deny.action = #selector(denyAction)
        allow.target = self; allow.action = #selector(allowAction)
        allow.keyEquivalent = "\r"
        for button in [deny, allow] { button.bezelStyle = .rounded; button.sizeToFit() }
        for view in [icon, question, detail, deny, allow] as [NSView] { material.addSubview(view) }
    }

    /// Anchored under Rúnir’s menu-bar item when it has a place on screen, else top right under the menu bar.
    func show(bundleID: String, name: String, under anchor: NSRect?) {
        self.bundleID = bundleID; self.name = name
        detail.stringValue = Self.explanation
        let text = NSMutableAttributedString(string: "Do you want to allow Rúnir to capture ", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        text.append(NSAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]))
        text.append(NSAttributedString(string: "?", attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        question.attributedStringValue = text
        question.setAccessibilityLabel(text.string)
        icon.image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
        icon.setAccessibilityLabel(name)
        let height = layout()

        let inMenuBar = anchor.flatMap { rect in NSScreen.screens.first { $0.frame.contains(NSPoint(x: rect.midX, y: rect.midY)) && rect.minY >= $0.visibleFrame.maxY - 1 } }
        let screen = inMenuBar ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        let centerX = inMenuBar != nil ? anchor!.midX : visible.maxX - Self.width / 2 - 8
        let x = min(max(centerX - Self.width / 2, visible.minX + 8), visible.maxX - Self.width - 8)
        panel.setFrame(NSRect(x: x, y: visible.maxY - height - 6, width: Self.width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    /// Fixed-width layout; returns the panel height.
    private func layout() -> CGFloat {
        let w = Self.width, i = Self.inset
        func textHeight(_ label: NSTextField) -> CGFloat {
            ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: Self.textWidth, height: 1_000)).height ?? 16)
        }
        let qH = textHeight(question), dH = textHeight(detail), bH = allow.frame.height
        let height = i + qH + 3 + dH + 12 + bH + 12
        let textX = i + Self.iconSize + Self.gap
        question.frame = NSRect(x: textX, y: height - i - qH, width: Self.textWidth, height: qH)
        detail.frame = NSRect(x: textX, y: question.frame.minY - 3 - dH, width: Self.textWidth, height: dH)
        icon.frame = NSRect(x: i, y: height - i - Self.iconSize, width: Self.iconSize, height: Self.iconSize)
        allow.frame.origin = NSPoint(x: w - i - allow.frame.width, y: 12)
        deny.frame.origin = NSPoint(x: allow.frame.minX - 8 - deny.frame.width, y: 12)
        material.frame = NSRect(x: 0, y: 0, width: w, height: height)
        return height
    }

    func hide() { panel.orderOut(nil) }

    /// The answer could not be saved yet, so the question stays.
    func showUnsaved() {
        detail.stringValue = "Your answer could not be saved yet. Rúnir keeps trying, and does not capture this app until it is saved."
        let top = panel.frame.maxY, height = layout()
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - height, width: Self.width, height: height), display: true)
    }

    @objc private func allowAction() { onAnswer(bundleID, name, true) }
    @objc private func denyAction() { onAnswer(bundleID, name, false) }
}
