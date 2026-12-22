import AppKit
import RunirSources
import SwiftUI
import Testing
import TestSupport
@testable import RunirCompanion

/// While sources load, the count changes many times a second. The pill and everything beside it must not move.
@Suite(.limited) @MainActor struct TopBarProgressTests {
    @Test func theLoadingTextKeepsItsWidthWhateverItCounts() {
        func width(_ text: String) -> CGFloat { NSHostingView(rootView: LoadingText(text: text)).fittingSize.width }
        let sources = (["claude-code", "codex", "pi", "grok-build", "capture"] as [SourceID]).map(\.title)
        let counts = [(1, 1), (9, 11), (111, 4444), (4444, 11_111), (99_999, 99_999)]
        var texts = sources.flatMap { source in counts.map { "Reading \(source) · \($0.0) of \($0.1)" } }
        texts += sources.map { "Reading \($0)…" } + ["Resolving projects…", "Removing captured activity…"]
        #expect(Set(texts.map(width)).count == 1, "widths: \(texts.map { (width($0), $0) })")
    }
}
