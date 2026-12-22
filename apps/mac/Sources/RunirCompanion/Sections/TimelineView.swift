import SwiftUI
import RunirSources

struct TimelineView: View {
    let provider: StoreTimeline
    /// A moment another section asks for. Taken once, when its day is drawn.
    @Binding var landing: Date?
    @State private var loadedRange: Range<Date>?
    @State private var loadedRevision = 0
    @State private var correcting: TimelineRow?
    @State private var topRow: TimelineRow.ID?
    @State private var date = Calendar.current.startOfDay(for: .now)
    @State private var week = false
    @State private var lanes = false
    @State private var measure = TimelineMeasure.owner
    @State private var list = false
    @State private var data = TimelineData()
    @State private var charts: [TimelineGeometry] = []
    @State private var words = TimelineWords()
    @State private var message: String? = "Reading activity…"
    @State private var pinned: String?
    @State private var hovered: String?
    @State private var cursor: Date?
    @State private var target: TimelineRow.ID?
    @FocusState private var focus: String?

    private struct Request: Equatable {
        let range: Range<Date>
        let revision: Int
    }

    private var range: Range<Date> {
        let calendar = Calendar.current
        return calendar.date(byAdding: .day, value: week ? -6 : 0, to: date)!..<calendar.date(byAdding: .day, value: 1, to: date)!
    }

