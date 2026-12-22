import SwiftUI

/// A row of choices where one is selected, drawn from the theme: the selected choice has the selection
/// tint and the accent, the others sit on the surface colour, and the whole row has the control border.
/// Used instead of the system's segmented control, whose colours come from the system accent and
/// grey rather than from the theme.
struct Segments<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    var minWidth: CGFloat = 0
    @FocusState private var focused: Value?
    @State private var keyboard = KeyboardUse()

    init(_ label: String, selection: Binding<Value>, options: [(Value, String)], minWidth: CGFloat = 0) {
        self.label = label
        _selection = selection
        self.options = options.map { (value: $0.0, title: $0.1) }
        self.minWidth = minWidth
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let selected = selection == option.value
                Button { tourPressed(option.title); selection = option.value } label: {
                    Text(option.title)
                        .font(Theme.small.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Theme.accent : Theme.navText)
                        .padding(.horizontal, Theme.Space.sm)
                        .padding(.vertical, 6)
                        .frame(minWidth: minWidth)
                        .background(selected ? Theme.selection : Color.clear,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.control - 2))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable()
                .focused($focused, equals: option.value)
                .focusEffectDisabled()
                // The ring says "the keyboard is here", so it waits for a key, as in the sidebar.
                .overlay {
                    if focused == option.value && keyboard.used {
                        RoundedRectangle(cornerRadius: Theme.Radius.control - 2).stroke(Theme.accent, lineWidth: 1.5)
                    }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .tourMark(option.title, isSelected: selected)
            }
        }
        .padding(2)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
        .fixedSize()
        .onAppear { keyboard.start() }
        .onDisappear { keyboard.stop() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}
