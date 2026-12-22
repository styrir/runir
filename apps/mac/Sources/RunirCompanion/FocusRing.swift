import SwiftUI

extension View {
    /// For a control in a list that can be long: a ring from the theme while it has the keyboard, in place of the
    /// system's. For that one SwiftUI makes a view of AppKit for each control and never takes it away again, so a list
    /// becomes slower with every row that has once been on screen.
    func listFocusRing(_ radius: CGFloat = Theme.Radius.control) -> some View { modifier(ListFocusRing(radius: radius)) }
}

private struct ListFocusRing: ViewModifier {
    let radius: CGFloat
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .focusEffectDisabled()
            .overlay { if isFocused { RoundedRectangle(cornerRadius: radius).stroke(Theme.accent, lineWidth: 1.5) } }
    }
}