    private var isolated: String? { hovered ?? focus ?? pinned }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    header
                    if let message {
                        Text(message).font(Theme.body).padding(.vertical, Theme.Space.xl)
                    } else {
                        if provider.sessions?.isKnown == false {
                            Text("Not read yet").font(Theme.small)
                        } else if provider.isUnread(range) {
                            Text(week ? "Some days are not read yet." : Calendar.current.isDateInToday(date) ? "Reading today…" : "Reading this day…").font(Theme.small)
                        } else if !provider.mayBeIncomplete(range) {
                            Text(data.summary).font(Theme.small).lineSpacing(Theme.Space.xxs).textSelection(.enabled)
                        }
                        if let note = provider.sessions?.unreadableNote {
                            Text(provider.mayBeIncomplete(range) ? note + " Totals may be incomplete." : note).font(Theme.small)
                        }
                        if data.days.contains(where: { $0.unloaded != nil }) {
                            Text("Totals cover loaded time only, not the time marked “Not loaded”.").font(Theme.caption)
                        }
                        controls
                        if list {
                            table
                                .scrollTargetLayout()
                                .onAppear {
                                    if let target { scroll.scrollTo(target, anchor: .center) }
                                }
                        } else {
                            chart
                                .accessibilityRepresentation { spoken }
                            if week { TimelineCursor(time: $cursor, content: readout) }
                            key
                            if !data.projects.isEmpty { legend }
                            if !week { TimelineCursor(time: $cursor, content: readout) }
                        }
                    }
                }
                .frame(maxWidth: Theme.Metric.pageMaxWidth, alignment: .leading)
                .padding(.horizontal, Theme.Space.page)
                .padding(.vertical, Theme.Space.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition(id: $topRow)
        }
        .font(Theme.small)
        .foregroundStyle(Theme.dim)
        .onChange(of: landing, initial: true) { _, moment in
            guard let moment else { return }
            date = Calendar.current.startOfDay(for: moment)
            week = false
            list = false
            land()
        }
        .task(id: Request(range: range, revision: provider.revision)) { await load() }
        .sheet(item: $correcting) { row in
            if let stretch = row.stretch { TimelineCorrection(provider: provider, stretch: stretch) }
        }
        .onChange(of: provider.lastRemoval) { correcting = nil }
        .onDisappear { giveBackOffMain((data, words)) }
        .onChange(of: measure) { redraw() }
        .onChange(of: lanes) { redraw() }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.upArrow) { moveDay(-1) }
        .onKeyPress(.downArrow) { moveDay(1) }
        .onKeyPress(.escape) {
            pinned = nil
            hovered = nil
            cursor = nil
            focus = nil
            list = false
            return .handled
        }
    }

    private var header: some View {
        HStack(spacing: Theme.Space.sm) {
            Text(week ? range.lowerBound.formatted(.dateTime.day().month()) + " – " + date.formatted(.dateTime.day().month(.wide))
                 : date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                .font(Theme.pageTitle).tracking(Theme.pageTitleTracking).foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button { tourPressed("Previous"); step(-1) } label: { Label("Previous", systemImage: "chevron.left") }.labelStyle(.iconOnly).keyboardShortcut("[")
                .tourMark("Previous", state: "\(date)")
            Button("Today") { date = Calendar.current.startOfDay(for: .now) }
            Button { tourPressed("Next"); step(1) } label: { Label("Next", systemImage: "chevron.right") }.labelStyle(.iconOnly).keyboardShortcut("]")
                .tourMark("Next", state: "\(date)")
            segments("Period", $week, [(false, "Day"), (true, "Week")])
        }
    }

    private func segments<Value: Hashable>(_ label: String, _ selection: Binding<Value>,
                                           _ options: [(Value, String)]) -> some View {
        Segments(label, selection: selection, options: options)
    }

    private var controls: some View {
        HStack(spacing: Theme.Space.sm) {
            if !list {
                Text("Thickness")
                segments("Thickness", $measure, TimelineMeasure.allCases.map { ($0, $0.rawValue) })
                Spacer()
                if !week {
                    segments("Drawing", $lanes, [(false, "River"), (true, "Lanes")])
                }
            }
            Button {
                tourPressed(list ? "Show strands" : "List view")
                target = nil
                list.toggle()
            } label: {
                Label(list ? "Show strands" : "List view", systemImage: list ? "waveform" : "list.bullet")
            }
            .tourMark(list ? "Show strands" : "List view")
        }
    }

    private var chart: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Local time").frame(width: 106, alignment: .leading)
                GeometryReader { proxy in
                    ForEach(0..<12) { i in
                        Text(String(format: "%02d", i * 2)).font(Theme.mono)
                            .offset(x: proxy.size.width * Double(i) / 12)
                    }
                }.frame(height: 16)
            }.padding(.vertical, Theme.Space.xs)
            ForEach(Array(charts.enumerated()), id: \.offset) { index, geometry in
                HStack(spacing: 0) {
                    labels(data.days[index], geometry.height)
                        .frame(width: 106, height: geometry.height, alignment: .leading)
                    TimelinePlot(geometry: geometry, data: data, isolated: isolated, cursor: $cursor) { time, id in
                        cursor = time
                        hovered = id
                    } select: { time, id in
                        cursor = time
                        pin(id)
                    }
                }
                Divider().overlay(Theme.line)
            }
        }
        .font(Theme.caption)
        .overlay(alignment: .top) { Divider().overlay(Theme.line) }
    }

    @ViewBuilder private func labels(_ day: TimelineDay, _ height: Double) -> some View {
        if week {
            Button {
                open(day.extent.lowerBound)
            } label: {
                VStack(alignment: .leading) {
                    Text(day.extent.lowerBound.formatted(.dateTime.weekday().day())).foregroundStyle(Theme.ink)
                    Text(provider.isUnread(day.extent) ? "Not read yet" : provider.mayBeIncomplete(day.extent) ? "May be incomplete" : day.loadedExtent == nil ? "Not loaded" : day.activeMinutesLabel)
                }
            }.buttonStyle(.plain)
        } else if provider.isUnread(day.extent) {
            Text("Not read yet")
        } else if lanes {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(data.projects, id: \.self) { id in
                    Text(data.name(id)).lineLimit(2).foregroundStyle(data.color(id))
                        .frame(height: height / Double(data.projects.count))
                        .padding(.trailing, Theme.Space.xs)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                Text("Owner est.")
                Text("\(data.owner.formatted()) min").font(Theme.subheading).foregroundStyle(Theme.ink)
                Text("Minutes with agent activity").padding(.top, Theme.Space.sm)
                Text(data.agent.formatted()).font(Theme.subheading).foregroundStyle(Theme.ink)
            }
        }
    }

    private var key: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("15-minute intervals   ·   Your minutes are estimated   ·   Bright thread = agent activity   ·   Dot = agent only   ·   Faint = uncertain project   ·   Tick = last event")
            if charts.contains(where: { !$0.quiet.isEmpty }) {
                HStack(spacing: Theme.Space.xs) {
                    Rectangle().fill(TimelineData.quietTint).frame(width: 22, height: 12)
                    Text(measure.quietKey)
                }
            }
            Text("Inspect hatched gaps for session and presence evidence. Both adds owner estimates and minutes with agent activity, including overlap.")
        }.font(Theme.caption)
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Where you left off").font(Theme.subheading).foregroundStyle(Theme.ink)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: week ? 235 : 188), alignment: .leading)], alignment: .leading) {
                ForEach(data.projects, id: \.self) { id in
                    chip(id)
                }
            }
        }
    }

    private func chip(_ id: String) -> some View {
        Button { pin(id) } label: {
            let last = data.last(id)
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                HStack(spacing: Theme.Space.xs) {
                    Circle().fill(data.color(id)).frame(width: 8, height: 8)
                    Text(data.name(id)).foregroundStyle(Theme.ink)
                    if let last { Text(last.actor + " last") }
                }
                if let last {
                    Text("You " + (last.owner.map(stamp) ?? "—") + "   ·   Agent " + (last.agent.map(stamp) ?? "—"))
                        .monospacedDigit()
                } else {
                    Text("No eligible activity")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(Theme.caption)
            .padding(Theme.Space.xs)
            .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .overlay {
                if isolated == id { RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.accent) }
            }
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($focus, equals: id)
        // The stroke around the isolated project is its ring. See `listFocusRing`.
        .focusEffectDisabled()
        .onHover { inside in hovered = inside ? id : nil }
        .onKeyPress(.return) { openRow(id); return .handled }
        .onKeyPress(keys: [.tab]) { press in
            guard let index = data.projects.firstIndex(of: id) else { return .ignored }
            let next = index + (press.modifiers.contains(.shift) ? -1 : 1)
            guard data.projects.indices.contains(next) else { return .ignored }
            focus = data.projects[next]
            return .handled
        }
        .accessibilityValue(pinned == id ? "Selected" : "")
        .accessibilityHint("Arrow keys inspect five minutes or change day. Return opens the interval in List view.")
    }

    @ViewBuilder private func readout(_ cursor: Date?) -> some View {
        if let cursor, let day = data.days.first(where: { $0.extent.contains(cursor) }) {
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                let interval = cursor..<cursor.addingTimeInterval(300)
                if let loaded = day.loadedExtent, loaded.contains(cursor) {
                    let end = min(loaded.upperBound, interval.upperBound)
                    Text(stamp(cursor) + " – " + clock(end)).foregroundStyle(Theme.ink).font(Theme.subheading)
                    let slice = day.slices.first(where: { $0.extent.contains(cursor) })
                    if let isolated, slice?.projects[isolated] == nil {
                        Text(data.name(isolated) + "   No recorded minutes in this interval")
                            .foregroundStyle(data.color(isolated))
                    }
                    if let slice {
                        ForEach(data.projects, id: \.self) { id in
                            if let a = slice.projects[id] {
                                Text(data.name(id) + "   " + a.details).foregroundStyle(data.color(id))
                            }
                        }
                        if slice.unattributedCapture.captureMinutes > 0 {
                            Text("Unattributed capture   " + slice.unattributedCapture.details)
                        }
                    }
                    ForEach(day.gaps.filter { $0.extent.overlaps(interval) }, id: \.extent.lowerBound) { gap in
                        Text(clock(gap.extent.lowerBound) + " – " + clock(gap.extent.upperBound) + "   " + gap.label)
                    }
                    ForEach(day.presence.filter { $0.extent.overlaps(interval) }, id: \.extent.lowerBound) { segment in
                        let part = segment.extent.clamped(to: interval)
                        Text(clock(part.lowerBound) + " – " + clock(part.upperBound) + "   " + segment.presence.label)
                    }
                    if end < interval.upperBound { Text("Not loaded after " + clock(end)) }
                } else {
                    Text(stamp(cursor) + "   Not loaded")
                }
            }.accessibilityElement(children: .combine)
        } else {
            Text("Hover to isolate. Click to keep a project selected. Tab between projects, use arrows to inspect, Return for the list and Esc to clear.")
                .font(Theme.caption)
        }
    }

    /// The chart for VoiceOver: a line for each day, which opens the day in the week view. The rows themselves are in
    /// List view, the button above the chart.
    private var spoken: some View {
        VStack {
            ForEach(words.spoken) { item in
                let name = item.day.formatted(.dateTime.weekday(.wide).day().month(.wide))
                if week {
                    Button(name) { open(item.day) }
                        .accessibilityValue(item.text)
                        .accessibilityHint("Opens this day. List view has every interval.")
                } else {
                    Text(name).accessibilityLabel(name).accessibilityValue(item.text).accessibilityHint("List view has every interval.")
                }
            }
        }
    }

    /// Lazy all the way down: a week can have many hundred rows, and only those on screen are built.
    private var table: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
            ForEach(words.rows) { row in
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Divider().overlay(Theme.line)
                    line(row)
                }
            }
            Text("Gaps and coverage").font(Theme.subheading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            ForEach(words.coverage) { item in
                Text(stamp(item.extent.lowerBound) + " – " + clock(item.extent.upperBound) + "   " + item.text)
            }
        }
    }

    private func line(_ row: TimelineRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            Text(row.isMoment ? stamp(row.extent.lowerBound) + " · Moment"
                 : stamp(row.extent.lowerBound) + " – " + clock(row.extent.upperBound))
                .font(Theme.mono).frame(width: week ? 170 : 108, alignment: .leading)
            Text(row.project.map(data.name) ?? "Unattributed capture")
                .foregroundStyle(row.project.map(data.color) ?? Theme.dim)
                .frame(width: 128, alignment: .leading)
            Text(row.detail)
            if row.stretch != nil {
                Spacer(minLength: 0)
                Button { correcting = row } label: {
                    Label("This is a different project…", systemImage: "folder.badge.gearshape")
                }
                .labelStyle(.iconOnly)
                .help("This is a different project…")
                .listFocusRing()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.Space.xxs)
        .background(row.id == target ? Theme.selection : Theme.canvas)
        .accessibilityElement(children: .contain)
    }

    private func open(_ day: Date) {
        date = day
        week = false
    }

    private func step(_ direction: Int) {
        date = Calendar.current.date(byAdding: .day, value: direction * (week ? 7 : 1), to: date)!
    }

    private func pin(_ id: String?) {
        pinned = pinned == id ? nil : id
        focus = pinned
    }

    private func move(_ steps: Int) -> KeyPress.Result {
        guard !list, let chart = charts.first(where: { $0.extent.contains(cursor ?? date) }) else { return .ignored }
        cursor = chart.moved(cursor ?? chart.extent.lowerBound, by: steps)
        return .handled
    }

    private func moveDay(_ steps: Int) -> KeyPress.Result {
        guard week, !list, let next = Calendar.current.date(byAdding: .day, value: steps, to: cursor ?? date),
              range.contains(next) else { return .ignored }
        cursor = next
        return .handled
    }

    private func openRow(_ id: String) {
        let candidates = words.rows.filter { $0.project == id }
        target = cursor.flatMap { time in
            candidates.first { $0.intersects(time..<time.addingTimeInterval(300)) }?.id
        } ?? candidates.last?.id
        list = true
    }

    private func clock(_ time: Date) -> String { time.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute()) }
    private func stamp(_ time: Date) -> String { (week ? time.formatted(.dateTime.weekday()) + " " : "") + clock(time) }

    private func redraw() {
        charts = TimelineGeometry.make(data, lanes: lanes, measure: measure)
    }

    /// Puts the cursor on the five minutes that hold the moment asked for,
    /// once its day is there.
    private func land() {
        guard let moment = landing, message == nil,
              let chart = charts.first(where: { $0.extent.contains(moment) }) else { return }
        cursor = chart.moved(moment, by: 0)
        landing = nil
    }

    private func load() async {
        let requested = range
        let revision = provider.revision
        let sameRange = loadedRange == requested
        if !sameRange || provider.lastRemoval > loadedRevision { message = "Reading activity…" }
        do {
            try await provider.show(requested) { snapshot, described in
                // Either this comes too late, or it takes the place of what there was.
                giveBackOffMain((snapshot, described, data, words))
                guard requested == range, revision == provider.revision else { return }
                loadedRange = requested
                loadedRevision = revision
                data = snapshot
                words = described
                if !sameRange {
                    hovered = nil
                    pinned = nil
                    target = nil
                    cursor = nil
                    topRow = nil
                } else {
                    if let pinned, !data.projects.contains(pinned) { self.pinned = nil }
                    if let hovered, !data.projects.contains(hovered) { self.hovered = nil }
                    if let target, !words.rows.contains(where: { $0.id == target }) { self.target = nil }
                }
                redraw()
                if data.days.isEmpty {
                    message = "No activity has been read in yet"
                } else if data.days.allSatisfy({ $0.loadedExtent == nil }) {
                    message = "Not loaded"
                } else {
                    message = nil
                    land()
                }
            }
        } catch is CancellationError {
            // Hidden meanwhile, or another range was asked for.
        } catch {
            if !Task.isCancelled { message = "Couldn’t read the activity store." }
        }
    }
}
