import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

/// A key combination that works in every app.
struct HotKey: Identifiable, Hashable {
    /// What is stored. Do not change one that has been released.
    let id: String
    let label: String
    let keyCode: Int
    let modifiers: Int

    private init(_ id: String, _ label: String, _ modifiers: Int) {
        (self.id, self.label, keyCode, self.modifiers) = (id, label, kVK_Space, modifiers)
    }
    static let optionShiftSpace = HotKey("option-shift-space", "⌥⇧Space", optionKey | shiftKey)
    static let optionSpace = HotKey("option-space", "⌥Space", optionKey)
    static let commandShiftSpace = HotKey("command-shift-space", "⇧⌘Space", cmdKey | shiftKey)
    static let controlShiftSpace = HotKey("control-shift-space", "⌃⇧Space", controlKey | shiftKey)
    static let choices = [optionShiftSpace, optionSpace, commandShiftSpace, controlShiftSpace]

    /// What opens the quick panel until the owner chooses. macOS uses the space
    /// bar with ⌘, ⌃, ⌃⌥, ⌃⌘, ⌥⌘, and in newer versions ⇧⌘.
    static let quickSearch = optionShiftSpace

    enum Refusal: Error { case usedByMacOS, heldByAnotherApp }
    /// Gives a way to let go of the keys again.
    typealias Registering = @MainActor (HotKey, _ action: @escaping @MainActor () -> Void) -> Result<@MainActor () -> Void, Refusal>

    /// Whether one of macOS's own shortcuts, as they are set on this Mac, has
    /// these keys. It would win, and registering would not say so.
    private var isUsedByMacOS: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let all = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return all.contains {
            $0[kHISymbolicHotKeyCode as String] as? Int == keyCode && $0[kHISymbolicHotKeyModifiers as String] as? Int == modifiers
                && $0[kHISymbolicHotKeyEnabled as String] as? Bool == true
        }
    }

    /// Asks macOS for the keys. This needs no permission: the app is told about
    /// this one combination and nothing else that is typed. Another app is
    /// noticed only if it holds the keys for itself alone, as this one does.
    static let register: Registering = { key, action in
        guard !key.isUsedByMacOS else { return .failure(.usedByMacOS) }
        guard let registration = HotKeyRegistration(key, action: action) else { return .failure(.heldByAnotherApp) }
        return .success { registration.release() }
    }
}

@MainActor private final class HotKeyRegistration {
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: @MainActor () -> Void

    init?(_ hotKey: HotKey, action: @escaping @MainActor () -> Void) {
        self.action = action
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, owner in
            // Carbon delivers application events on the main thread.
            MainActor.assumeIsolated { Unmanaged<HotKeyRegistration>.fromOpaque(owner!).takeUnretainedValue().action() }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr, RegisterEventHotKey(
            UInt32(hotKey.keyCode), UInt32(hotKey.modifiers), EventHotKeyID(signature: 0, id: 1),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &key) == noErr else {
            release()
            return nil
        }
    }

    /// Must be called before the last reference goes: the handler points here.
    func release() {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
        (key, handler) = (nil, nil)
    }
}

/// The quick panel: the same search over whatever app is in front, without
/// making this app the active one. A result opens in the main window.
@MainActor @Observable final class QuickSearch: NSObject, NSWindowDelegate {
    let model: RecollectionModel
    /// The keys that open it, or nil for none. The owner's choice is stored.
    var hotKey: HotKey? {
        didSet {
            guard hotKey != oldValue else { return }
            defaults?.set(hotKey?.id ?? Self.storedNone, forKey: Self.storedKey)
            register()
        }
    }
    private(set) var refusal: HotKey.Refusal?
    @ObservationIgnored private var releaseKeys: (@MainActor () -> Void)?
    @ObservationIgnored private let registering: HotKey.Registering
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private let open: (_ id: String, _ from: RecollectionModel) -> Void

    static let storedKey = "quickSearchShortcut"
    private static let storedNone = "none"

    /// Without `defaults` the choice of keys lasts as long as the app runs.
    init(ingest: IngestCoordinator, defaults: UserDefaults? = nil, register: @escaping HotKey.Registering = HotKey.register,
         open: @escaping (_ id: String, _ from: RecollectionModel) -> Void) {
        model = RecollectionModel(ingest: ingest)
        self.defaults = defaults
        registering = register
        self.open = open
        let stored = defaults?.string(forKey: Self.storedKey)
        hotKey = stored == Self.storedNone ? nil : HotKey.choices.first { $0.id == stored } ?? .quickSearch
        super.init()
        self.register()
    }

    private func register() {
        releaseKeys?()
        (releaseKeys, refusal) = (nil, nil)
        guard let hotKey else { return }
        switch registering(hotKey, { [weak self] in self?.toggle() }) {
        case .success(let release): releaseKeys = release
        case .failure(let why): refusal = why
        }
    }

    /// What to press, or nil if there are no keys or they could not be had.
    var shortcut: String? { refusal == nil ? hotKey?.label : nil }

    var help: String {
        guard let hotKey else { return "Quick search has no keys of its own. Choose some in Settings." }
        let otherwise = "Choose other keys in Settings. The Quick search button works either way."
        return switch refusal {
        case .usedByMacOS: "macOS itself uses \(hotKey.label). \(otherwise)"
        case .heldByAnotherApp: "Another app holds \(hotKey.label). \(otherwise)"
        // It may still be shared: macOS does not say.
        case nil: "\(hotKey.label) opens quick search from any app. If something else opens, another app uses the same keys: choose others in Settings."
        }
    }

    func toggle() {
        if let panel, panel.isVisible { hide() } else { show() }
    }

    private func show() {
        let panel = panel ?? make()
        self.panel = panel
        // On the screen the owner is looking at, a little above the middle.
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            let size = NSSize(width: min(760, area.width - 40), height: min(620, area.height - 40))
            panel.setFrame(NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - (area.height - size.height) / 3,
                                  width: size.width, height: size.height), display: true)
        }
        // Drawn anew each time, so that the field has the keyboard and the last words are selected.
        panel.contentView = NSHostingView(rootView: QuickSearchView(model: model, close: { [weak self] in self?.hide() }) { [weak self] id in
            guard let self else { return }
            hide()
            open(id, model)
        })
        panel.makeKeyAndOrderFront(nil)
    }

    /// Ordered out and not closed: the app quits when its last window closes.
    private func hide() {
        panel?.orderOut(nil)
        panel?.contentView = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        // A menu or the choice of days takes the keyboard for a moment and gives it back.
        if panel?.childWindows?.isEmpty != false { hide() }
    }

    private func make() -> NSPanel {
        let panel = QuickPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.title = "Quick search"
        panel.delegate = self
        return panel
    }
}

/// A borderless window refuses the keyboard unless told otherwise.
private final class QuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct QuickSearchView: View {
    let model: RecollectionModel
    let close: () -> Void
    let open: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(spacing: 8) {
                RuneMark(height: 22)
                Text("Quick search").font(Theme.small).foregroundStyle(Theme.dim)
                Spacer()
                Button("Esc", action: close).buttonStyle(.plain).font(Theme.small).foregroundStyle(Theme.dim)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Close quick search")
            }
            RecollectionSearch(model: model, isCompact: true, open: open)
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.dialog).stroke(Theme.controlBorder))
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .task(id: model.request) { await model.run() }
    }
}
