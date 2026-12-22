import SwiftUI

/// The app's own settings. What is captured is set in the Capture section.
struct SettingsView: View {
    @Environment(QuickSearch.self) private var quickSearch

    var body: some View {
        @Bindable var quickSearch = quickSearch
        SectionPage(title: "Settings") {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                SectionHeading("Quick search")
                Text("The keys that open a search over whatever app you are in.").font(Theme.small).foregroundStyle(Theme.dim)
                Segments("Keys for quick search", selection: $quickSearch.hotKey, options: HotKey.choices.map { ($0, $0.label) } + [(nil, "None")])
                Text(quickSearch.help).font(Theme.small)
                    .foregroundStyle(quickSearch.refusal == nil ? Theme.dim : Theme.peach)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ReaderSettingsLine()
            ProjectChecksSetting()
        }
    }
}
