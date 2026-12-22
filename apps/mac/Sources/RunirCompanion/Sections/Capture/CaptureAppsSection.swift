import AppKit
import MinniCore
import SwiftUI

/// Column widths shared by the header and every row so they line up.
private enum Column {
    static let choice: CGFloat = 150
    static let last: CGFloat = 130
    static let setBy: CGFloat = 110
    static let action: CGFloat = 84
    /// The least width an app's name and bundle identifier get beside the controls in a one-line row.
    static let name: CGFloat = 220
    /// As high as a choice menu.
    static let wideRowHeight: CGFloat = 34
    /// The width a one-line row needs: the name, the four columns and the gaps between them.
    static let wideRow: CGFloat = name + choice + last + setBy + action + 4 * Theme.Space.sm
}

private struct NarrowRowsKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True when the Apps section is too narrow for one-line rows. Measured once for the section,
    /// not per row, so every row and the header agree.
    fileprivate var narrowRows: Bool {
        get { self[NarrowRowsKey.self] }
        set { self[NarrowRowsKey.self] = newValue }
    }
}

/// Waiting apps, decided apps and always-blocked apps.
struct CaptureAppsSection: View {
    let model: CaptureModel
    let showForget: () -> Void
    let jumpToRules: () -> Void
    @State private var narrow = false

    var body: some View {
        @Bindable var model = model
        let snapshot = model.snapshot

        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
                SectionHeading("Apps")
                Spacer(minLength: Theme.Space.md)
                LinkButton(title: "Other rules ↓", action: jumpToRules)
                TextField("Search apps or bundle IDs", text: $model.search)
                    .textFieldStyle(.plain)
                    .font(Theme.small)
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 12)
                    .frame(width: 250, height: 36)
                    .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
                    .accessibilityLabel("Search apps")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Rúnir asks the first time an app is in front. Capture waits for Allow.")
                    .font(Theme.small)
                    .foregroundStyle(Theme.dim)
                HStack(spacing: 6) {
                    Text("Don’t allow stops new capture. Activity already stored stays until you forget it: you are offered that when you choose Don’t allow, or use Forget.")
                        .font(Theme.small)
                        .foregroundStyle(Theme.ink)
                    LinkButton(title: "Forget…", action: showForget)
                        .disabled(model.isViewOnly)
                }
                ForgetResultNote(model: model, control: .sheet)
            }

            if !snapshot.perAppChoicesStarted {
                PlainNote("Per-app choices start the next time the capture agent launches. Until then only the fixed rules and site rules apply.")
            } else if let lists = model.appLists {
                // While view-only, no choice can be made: the groups stay readable but inert.
                Group {
                    WaitingGroup(model: model, apps: lists.waiting, storeProblem: snapshot.storeProblem)
                    DecidedTable(model: model, lists: lists)
                }
                .disabled(model.isViewOnly)
            }
            if let lists = model.appLists { AlwaysBlockedGroup(names: lists.alwaysBlocked) }
        }
        .task(id: model.appListRequest) { await model.makeAppLists() }
        .environment(\.narrowRows, narrow)
        .onGeometryChange(for: Bool.self, of: { $0.size.width < Column.wideRow }) { narrow = $0 }
    }
}

// MARK: Waiting

private struct WaitingGroup: View {
    let model: CaptureModel
    let apps: [SeenApp]
    let storeProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Waiting for your choice")
                    .font(Theme.subheading)
                    .foregroundStyle(Theme.peach)
                Text("· Capture is paused for these until you choose")
                    .font(Theme.small)
                    .foregroundStyle(Theme.dim)
            }
            .padding(.bottom, Theme.Space.sm)
            Hairline()
            if apps.isEmpty {
                Text(emptyText)
                    .font(Theme.small)
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(.vertical, Theme.Space.sm)
            }
            ForEach(apps, id: \.bundleID) { app in
                AppRow(bundleID: app.bundleID, name: app.name, choice: nil,
                       pending: model.pendingChange(for: .app(app.bundleID.lowercased())),
                       last: model.snapshot.lastCaptured[app.bundleID.lowercased()],
                       setBy: "Pending", action: nil) { consent in
                    model.choose(consent, bundleID: app.bundleID, name: app.name)
                }
                Hairline()
            }
        }
    }

    /// The agent keeps no list of apps it has asked about but never captured, so this group can
    /// only know apps that have stored activity and no choice.
    private var emptyText: String {
        if let storeProblem { return storeProblem }
        return "No app with stored activity is waiting. Rúnir doesn’t keep a list of apps it has asked about but never captured. An app you reset with Ask again stays here, for as long as Rúnir is open, until you choose."
    }
}

// MARK: Decided apps

