import SwiftUI

/// Shared page frame for a section: serif title, then the section's content.
/// Section views wrap their body in this so every section looks the same.
struct SectionPage<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text(title)
                    .font(Theme.pageTitle)
                    .tracking(Theme.pageTitleTracking)
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                content
            }
            .frame(maxWidth: Theme.Metric.pageMaxWidth, alignment: .leading)
            .padding(.horizontal, Theme.Space.page)
            .padding(.top, Theme.Space.xl)
            .padding(.bottom, Theme.Space.page)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Honest "not built yet" note shown by a section until its contract lands.
struct PlaceholderNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.body)
            .foregroundStyle(Theme.dim)
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.top, Theme.Space.xxs)
    }
}
