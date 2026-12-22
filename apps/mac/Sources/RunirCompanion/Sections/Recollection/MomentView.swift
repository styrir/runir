import RunirSources
import SwiftUI

/// What was recorded, and half an hour of what else went on.
struct MomentView: View {
    let moment: RecollectionMoment
    let text: MomentText
    let open: (String) -> Void
    let showOnTimeline: (Date) -> Void
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                Text(moment.item.origin + " · " + moment.item.kind.title + " · " + RecollectionClock().moment(moment.item.start))
                    .font(Theme.small).foregroundStyle(Theme.dim)
                Spacer()
                Button { showOnTimeline(moment.item.start) } label: {
                    Text("Show on timeline").font(Theme.small.weight(.semibold)).foregroundStyle(Theme.canvas)
                        .padding(.horizontal, Theme.Space.sm).padding(.vertical, 7)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                }
                .buttonStyle(.plain)
            }
            Hairline()
            HStack(alignment: .top, spacing: Theme.Space.lg) {
                recorded.frame(maxWidth: .infinity, alignment: .leading)
                nearby.frame(width: 340)
            }
        }
    }

    private var recorded: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Recorded text").font(Theme.subheading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            if let address = moment.item.address {
                Text(address.attributed).font(Theme.mono).foregroundStyle(Theme.dim).textSelection(.enabled)
            }
            if text.isEmpty {
                PlainNote("No text was kept for this.")
            } else {
                let pieces = showsAll ? text.all : text.beginning
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(pieces.indices, id: \.self) { index in Text(pieces[index].attributed) }
                }
                .font(Theme.body).foregroundStyle(Theme.ink).textSelection(.enabled)
            }
            if !text.isWhole {
                let title = showsAll ? "Show only the part around the words" : "Show all of it"
                LinkButton(title: title) { tourPressed(title); showsAll.toggle() }
                    .tourMark(title)
            }
        }
    }

    private var nearby: some View {
        let clock = RecollectionClock()
        let start = Date(timeIntervalSince1970: Double(moment.range.lowerBound) / 1000)
        let end = Date(timeIntervalSince1970: Double(moment.range.upperBound) / 1000)
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Around that time").font(Theme.subheading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            Text(clock.span(start..<end) + " · All projects").font(Theme.caption).foregroundStyle(Theme.dim)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(moment.nearby) { item in
                    VStack(alignment: .leading, spacing: 0) {
                        Hairline()
                        row(item, clock)
                    }
                }
                Hairline()
            }
            if moment.omitted > 0 {
                Text("and \(moment.omitted) more, further from this moment").font(Theme.caption).foregroundStyle(Theme.dim)
            }
            if moment.agentSteps > 0 {
                Text("Agents also took \(moment.agentSteps) \(moment.agentSteps == 1 ? "step" : "steps") with tools.").font(Theme.caption).foregroundStyle(Theme.dim)
            }
        }
    }

    private func row(_ item: RecollectionItem, _ clock: RecollectionClock) -> some View {
        let isThis = item.id == moment.item.id
        return Button { open(item.id) } label: {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                Text(clock.time(item.start)).font(Theme.caption).foregroundStyle(isThis ? Theme.accent : Theme.dim).monospacedDigit()
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.headline.plain).font(Theme.small).foregroundStyle(isThis ? Theme.accent : Theme.ink).lineLimit(1)
                    if !item.text.runs.isEmpty {
                        Text(item.text.oneLine.plain)
                            .font(Theme.caption).foregroundStyle(Theme.dim).lineLimit(2)
                    }
                    Text(item.origin).font(Theme.caption).foregroundStyle(Theme.dim).lineLimit(1)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.vertical, Theme.Space.xs)
            .padding(.horizontal, Theme.Space.xxs)
            .background(isThis ? Theme.selection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isThis)
        .focusable(!isThis)
        .accessibilityElement(children: .combine)
        .listFocusRing()
    }
}
