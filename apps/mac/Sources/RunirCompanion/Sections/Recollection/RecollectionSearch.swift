import RunirSources
import SwiftUI

/// The field, the filters and what was found. The same in the section and in the quick panel.
struct RecollectionSearch: View {
    @Bindable var model: RecollectionModel
    /// The panel has less room, so it does without the padding.
    var isCompact = false
    let open: (String) -> Void
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            field
            RecollectionFilterBar(model: model)
            if let note = model.ingest.timeline.sessions?.note { PlainNote(note) }
            if isCompact {
                ScrollView { outcome.padding(.trailing, Theme.Space.xs) }
            } else {
                outcome
            }
        }
        .onAppear { isTyping = true }
    }

    private var field: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(Theme.accent)
            TextField("What do you remember?", text: $model.words)
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(Theme.ink)
                .focused($isTyping)
                .onSubmit { if let id = model.selected ?? matches.first?.id { open(id) } }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .accessibilityLabel("Search recorded activity")
            if model.isSearching { ProgressView().controlSize(.small) }
            if !model.words.isEmpty {
                Button { tourPressed("Clear the search"); model.words = ""; isTyping = true } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.dim) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear the search")
                    .tourMark("Clear the search")
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .frame(height: 54)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel).stroke(isTyping ? Theme.accent : Theme.controlBorder))
    }

    private var matches: [RecollectionMatch] {
        if case .found(let results) = model.outcome { results.matches } else { [] }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !matches.isEmpty else { return .ignored }
        let current = matches.firstIndex { $0.id == model.selected }
        let next = current.map { $0 + step } ?? (step > 0 ? 0 : -1)
        model.selected = matches.indices.contains(next) ? matches[next].id : (next < 0 ? nil : model.selected)
        return .handled
    }

    @ViewBuilder private var outcome: some View {
        switch model.outcome {
        case .nothingAsked:
            PlainNote(model.scope + " All the words have to be there; capitals and accents don’t matter.")
        case .unsearchable:
            PlainNote("Symbols and emoji on their own can’t be searched. Add a word or a number.")
        case .removing:
            PlainNote("Removing what you asked to forget…")
        case .outdated:
            PlainNote("Searching again…")
        case .failed(let reason):
            PlainNote(reason)
        case .missed(nil):
            PlainNote("Nothing found. Looking at what could be missing…")
        case .missed(let miss?):
            RecollectionMissView(miss: miss) { model.filters = RecollectionFilters() }
        case .found(let results):
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(results.hasMore ? "The first \(results.matches.count) results · Closest match first, then newest"
                     : "\(results.matches.count) \(results.matches.count == 1 ? "result" : "results") · Closest match first, then newest")
                    .font(Theme.small).foregroundStyle(Theme.dim)
                    .padding(.vertical, Theme.Space.xs)
                ForEach(model.notes, id: \.self) { note in
                    Text(note).font(Theme.caption).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true).padding(.bottom, Theme.Space.xs)
                }
                ForEach(results.matches) { match in
                    VStack(alignment: .leading, spacing: 0) {
                        Hairline()
                        RecollectionRow(match: match, isSelected: match.id == model.selected) { open(match.id) }
                    }
                }
                Hairline()
                if results.hasMore {
                    LinkButton(title: "Show more") { model.showMore() }.padding(.vertical, Theme.Space.sm)
                }
            }
        }
    }
}

/// One result.
private struct RecollectionRow: View {
    let match: RecollectionMatch
    let isSelected: Bool
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: Theme.Space.sm) {
                Image(systemName: match.item.symbol).font(.system(size: 14)).foregroundStyle(Theme.dim).frame(width: 20).padding(.top, 2)
                VStack(alignment: .leading, spacing: 5) {
                    Text(match.item.headline.attributed).font(Theme.subheading).foregroundStyle(Theme.ink).lineLimit(1)
                    Text(match.item.origin).font(Theme.caption).foregroundStyle(Theme.dim).lineLimit(1)
                    if let address = match.item.address, !address.matched.isEmpty {
                        Text(address.attributed).font(Theme.mono).foregroundStyle(Theme.dim).lineLimit(1).truncationMode(.middle)
                    }
                    if !match.item.text.runs.isEmpty {
                        Text(match.item.text.oneLine.attributed).font(Theme.small).foregroundStyle(Theme.navText).lineLimit(3)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: Theme.Space.sm)
                VStack(alignment: .trailing, spacing: 5) {
                    Text(RecollectionClock().moment(match.item.start)).font(Theme.caption).foregroundStyle(Theme.dim).monospacedDigit()
                    Text(match.why).font(Theme.caption).foregroundStyle(Theme.peach)
                }
                .fixedSize()
            }
            .padding(.vertical, Theme.Space.sm)
            .padding(.horizontal, Theme.Space.xs)
            .background(isSelected ? Theme.selection : isHovered ? Theme.surface : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Opens the moment")
        .listFocusRing()
    }
}

