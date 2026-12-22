import AppKit
import MinniCore

/// Review and change each app's capture choice. Opened from the menu, so it may take focus.
@MainActor final class AppsWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let window: NSWindow
    private let table = NSTableView()
    private let search = NSSearchField()
    private let empty = NSTextField(labelWithString: "")
    private let reset = NSButton(title: "Ask again", target: nil, action: nil)
    private var rows: [AppsListRow] = []
    private let load: () -> (config: MinniConfig?, lastCaptured: [String: Int64])
    private let change: (SettingsChange) -> Void
    var onForget: () -> Void = {}

    init(load: @escaping () -> (config: MinniConfig?, lastCaptured: [String: Int64]),
         change: @escaping (SettingsChange) -> Void) {
        self.load = load; self.change = change
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        super.init()
        window.title = "Rúnir · Apps"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 320)

        search.placeholderString = "Search apps"
        search.delegate = self
        search.setAccessibilityLabel("Search apps")

        for (id, title, width) in [("app", "App", 250.0), ("choice", "Capture", 120.0),
                                   ("last", "Last captured", 110.0), ("source", "Set by", 110.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title; column.width = width; column.minWidth = id == "app" ? 180 : 90
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self; table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 38
        table.allowsEmptySelection = true
        table.setAccessibilityLabel("Apps and their capture choices")
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder

        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        empty.isHidden = true

        reset.target = self; reset.action = #selector(resetAction)
        reset.isEnabled = false
        reset.toolTip = "Remove the choice so Rúnir asks next time this app is in front"
        let note = NSTextField(wrappingLabelWithString: "Don’t allow stops new capture. Events already stored stay until you remove them with Forget.")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        let forget = NSButton(title: "Forget…", target: self, action: #selector(forgetAction))
        let lockIcon = NSImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Locked") ?? NSImage())
        lockIcon.contentTintColor = .secondaryLabelColor
        let locked = NSTextField(wrappingLabelWithString: "Always blocked: " + AppsList.lockedNames.joined(separator: ", "))
        locked.font = .systemFont(ofSize: 11); locked.textColor = .secondaryLabelColor

        let lockedRow = NSStackView(views: [lockIcon, locked]); lockedRow.alignment = .firstBaseline; lockedRow.spacing = 6
        let actions = NSStackView(views: [note, NSView(), forget, reset]); actions.spacing = 8
        let stack = NSStackView(views: [search, scroll, actions, lockedRow])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack); content.addSubview(empty)
        empty.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            search.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.widthAnchor.constraint(equalTo: search.widthAnchor), actions.widthAnchor.constraint(equalTo: search.widthAnchor),
            lockedRow.widthAnchor.constraint(equalTo: search.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -40),
        ])
    }

    func show() {
        reload()
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(search)
    }

    func reload() {
        let data = load()
        rows = data.config.map { AppsList.rows($0, lastCaptured: data.lastCaptured, search: search.stringValue) } ?? []
        if data.config?.appDecisions == nil { empty.stringValue = "Per-app choices start when Rúnir next launches." }
        else if rows.isEmpty { empty.stringValue = search.stringValue.isEmpty ? "No app choices yet. Rúnir asks the first time an app is in front." : "No apps match “\(search.stringValue)”." }
        empty.isHidden = !rows.isEmpty
        table.reloadData()
        reset.isEnabled = table.selectedRow >= 0
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int) -> NSView? {
        let row = rows[index]
        switch column?.identifier.rawValue {
        case "app":
            let icon = NSImageView()
            icon.image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: row.bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
                ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 24).isActive = true
            let label = NSTextField(labelWithString: row.name); label.lineBreakMode = .byTruncatingTail
            let bundle = NSTextField(labelWithString: row.bundleID)
            bundle.font = .systemFont(ofSize: 11); bundle.textColor = .secondaryLabelColor; bundle.lineBreakMode = .byTruncatingMiddle
            let lines = NSStackView(views: [label, bundle]); lines.orientation = .vertical; lines.alignment = .leading; lines.spacing = 1
            let cell = NSStackView(views: [icon, lines]); cell.spacing = 8
            cell.setAccessibilityElement(true); cell.setAccessibilityLabel("\(row.name), \(row.bundleID)")
            return cell
        case "choice":
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: ["Allow", "Don’t allow"])
            popup.selectItem(at: row.decision == .allow ? 0 : 1)
            popup.controlSize = .small; popup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            popup.tag = index; popup.target = self; popup.action = #selector(choiceChanged(_:))
            popup.setAccessibilityLabel("Capture \(row.name)")
            return popup
        case "last":
            let text = row.lastCaptured.map { Self.relative.localizedString(for: Date(timeIntervalSince1970: Double($0) / 1_000), relativeTo: Date()) } ?? "—"
            let label = NSTextField(labelWithString: text); label.textColor = .secondaryLabelColor
            label.setAccessibilityLabel(row.lastCaptured == nil ? "Not captured recently" : "Last captured \(text)")
            return Self.centered(label)
        default:
            let label = NSTextField(labelWithString: Self.sourceTitle(row.source)); label.textColor = .secondaryLabelColor
            return Self.centered(label)
        }
    }

    /// Plain labels sit at the top of a tall row; center them like the popups beside them.
    private static func centered(_ label: NSTextField) -> NSView {
        let box = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }

    func tableViewSelectionDidChange(_ notification: Notification) { reset.isEnabled = table.selectedRow >= 0 }
    func controlTextDidChange(_ obj: Notification) { reload() }

    @objc private func choiceChanged(_ sender: NSPopUpButton) {
        guard rows.indices.contains(sender.tag) else { return }
        let row = rows[sender.tag]
        let decision: AppConsent = sender.indexOfSelectedItem == 0 ? .allow : .deny
        change(.decide(bundleID: row.bundleID, name: row.name, decision: decision, source: .settings, at: Clock.milliseconds()))
        reload()
    }
    @objc private func resetAction() {
        guard rows.indices.contains(table.selectedRow) else { return }
        let row = rows[table.selectedRow]
        change(.askAgain(bundleID: row.bundleID))
        reload()
    }
    @objc private func forgetAction() { onForget() }

    private static let relative: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.unitsStyle = .short; return f }()
    private static func sourceTitle(_ source: AppDecisionSource) -> String {
        switch source {
        case .prompt: return "Prompt"
        case .settings: return "Settings"
        case .menu: return "Menu"
        case .migration: return "Carried over"
        }
    }
}
