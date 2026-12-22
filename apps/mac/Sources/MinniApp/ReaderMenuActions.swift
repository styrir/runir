import AppKit
import MinniCore

extension MinniApplication {
    @objc func toggleReader() { readerSwitch.toggle() }
    @objc func readerButton(_ sender: NSMenuItem) { readerSwitch.press(sender.tag == 0 ? .repair : .openLoginItems) }

    /// Connects the switch to the stored line and to the open menu, then runs the launch check.
    func connectReaderSwitch() {
        readerSwitch.remember = { [weak self] line in
            guard let self else { return }
            ReaderSwitchRecord(line: line, checkedAt: Date()).store(in: self.defaults)
        }
        readerSwitch.onChange = { [weak self] in self?.refreshReaderRows() }
        readerSwitch.start()
    }

    /// Adds the switch's rows to a menu that is being built.
    func addReaderRows(to menu: NSMenu) {
        readerMenu = menu
        readerRows = readerSwitch.presentation.menuItems(target: self, toggle: #selector(toggleReader), button: #selector(readerButton(_:)))
        for row in readerRows { menu.addItem(row) }
    }

    /// Replaces the rows in the menu they are in, as the switch's answer changes. A menu that is being rebuilt is left alone.
    func refreshReaderRows() {
        guard let menu = readerMenu, let first = readerRows.first else { return }
        let at = menu.index(of: first)
        guard at >= 0 else { return }
        for row in readerRows where menu.index(of: row) >= 0 { menu.removeItem(row) }
        readerRows = readerSwitch.presentation.menuItems(target: self, toggle: #selector(toggleReader), button: #selector(readerButton(_:)))
        for (offset, row) in readerRows.enumerated() { menu.insertItem(row, at: at + offset) }
    }
}
