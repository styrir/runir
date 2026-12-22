import SwiftUI

/// In place of everything recorded, while there is no store to show.
struct NothingReadView: View {
    let reads: WindowReads

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            Text("Not read yet").font(Theme.heading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            Text("Rúnir prepares its store. What you did with your agents appears here as it is read.")
                .font(Theme.body).foregroundStyle(Theme.dim).multilineTextAlignment(.center)
                .frame(maxWidth: 560).fixedSize(horizontal: false, vertical: true)
            Text(reads.words(hidesTimes: true).all).font(Theme.small).foregroundStyle(Theme.dim)
            if reads.canRetryUpgrade { Button("Retry") { reads.retry() } }
            else if reads.hasGivenUp { Button("Try again") { reads.retry() } }
        }
        .padding(Theme.Space.page)
        .frame(minWidth: Theme.Metric.minWindowWidth, maxWidth: .infinity, minHeight: Theme.Metric.minWindowHeight, maxHeight: .infinity)
        .background(Theme.canvas)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}
