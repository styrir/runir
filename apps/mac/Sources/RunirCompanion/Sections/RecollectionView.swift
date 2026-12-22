import RunirSources
import SwiftUI

/// "Where did I see this?": a search over everything recorded, and the moment
/// around whatever is opened. The model lives as long as the app, so the search
/// is still there after a look at another section.
struct RecollectionView: View {
    let model: RecollectionModel
    let showOnTimeline: (Date) -> Void

    var body: some View {
        SectionPage(title: title) {
            if let moment = model.moment, let text = model.momentText {
                MomentView(moment: moment, text: text, open: { id in Task { await model.open(id) } }, showOnTimeline: showOnTimeline)
                    .id(moment.item.id)
            } else if model.isMomentOutdated {
                PlainNote("Reading that moment again…")
            } else {
                if let problem = model.momentProblem {
                    Text(problem).font(Theme.small).foregroundStyle(Theme.peach)
                }
                RecollectionSearch(model: model) { id in Task { await model.open(id) } }
            }
        }
        .overlay(alignment: .topLeading) {
            if model.moment != nil || model.isMomentOutdated {
                Button { model.closeMoment() } label: {
                    Label("Recollection", systemImage: "arrow.left").font(Theme.small).foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .padding(.leading, Theme.Space.page)
                .padding(.top, Theme.Space.sm)
                .help("Back to the results (Esc)")
                .tourMark("Back to the results")
            }
        }
        .task(id: model.request) { await model.run() }
    }

    private var title: String {
        guard let item = model.moment?.item else { return "Recollection" }
        let title = item.headline.plain
        return title.count > 90 ? title.prefix(90) + "…" : title
    }
}
