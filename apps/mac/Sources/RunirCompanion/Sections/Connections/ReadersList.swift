import SwiftUI

/// The registered readers, one row each. Read-only: there is no button that
/// changes a reader.
struct ReadersList: View {
    let state: Loaded<[ReaderRow]>

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                Text("Each client and provider pair has its own token. Cloud readers never receive local-only items. Access stops at the review time shown.")
                Text("Registering, renewing, editing and revoking a reader are command-line actions for now. This screen only shows them.")
            }
            .font(Theme.body)
            .foregroundStyle(Theme.dim)
            .frame(maxWidth: 720, alignment: .leading)

            switch state {
            case .loading:
                EmptyNote(title: "Loading readers", detail: nil)
            case .failed(let message):
                EmptyNote(title: "Can't show the readers", detail: message)
            case .ready(let rows) where rows.isEmpty:
                EmptyNote(
                    title: "No readers registered",
                    detail: "No other program can read your captured activity until a reader is registered."
                )
            case .ready(let rows):
                VStack(spacing: 0) {
                    Divider().overlay(Theme.line)
                    ForEach(rows) { row in
                        ReaderRowView(row: row)
                        Divider().overlay(Theme.line)
                    }
                }
            }
        }
    }
}

private struct ReaderRowView: View {
    let row: ReaderRow

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.lg) {
            VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                Text(row.name)
                    .font(Theme.subheading)
                    .foregroundStyle(Theme.ink)
                Text(details)
                    .font(Theme.small)
                    .foregroundStyle(Theme.dim)
                if !row.termsNote.isEmpty {
                    Text("Terms · \(row.termsNote)")
                        .font(Theme.small)
                        .foregroundStyle(Theme.dim)
                }
            }
            Spacer(minLength: Theme.Space.md)
            VStack(alignment: .trailing, spacing: Theme.Space.xxs) {
                StateLabel(state: row.state)
                Text(row.reviewBy.map { "Review by \($0)" } ?? "Review date unreadable")
                    .font(Theme.small)
                    .foregroundStyle(Theme.dim)
            }
        }
        .padding(.vertical, Theme.Space.md)
        .accessibilityElement(children: .combine)
    }

    private var details: String {
        [row.runsAndAccess, row.approved.map { "Approved \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Ok is the accent, expiring soon is peach, expired is coral with a stop mark:
/// the three read differently without relying on colour alone.
private struct StateLabel: View {
    let state: ReviewState

    var body: some View {
        switch state {
        case .ok:
            Text(state.label).font(Theme.small.weight(.medium)).foregroundStyle(Theme.accent)
        case .expiresSoon, .lastDay:
            Label(state.label, systemImage: "clock")
                .font(Theme.small.weight(.medium)).foregroundStyle(Theme.peach)
        case .expired:
            Label(state.label, systemImage: "xmark.circle")
                .font(Theme.small.weight(.semibold)).foregroundStyle(Theme.coral)
        }
    }
}

/// A short, honest note in place of a list: nothing there, still loading, or
/// could not be read.
struct EmptyNote: View {
    let title: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xxs) {
            Text(title).font(Theme.subheading).foregroundStyle(Theme.ink)
            if let detail {
                Text(detail).font(Theme.body).foregroundStyle(Theme.dim)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.vertical, Theme.Space.md)
        .accessibilityElement(children: .combine)
    }
}