private struct DecidedTable: View {
    @Environment(\.narrowRows) private var narrow
    let model: CaptureModel
    let lists: CaptureAppLists

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The columns only line up with this header when the window is wide enough for the
            // one-line rows; narrower, each row stacks its details and the header goes away.
            if !narrow {
                HStack(spacing: Theme.Space.sm) {
                    Text("App").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Capture").frame(width: Column.choice, alignment: .leading)
                    Text("Last captured").frame(width: Column.last, alignment: .leading)
                    Text("Set by").frame(width: Column.setBy, alignment: .leading)
                    Color.clear.frame(width: Column.action, height: 1)
                }
                .font(Theme.small)
                .foregroundStyle(Theme.dim)
                .padding(.bottom, Theme.Space.sm)
                .accessibilityHidden(true)
            }
            Hairline()
            if lists.decided.isEmpty {
                Text(emptyText)
                    .font(Theme.small)
                    .foregroundStyle(Theme.dim)
                    .padding(.vertical, Theme.Space.md)
            }
            FirstRows(rows: lists.decided, id: lists.search) { rows in
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows, id: \.bundleID) { row in
                        AppRow(bundleID: row.bundleID, name: row.name, choice: row.decision,
                               pending: model.pendingChange(for: .app(row.bundleID.lowercased())),
                               last: row.lastCaptured, setBy: Self.sourceTitle(row.source),
                               action: ("Ask again", { model.askAgain(bundleID: row.bundleID, name: row.name) })) { consent in
                            model.choose(consent, bundleID: row.bundleID, name: row.name)
                        }
                        // One view to a row: the lazy stack places each by itself.
                        .padding(.bottom, 1)
                        .overlay(alignment: .bottom) { Hairline() }
                    }
                }
            }
        }
    }

    private var emptyText: String {
        if !lists.search.isEmpty { return "No apps match “\(lists.search)”." }
        return !lists.waiting.isEmpty ? "No app has a saved choice yet." : "No app choices yet. Rúnir asks the first time an app is in front."
    }

    static func sourceTitle(_ source: AppDecisionSource) -> String {
        switch source {
        case .prompt: "Prompt"
        case .settings: "Settings"
        case .menu: "Menu"
        case .migration: "Carried over"
        }
    }
}

// MARK: Row

/// What is only looked at in a row is drawn together (`drawingGroup`). Each text and shape by itself is a view of
/// AppKit, and a jump down the list takes away and adds a screenful of rows, with an assistive app at work three.
private struct AppRow: View {
    @Environment(\.narrowRows) private var narrow
    let bundleID: String
    let name: String
    /// nil while the app is waiting for a choice.
    let choice: AppConsent?
    /// A change for this app that the file does not hold yet.
    let pending: PendingChange?
    let last: Int64?
    let setBy: String
    let action: (title: String, run: () -> Void)?
    let choose: (AppConsent) -> Void

    private var displayName: String { name.isEmpty ? bundleID : name }

    var body: some View {
        // One line when the section is wide enough for a readable name; otherwise the details stack
        // under it, so two apps whose names start alike are never reduced to the same few letters.
        Group {
            if narrow {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    identity(lines: 2)
                    HStack(spacing: Theme.Space.sm) {
                        controls
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: Theme.Space.sm) {
                    identity(lines: 1).frame(maxWidth: .infinity, alignment: .leading)
                    controls
                }
                // Always one line, so the list need not measure a row to place it.
                .frame(height: Column.wideRowHeight)
            }
        }
        .padding(.vertical, 10)
    }

    private func identity(lines: Int) -> some View {
        HStack(spacing: Theme.Space.sm) {
            AppIcon(bundleID: bundleID)
            VStack(alignment: .leading, spacing: 1) {
                Text(displayName)
                    .font(Theme.small.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(lines)
                Text(bundleID)
                    .font(Theme.caption)
                    .foregroundStyle(Theme.dim)
                    .lineLimit(lines)
                    .truncationMode(.middle)
            }
        }
        .drawingGroup()
        .help("\(displayName) · \(bundleID)")
        // The same words `.combine` would find, which for a screenful of rows costs as much as all the rest of them.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(displayName), \(bundleID)")
        .accessibilityAddTraits(.isStaticText)
    }

    @ViewBuilder private var controls: some View {
        ChoiceMenu(choice: choice, appName: displayName, other: action, choose: choose)
            .frame(width: Column.choice, alignment: .leading)
        if let pending { facts.help(pending.message) } else { facts }
        Group {
            if let action {
                RowLink(title: action.title, label: "\(action.title): \(displayName)", action: action.run)
            } else {
                Color.clear
            }
        }
        .frame(width: Column.action, alignment: .trailing)
    }

    private var facts: some View {
        let lastCaptured = Self.lastText(last)
        return HStack(spacing: Theme.Space.sm) {
            Text(lastCaptured)
                .font(Theme.small)
                .foregroundStyle(Theme.ink)
                .frame(width: Column.last, alignment: .leading)
                .accessibilityLabel("Last captured: \(lastCaptured)")
            // Never looks saved: until the file holds the new value the row says so, and the menu still shows the old one.
            Text(pending == nil ? setBy : "Not saved")
                .font(Theme.small.weight(pending == nil ? .regular : .semibold))
                .foregroundStyle(pending == nil ? Theme.ink : Theme.peach)
                .frame(width: Column.setBy, alignment: .leading)
                .accessibilityLabel(pending?.message ?? "Set by: \(setBy)")
        }
        .drawingGroup()
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    static func lastText(_ millis: Int64?) -> String {
        guard let millis else { return "None stored" }
        return relative.localizedString(for: Date(timeIntervalSince1970: Double(millis) / 1_000), relativeTo: Date())
    }
}

/// A link for the mouse and for VoiceOver, which is told it is a button. The keyboard finds it in the row's menu: a
/// second stop for it in every row costs more than all the texts of the row.
private struct RowLink: View {
    let title: String
    let label: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Text(title)
            .font(Theme.small)
            .foregroundStyle(Theme.accent)
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
            .onTapGesture { if isEnabled { action() } }
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityRemoveTraits(.isStaticText)
            .accessibilityAction { if isEnabled { action() } }
    }
}

private struct ChoiceMenu: View {
    let choice: AppConsent?
    let appName: String
    /// What else can be done with the app's choice.
    let other: (title: String, run: () -> Void)?
    let choose: (AppConsent) -> Void

