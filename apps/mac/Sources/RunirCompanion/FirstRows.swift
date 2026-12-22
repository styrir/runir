import SwiftUI

/// Builds a long list in small steps, a turn of the run loop for each. With an assistive app at work SwiftUI builds three
/// screens of rows at once, and that together with the page around them held the window for a tenth of a second.
///
/// The page comes first, by itself, and then a few rows at a time until there are more than three screens. `id` is what
/// the list is of, such as the words searched for. When it changes, the page is already there and the first rows come at
/// once, so nothing blinks. While it stays the same the list stays whole, so a refresh does not move the page under
/// whoever has scrolled down.
struct FirstRows<Row, ID: Equatable & Sendable, Content: View>: View {
    let rows: [Row]
    let id: ID
    @ViewBuilder let content: (ArraySlice<Row>) -> Content
    /// How many rows of which list. Nil before the first.
    @State private var shown: (id: ID, count: Int)?
    @Environment(\.rowPatience) private var patience

    /// What is below a long list stays below the window meanwhile.
    private static var window: CGFloat { 1_200 }

    private var count: Int {
        guard let shown else { return 0 }
        return shown.id == id ? shown.count : RowSteps.step
    }

    var body: some View {
        content(rows.prefix(count))
            .frame(minHeight: count < rows.count && rows.count >= RowSteps.threeScreens ? Self.window : nil, alignment: .top)
            .task(id: id) {
                // On screen again, it goes on from where it was.
                let had = shown.map { $0.id == id ? $0.count : 0 } ?? 0
                await RowSteps.grow(from: had, to: rows.count, patience: patience) { shown = (id, $0) }
            }
    }
}

extension EnvironmentValues {
    /// How long a list may take to come in steps. A test that looks at the steps themselves gives them longer.
    @Entry var rowPatience: Duration = .seconds(1)
}

/// How many rows there are when. Each step waits for the main thread, so where that is kept busy the steps stop helping:
/// after `patience` the rest comes at once.
enum RowSteps {
    static let step = 6
    static let threeScreens = 72

    @MainActor static func grow(from had: Int, to all: Int, patience: Duration = .seconds(1), clock: some Clock<Duration> = ContinuousClock(),
                                show: (Int) -> Void) async {
        if had == .max { return }
        let start = clock.now
        for count in Array(stride(from: had + step, through: threeScreens, by: step)) + [.max] {
            // Long enough for the run loop to draw what there is and take input.
            try? await clock.sleep(for: .milliseconds(5))
            if Task.isCancelled { return }
            if count >= all || start.duration(to: clock.now) > patience { show(.max); return }
            show(count)
        }
    }
}
