import RunirSources
import SwiftUI

struct InsightsView: View {
    let showOnTimeline: (Date) -> Void
    @Environment(IngestCoordinator.self) private var ingest
    @State private var refresh = Date.now
    @State private var loaded: Request?
    @State private var cards: [Insight]?
    @State private var hidden: Set<Insight.Kind> = []
    private let dismissals = InsightDismissals(defaults: .standard)

    private struct Request: Equatable {
        let revision: Int
        let isHidden: Bool
        let unread: Bool
        let refresh: Date
    }

    private var start: Date { Date(timeIntervalSince1970: Double(Insight.window(now: refresh, calendar: .current).lowerBound) / 1000) }

    private var request: Request {
        Request(revision: ingest.timeline.revision, isHidden: ingest.isHidden,
                unread: ingest.timeline.mayBeIncomplete(start..<refresh) || ingest.timeline.isUnread(start..<refresh), refresh: refresh)
    }

    var body: some View {
        SectionPage(title: "Insights") {
            HStack {
                Text("Experimental").foregroundStyle(Theme.peach)
                Spacer()
                Text(refresh, format: .dateTime.weekday(.wide).month(.wide).day())
            }
            .font(Theme.small)
            .foregroundStyle(Theme.dim)

            if ingest.isHidden {
                PlaceholderNote(text: "Removing activity…")
            } else if request.unread {
                PlaceholderNote(text: ingest.timeline.isUnread(start..<refresh) ? "Reading the last seven days…" : "Some session files from the last seven days couldn’t be read.")
            } else if loaded != request {
                PlaceholderNote(text: "Checking recent activity on this Mac…")
            } else if let cards {
                let visible = cards.filter { !hidden.contains($0.kind) }
                if visible.isEmpty {
                    PlaceholderNote(text: cards.isEmpty
                        ? "No suggestions today. Nothing repeated often enough with a clear match to an installed tool."
                        : "No more suggestions today.")
                }
                ForEach(visible, id: \.kind) { card in
                    InsightCard(card: card, showOnTimeline: showOnTimeline) { permanent in
                        if permanent { dismissals.mute(card.kind) }
                        else { dismissals.dismiss(card.kind, on: refresh, calendar: .current) }
                        hidden.insert(card.kind)
                    }
                }
            } else {
                PlaceholderNote(text: "Couldn’t check recent activity.")
                Button("Try again") { refresh = .now }
            }
        }
        .task(id: request) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refresh = .now }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh = .now }
    }

    private func load() async {
        let asked = request
        guard !asked.isHidden, !asked.unread else { cards = nil; loaded = nil; return }
        let store = ingest.store, now = Date.now, calendar = Calendar.current
        try? await ingest.answers.ask({
            try? await offMain {
                let filter = ActivityFilter(timeMs: Insight.window(now: now, calendar: calendar), kinds: [.ownerTurn, .agentTurn])
                return try Insight.cards(records: store.records(matching: filter), inventory: InstalledTool.inventory(),
                                         now: now, calendar: calendar)
            }
        }) { found in
            guard asked == request else { return }
            cards = found
            hidden = dismissals.hidden(on: now, calendar: calendar)
            loaded = asked
        }
    }
}

struct InsightCard: View {
    let card: Insight
    let showOnTimeline: (Date) -> Void
    let dismiss: (Bool) -> Void
    @State private var drafting = false

    private var claim: String {
        switch card.kind {
        case .commands:
            card.fragment.map { "Your prompts repeated the sequence “\($0)”." } ?? "Your prompts repeated the same command chain."
        case .corrections:
            card.fragment.map { "You suggested “\($0)” after several replies." } ?? "You marked the same edit after several replies."
        case .folders:
            "You repeated requests in another folder within five minutes."
        }
    }

    private var detail: String {
        switch card.kind {
        case .commands: "The same command names appear in the same order. The records don’t show whether the commands ran."
        case .corrections: "Each pair links an agent reply to your next prompt, where you marked the same wording for replacement."
        case .folders: "Each pair starts with identical prompts in two sessions, first in one folder and then the other. Only the first visible turns in the last seven days count."
        }
    }

    private var draft: String {
        switch card.kind {
        case .commands: "Check whether \(card.tool.name) can do these steps together. Show me how before running anything."
        case .corrections: "Check whether \(card.tool.name) can help apply my correction to the next draft before replying."
        case .folders: "Use \(card.tool.name) to confirm the working directory with me before making changes."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Hairline().padding(.bottom, Theme.Space.xs)
            Text(claim).font(Theme.heading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(detail).font(Theme.small)
                    Text("Show on Timeline").font(Theme.small.bold()).foregroundStyle(Theme.ink)
                    ForEach(Array(card.evidence.enumerated()), id: \.offset) { _, event in
                        HStack(spacing: Theme.Space.sm) {
                            Text(event.source.rawValue).foregroundStyle(Theme.dim)
                            if let earlier = event.earlier {
                                moment(earlier)
                                Image(systemName: "arrow.right").foregroundStyle(Theme.dim).accessibilityHidden(true)
                            }
                            moment(event.time)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Space.xs)
            } label: {
                if let first = card.evidence.first {
                    Text("\(card.evidence.count) times since \(first.time.formatted(.dateTime.month().day())) · View evidence")
                        .foregroundStyle(Theme.peach)
                }
            }
            if let latest = card.evidence.last {
                Text("\(Text("Why now").bold().foregroundStyle(Theme.ink))   It happened again today at \(latest.time.formatted(date: .omitted, time: .shortened)).")
            }
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                Text("Installed here · \(card.tool.name)").font(Theme.subheading).foregroundStyle(Theme.ink)
                if !card.tool.description.isEmpty {
                    Text(card.tool.description).lineLimit(2).help(card.tool.description)
                }
            }
            HStack(spacing: Theme.Space.md) {
                Button { drafting.toggle() } label: {
                    Text(drafting ? "Hide request" : "Draft a request")
                        .font(Theme.small.bold()).foregroundStyle(Theme.canvas)
                        .padding(.horizontal, Theme.Space.sm).padding(.vertical, Theme.Space.xs)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                }
                Button("Dismiss") { dismiss(false) }.help("Hide this suggestion for today")
                Button("Never this kind") { dismiss(true) }.help("Hide this kind of suggestion permanently")
            }
            .buttonStyle(.plain)
            if drafting {
                Text(draft).textSelection(.enabled).foregroundStyle(Theme.ink)
                    .padding(Theme.Space.sm).background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            }
        }
        .font(Theme.body)
        .foregroundStyle(Theme.dim)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func moment(_ date: Date) -> some View {
        Button { showOnTimeline(date) } label: {
            Text(date, format: .dateTime.month().day().hour().minute().second())
                .monospacedDigit().foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain)
        .help("Show on Timeline")
    }
}