    var body: some View {
        // The look is drawn here so its colours come from the theme; a menu laid over it takes the click.
        HStack {
            Text(title).font(Theme.small).foregroundStyle(color)
            Spacer(minLength: 4)
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.dim)
        }
        .padding(.horizontal, 12)
        .frame(width: 150, height: 34)
        .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
        .drawingGroup()
        // The menu says all of it.
        .accessibilityHidden(true)
        .overlay {
            Menu {
                Picker("Capture", selection: Binding<AppConsent?>(get: { choice }, set: { if let value = $0 { choose(value) } })) {
                    Text("Allow").tag(Optional(AppConsent.allow))
                    Text("Don’t allow").tag(Optional(AppConsent.deny))
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if let other { Divider(); Button(other.title, action: other.run) }
            } label: {
                Color.clear.frame(width: 150, height: 34).contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel("Capture \(appName)")
            .accessibilityValue(title)
            .listFocusRing()
        }
    }

    private var title: String {
        switch choice {
        case .allow: "Allow"
        case .deny: "Don’t allow"
        case nil: "Choose…"
        }
    }

    private var color: Color {
        switch choice {
        case .allow: Theme.accent
        case .deny, nil: Theme.peach
        }
    }
}

struct AppIcon: View {
    let bundleID: String
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Theme.control)
            if let image {
                Image(decorative: image, scale: 2).resizable().interpolation(.high).padding(4)
            } else {
                Image(systemName: "app.dashed").foregroundStyle(Theme.dim)
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
        .task(id: bundleID) {
            image = await AppIcons.shared.image(for: bundleID)
        }
    }
}

/// The icons of installed apps, looked up and drawn once each, off the main thread: finding an app waits for another
/// process of macOS.
final class AppIcons: @unchecked Sendable {
    static let shared = AppIcons()
    private let lock = NSLock()
    private var known: [String: CGImage?] = [:]
    /// One at a time: a fast scroll asks for dozens at once, and each would hold a thread while it waits.
    private let queue = DispatchQueue(label: "app icons", qos: .userInitiated)

    /// Nil when no such app is installed.
    func image(for bundleID: String) async -> CGImage? {
        if let found = lock.withLock({ known[bundleID] }) { return found }
        return await withCheckedContinuation { answer in
            queue.async {
                if let found = self.lock.withLock({ self.known[bundleID] }) { answer.resume(returning: found); return }
                let found = Self.draw(bundleID)
                self.lock.withLock { self.known[bundleID] = .some(found) }
                answer.resume(returning: found)
            }
        }
    }

    /// At twice the size of the row's icon, for a Retina screen.
    private static let side = 64

    private static func draw(_ bundleID: String) -> CGImage? {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var place = CGRect(x: 0, y: 0, width: side, height: side)
        guard let image = icon.cgImage(forProposedRect: &place, context: NSGraphicsContext(cgContext: context, flipped: false), hints: nil) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()
    }
}

// MARK: Always blocked

private struct AlwaysBlockedGroup: View {
    let names: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill").font(.system(size: 12)).foregroundStyle(Theme.dim)
                Text("Always blocked").font(Theme.subheading).foregroundStyle(Theme.ink)
            }
            Text(names.joined(separator: " · "))
                .font(Theme.small)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, Theme.Space.sm)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Always blocked, no choice can allow these: \(names.joined(separator: ", "))")
    }
}
