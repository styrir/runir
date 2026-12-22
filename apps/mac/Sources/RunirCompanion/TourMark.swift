import SwiftUI

// What `scripts/check-interface-holds.sh` presses says where it is and that it was pressed, so that its tour finds it
// without Accessibility and does not take a click that went beside it for one that worked. In an app that is given to its
// owner none of this does anything: see `HOLD_CHECK` in `Package.swift`.

/// Called by the action of a control that a tour presses.
@MainActor func tourPressed(_ name: String) {
    #if HOLD_CHECK
    TourMark.presses[name, default: 0] += 1
    #endif
}

extension View {
    /// Marks such a control. `state` is something that pressing it changes, if the control is still there afterwards. It
    /// is worked out for a tour only.
    @ViewBuilder func tourMark(_ name: String, state: @autoclosure () -> String = "") -> some View {
        #if HOLD_CHECK
        if TourMark.isOn { background(TourMark(name: name, state: state())) } else { self }
        #else
        self
        #endif
    }

    /// Marks one of several choices.
    func tourMark(_ name: String, isSelected: Bool) -> some View { tourMark(name, state: isSelected ? tourSelected : "") }
}

private let tourSelected = "selected"

#if HOLD_CHECK
/// A view of AppKit's behind the control, as large as it is. It draws nothing, takes no clicks and says nothing to
/// Accessibility.
struct TourMark: NSViewRepresentable {
    /// Set before there is a window, and only in a test run.
    @MainActor static var isOn = false
    /// How often the action of each control ran.
    @MainActor static var presses: [String: Int] = [:]
    var name: String
    var state: String

    final class Mark: NSView {
        var name = "", state = ""
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Mark { Mark() }
    func updateNSView(_ view: Mark, context: Context) { (view.name, view.state) = (name, state) }

    /// The marks of this name that are in the window.
    @MainActor static func find(_ name: String, in window: NSWindow?) -> Mark? {
        func look(_ view: NSView) -> Mark? {
            if let mark = view as? Mark, mark.name == name { return mark }
            for inner in view.subviews { if let found = look(inner) { return found } }
            return nil
        }
        return window?.contentView.flatMap(look)
    }

    /// Whether a press did what it was for: the control's own action ran, and since then the control is the selected
    /// one, says something else or is gone.
    @MainActor static func tookEffect(_ name: String, ranBefore: Int, stateBefore: String, now: String?) -> Bool {
        presses[name, default: 0] > ranBefore && (now == nil || now == tourSelected || now != stateBefore)
    }
}
#endif