/// Time, source, project and kind.
private struct RecollectionFilterBar: View {
    @Bindable var model: RecollectionModel
    @State private var isChoosingDays = false
    @State private var first = Date.now
    @State private var last = Date.now

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            chip("Time", model.filters.time == .any ? nil : timeTitle(model.filters.time)) {
                ForEach([RecollectionFilters.Time.any, .today, .yesterday, .last7Days, .last30Days], id: \.self) { time in
                    Button(timeTitle(time)) { model.filters.time = time }
                }
                Divider()
                Button("Choose days…") { isChoosingDays = true }
            }
            .popover(isPresented: $isChoosingDays, arrowEdge: .bottom) { days }
            chip("Source", model.filters.source?.title) {
                Button("Any source") { model.filters.source = nil }
                ForEach(model.sources, id: \.self) { source in Button(source.title) { model.filters.source = source } }
            }
            chip("Project", projectTitle) {
                Button("Any project") { model.filters.project = nil }
                ForEach(model.projects, id: \.id) { project in Button(project.name) { model.filters.project = .project(project.id) } }
                Divider()
                Button("Without a project") { model.filters.project = .unattributed }
            }
            chip("Kind", model.filters.kind?.title) {
                Button("Any kind") { model.filters.kind = nil }
                ForEach(ActivityKind.searchable, id: \.self) { kind in Button(kind.title) { model.filters.kind = kind } }
            }
            if model.filters != RecollectionFilters() {
                LinkButton(title: "Clear filters") { model.filters = RecollectionFilters() }.padding(.leading, Theme.Space.xxs)
            }
        }
    }

    private var projectTitle: String? {
        switch model.filters.project {
        case .project(let id): model.projects.first { $0.id == id }?.name ?? "One project"
        case .unattributed: "Without a project"
        case nil: nil
        }
    }

    private func timeTitle(_ time: RecollectionFilters.Time) -> String {
        switch time {
        case .any: "Any time"
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .last7Days: "Last 7 days"
        case .last30Days: "Last 30 days"
        case .days: time.range().map(RecollectionClock().days) ?? ""
        }
    }

    private func chip(_ name: String, _ value: String?, @ViewBuilder options: () -> some View) -> some View {
        Menu(content: options) {
            HStack(spacing: 5) {
                Text(value ?? name)
                Image(systemName: "chevron.down").font(.system(size: 9))
            }
            .font(Theme.small)
            .foregroundStyle(value == nil ? Theme.navText : Theme.accent)
            .padding(.horizontal, Theme.Space.sm)
            .padding(.vertical, 5)
            .background(value == nil ? Theme.control : Theme.selection, in: Capsule())
            .overlay(Capsule().stroke(Theme.controlBorder))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(name)
        .accessibilityValue(value ?? "Any")
    }

    private var days: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            DatePicker("From", selection: $first, in: ...Date.now, displayedComponents: .date)
            DatePicker("To", selection: $last, in: ...Date.now, displayedComponents: .date)
            Button("Search these days") {
                model.filters.time = .days(first, last)
                isChoosingDays = false
            }
            .keyboardShortcut(.defaultAction)
        }
        .font(Theme.small)
        .padding(Theme.Space.md)
    }
}

/// What is said when nothing was found.
private struct RecollectionMissView: View {
    let miss: RecollectionMiss
    let clearFilters: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                SectionHeading("I can’t find that.")
                Text(miss.searched + " Not finding it here doesn’t mean it didn’t happen.").font(Theme.body).foregroundStyle(Theme.navText)
                if miss.foundOutsideFilters {
                    HStack(spacing: Theme.Space.xs) {
                        Text("There are results outside these filters.").font(Theme.body).foregroundStyle(Theme.ink)
                        LinkButton(title: "Search everything", action: clearFilters)
                    }
                }
            }
            list("What wasn’t searched", miss.limits)
            if !miss.rules.isEmpty {
                // As they are now: what a rule kept out, or used to, is not recorded anywhere.
                list("Capture rules, as they are now, that could have kept it out", miss.rules)
            }
            if let note = miss.gapNote {
                list("Gaps", [note])
            } else {
                list("When the screen could not be captured", miss.captureGaps)
                list("When no agent session was recorded", miss.quietTimes)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(.top, Theme.Space.sm)
    }

    @ViewBuilder private func list(_ title: String, _ lines: [String]) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(Theme.subheading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                ForEach(lines, id: \.self) { Text($0).font(Theme.small).foregroundStyle(Theme.dim) }
            }
        }
    }
}

// MARK: Shown in the results and in the moment

extension RecollectionItem {
    /// The window's title, or who said it.
    var headline: MarkedText {
        title ?? MarkedText(plain: kind == .ownerTurn ? "Prompt to \(source.title)" : kind == .agentTurn ? "Reply from \(source.title)" : kind.title)
    }

    /// The app or source, the site and the project. What names T3 Code says that before the source. An unproven project
    /// says so.
    var origin: String {
        let host = address.flatMap { URL(string: $0.plain)?.host() }
        let whose = projectName.map { (project?.confidence ?? 0) < 1 ? "\($0) (uncertain project)" : $0 }
        let through = shownAs == source ? nil : shownAs.title
        return [host, through, appName ?? source.title, whose ?? "No project"].compactMap(\.self).joined(separator: " · ")
    }

    var symbol: String {
        switch kind {
        case .ownerTurn: "person"
        case .agentTurn: "text.bubble"
        case .clipboard: "doc.on.clipboard"
        default: address == nil ? "macwindow" : "globe"
        }
    }
}

extension MarkedText {
    var attributed: AttributedString {
        runs.reduce(into: AttributedString()) { result, run in
            var part = AttributedString(run.text)
            if run.isMatch {
                part.foregroundColor = Theme.peach
                part.backgroundColor = Theme.peach.opacity(0.2)
            }
            result += part
        }
    }
}
