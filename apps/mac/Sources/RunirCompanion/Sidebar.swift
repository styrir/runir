import AppKit
import SwiftUI

/// Whether the keyboard has been used since launch. A focus ring means "the keyboard is here", so
/// it stays hidden until a key is pressed: at launch the first row holds focus without anyone having
/// asked for it, and a ring there would read as a selection.
@MainActor @Observable
final class KeyboardUse {
    private(set) var used = false
    @ObservationIgnored private var monitor: Any?

    /// Called for every key press seen by the app.
    func noteKeyDown() { used = true }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.noteKeyDown() }
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// Flat navigation rail. Rows are focusable: Tab enters the list, the up and
/// down arrows move the selection, and ⌘1…⌘6 (see the Go menu) jump directly.
struct Sidebar: View {
    @Binding var selection: AppSection
    @FocusState private var focused: AppSection?
    @State private var keyboard = KeyboardUse()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(AppSection.groups.enumerated()), id: \.offset) { index, group in
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(group) { section in row(section) }
                }
                .padding(.top, index == 0 ? 0 : 19)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, Theme.Space.lg)
        .frame(width: Theme.Metric.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Theme.sidebar)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1) }
        .focusSection()
        .onAppear { keyboard.start() }
        .onDisappear { keyboard.stop() }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.downArrow) { move(1) }
        .onChange(of: selection) { _, new in
            // Keep the focus ring on the selected row when ⌘1…⌘6 changes it.
            if focused != nil { focused = new }
        }
    }

    private func row(_ section: AppSection) -> some View {
        let isSelected = section == selection
        return Button {
            selection = section
        } label: {
            HStack(spacing: 11) {
                Image(systemName: section.symbol)
                    .font(.system(size: 15))
                    .frame(width: 18)
                Text(section.title).font(Theme.nav)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? Theme.accent : Theme.navText)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(isSelected ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: Theme.Radius.nav))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.nav))
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($focused, equals: section)
        .focusEffectDisabled()
        .overlay {
            if focused == section && keyboard.used {
                RoundedRectangle(cornerRadius: Theme.Radius.nav).stroke(Theme.accent, lineWidth: 1.5)
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard let current = focused ?? Optional(selection),
              let index = AppSection.allCases.firstIndex(of: current) else { return .ignored }
        let next = AppSection.allCases[(index + step + AppSection.allCases.count) % AppSection.allCases.count]
        selection = next
        focused = next
        return .handled
    }
}
