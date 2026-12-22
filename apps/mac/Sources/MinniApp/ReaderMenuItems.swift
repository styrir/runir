import AppKit

extension ReaderSwitchPresentation {
    /// The rows for the capture agent's menu: the switch, the line under it, and the button when there is one.
    @MainActor func menuItems(target: AnyObject, toggle: Selector, button action: Selector) -> [NSMenuItem] {
        let row = NSMenuItem(title: Self.title, action: toggle, keyEquivalent: "")
        row.target = target
        row.state = checked ? .on : .off
        row.isEnabled = enabled
        let note = NSMenuItem(title: line, action: nil, keyEquivalent: "")
        note.isEnabled = false
        var items = [row, note]
        if let button {
            let item = NSMenuItem(title: button == .repair ? "Repair" : "Open Login Items…", action: action, keyEquivalent: "")
            item.target = target
            item.tag = button == .repair ? 0 : 1
            items.append(item)
        }
        return items
    }
}
