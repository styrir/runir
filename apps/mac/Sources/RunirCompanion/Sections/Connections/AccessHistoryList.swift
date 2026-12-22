import SwiftUI

/// Reads from the access log, newest first, grouped by day. Each row expands to
/// its details.
struct AccessHistoryList: View {
    let history: Loaded<AccessHistory>
    let choices: [ReaderChoice]
    @Binding var readerFilter: String?
    let format: ConnectionsFormat
    var hasMore = false
    var loadingMore = false
    var loadMoreProblem: String?
    var loadMore: () -> Void = {}
    @State private var expanded: Set<Int64> = []

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("Request details only. The log leaves out search text and activity content.")
                    .font(Theme.body)
                    .foregroundStyle(Theme.dim)
                Spacer(minLength: Theme.Space.md)
                Picker("Reader", selection: $readerFilter) {
                    Text("All readers").tag(String?.none)
                    ForEach(choices) { Text($0.label).tag(String?.some($0.id)) }
                }
                .frame(width: 320)
                .disabled(choices.isEmpty)
            }

            switch history {
            case .loading:
                EmptyNote(title: "Loading reads", detail: nil)
            case .failed(let message):
                EmptyNote(title: "Can't show the access history", detail: message)
            case .ready(let history) where history.rows.isEmpty:
                EmptyNote(
                    title: "No reads yet",
                    detail: readerFilter == nil
                        ? "When a registered reader reads your activity, the read is listed here, newest first. Reads are kept for 90 days."
                        : "This reader has no reads in the log."
                )
            case .ready(let history):
                // One flat lazy list, so a page of 500 reads only builds the rows that are on screen.
                FirstRows(rows: history.items, id: readerFilter) { items in
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            switch item.kind {
                            case .heading(let day):
                                Text(format.dayHeading(day, now: Date()))
                                    .font(Theme.subheading)
                                    .foregroundStyle(Theme.ink)
                                    .padding(.top, item.id == -1 ? 0 : Theme.Space.md)
                                    .padding(.bottom, Theme.Space.xs)
                                    .accessibilityAddTraits(.isHeader)
                                Divider().overlay(Theme.line)
                            case .read(let row):
                                VStack(spacing: 0) {
                                    AccessRowView(row: row, format: format, isExpanded: binding(for: row.id))
                                    Divider().overlay(Theme.line)
                                }
                            }
                        }
                    }
                }
                if hasMore {
                    HStack(spacing: Theme.Space.sm) {
                        Button { tourPressed("Show older reads"); loadMore() } label: {
                            Text(loadingMore ? "Loading older reads…" : "Show older reads")
                                .font(Theme.small)
                                .foregroundStyle(Theme.ink)
                                .padding(.horizontal, 12)
                                .frame(height: 34)
                                .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
                        }
                        .buttonStyle(.plain)
                        .disabled(loadingMore)
                        .tourMark("Show older reads", state: "\(history.rows.count)")
                        Text("\(history.rows.count) shown, newest first.").font(Theme.caption).foregroundStyle(Theme.dim)
                    }
                    .padding(.top, Theme.Space.sm)
                } else if history.rows.count >= ConnectionsModel.readLimit {
                    Text("That is every read in the log. Reads are kept for 90 days.")
                        .font(Theme.caption)
                        .foregroundStyle(Theme.dim)
                }
                if let loadMoreProblem {
                    Text(loadMoreProblem).font(Theme.small).foregroundStyle(Theme.coral)
                }
            }
        }
    }

    private func binding(for id: Int64) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } }
        )
    }
}

private struct AccessRowView: View {
    let row: AccessRow
    let format: ConnectionsFormat
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(spacing: 0) {
            Button { isExpanded.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
                    Text(format.time(row.time))
                        .font(Theme.small.monospacedDigit())
                        .foregroundStyle(Theme.dim)
                        .frame(width: 48, alignment: .leading)
                    VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                        Text(row.readerName)
                            .font(Theme.subheading)
                            .foregroundStyle(Theme.ink)
                        Text(summaryLine)
                            .font(Theme.caption)
                            .foregroundStyle(Theme.dim)
                    }
                    Spacer(minLength: Theme.Space.md)
                    Text(row.countsText)
                        .font(Theme.small)
                        .foregroundStyle(Theme.ink)
                    Image(systemName: "chevron.down")
                        .font(Theme.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .padding(.vertical, Theme.Space.sm)
                // One view of AppKit for a row and not one for each text. See `AppRow`.
                .drawingGroup()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows the details of this read")
            .listFocusRing()

            if isExpanded { details }
        }
    }

    private var summaryLine: String {
        [row.tool, format.range(start: row.rangeStart, end: row.rangeEnd)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var details: some View {
        HStack(alignment: .top, spacing: Theme.Space.xl) {
            field("Tool used", row.tool.isEmpty ? "Not recorded" : row.tool, mono: true)
            field("Requested range", format.range(start: row.rangeStart, end: row.rangeEnd) ?? "None given")
            field("Activity access", row.readerAccess ?? (row.readerUnknown ? "Unknown while the reader list can’t be read" : "Reader no longer registered"))
            field("Local-only withheld", "\(row.withheldCount)")
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
        .padding(.bottom, Theme.Space.sm)
    }

    private func field(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xxs) {
            Text(label).font(Theme.caption).foregroundStyle(Theme.dim)
            Text(value)
                .font(mono ? Theme.mono : Theme.small.weight(.medium))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
