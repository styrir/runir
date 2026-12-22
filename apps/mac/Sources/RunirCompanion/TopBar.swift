import SwiftUI

/// Wordmark on the left; Quick search and the capture status on the right.
struct TopBar: View {
    @Environment(QuickSearch.self) private var quickSearch
    @Environment(\.testRun) private var testRun

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            HStack(spacing: 8) {
                RuneMark(height: 28)
                Text("Rúnir")
                    .font(Theme.wordmark)
                    .tracking(-0.6)
                    .foregroundStyle(Theme.ink)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Rúnir")
            // Clicks go through to the area that drags the window.
            .allowsHitTesting(false)
            if let testRun { TestRunBadge(folder: testRun) }

            Spacer(minLength: Theme.Space.md)

            Button {
                quickSearch.toggle()
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    Text("Quick search").foregroundStyle(Theme.ink)
                    if let shortcut = quickSearch.shortcut { Text(shortcut).foregroundStyle(Theme.dim) }
                }
                    .font(Theme.small)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
            }
            .buttonStyle(.plain)
            .help(quickSearch.help)

            CaptureStatusPill()
        }
        .padding(.leading, TopBar.trafficLightInset)
        .padding(.trailing, Theme.Space.lg)
        .frame(height: Theme.Metric.topBarHeight)
        .background(WindowDragArea().ignoresSafeArea(edges: .top))
        .background(Theme.canvas, ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    /// Room for the window buttons, which sit over the top bar.
    static let trafficLightInset: CGFloat = 86
}

struct CaptureStatusPill: View {
    @Environment(IngestCoordinator.self) private var ingest
    @Environment(\.testRun) private var testRun
    @State private var agent = "Checking capture…"

    @State private var showingDetails = false

    var body: some View {
        let status = ingest.status(agent: agent)
        Button { showingDetails.toggle() } label: {
            HStack(spacing: 8) {
                Text(agent)
                if let words = ingest.readerWords { ReaderState(words: words, isReading: ingest.reads?.isReading == true) }
                if ingest.showsErasureNote { Text("Clearing removed items from Rúnir’s store").foregroundStyle(Theme.peach) }
                if let progress = ingest.progress {
                    ProgressView().controlSize(.small)
                    LoadingText(text: progress)
                }
                if ingest.updateProblem != nil {
                    Label("Update issue", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.peach)
                }
                Image(systemName: "chevron.down")
            }
            .font(Theme.small)
            .foregroundStyle(Theme.dim)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .overlay(Capsule().stroke(Theme.line))
        }
        .buttonStyle(.plain)
        .help(status)
        .accessibilityLabel(status)
        .popover(isPresented: $showingDetails) { CaptureStatusDetails(status: status, retry: ingest.reads?.hasGivenUp == true ? { ingest.reads?.retry() } : nil) }
        .task {
            // A test run has its own invented capture folder and does not look at the real capture agent.
            if testRun != nil { agent = "Invented capture folder"; return }
            while !Task.isCancelled {
                agent = await offMain { CaptureIndicator.current() }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

/// What is being loaded right now. The text changes many times a second, so it has one width for every source and
/// count: otherwise the pill grows and shrinks with each number and pushes what is beside it back and forth.
struct LoadingText: View {
    let text: String

    /// As wide as the widest text that counts. Digits all have the same width.
    private static let widest = "Reading Claude Code · 00000 of 00000"

    var body: some View {
        ZStack(alignment: .leading) {
            Text(Self.widest).hidden().accessibilityHidden(true)
            Text(text)
        }
        .font(Theme.small.monospacedDigit())
        .lineLimit(1)
    }
}

/// How the reader stands. Only the number of files changes often, and it has room for that.
struct ReaderState: View {
    let words: ReaderWords
    let isReading: Bool

    var body: some View {
        if isReading {
            ProgressView().controlSize(.small)
            LoadingText(text: words.state)
        } else {
            Text(words.state)
        }
        ForEach(words.rest, id: \.self) { Text($0).foregroundStyle(Theme.peach) }
    }
}

/// What the status pill opens: the status in words, and what the owner can do about a reader that keeps stopping.
struct CaptureStatusDetails: View {
    let status: String
    let retry: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(status).fixedSize(horizontal: false, vertical: true)
            if let retry { LinkButton(title: "Try again", action: retry) }
        }
        .font(Theme.small)
        .frame(width: 360, alignment: .leading)
        .padding(Theme.Space.md)
    }
}
