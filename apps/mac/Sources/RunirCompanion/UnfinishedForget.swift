import SwiftUI

/// The words for a Forget that is not finished, and for what may happen to it if the app quits now. They never say what
/// was to be forgotten.
extension WindowTurn {
    struct Words: Equatable {
        let title: String
        let text: String
    }

    var words: Words? {
        switch stage {
        case nil: nil
        case .looking: Words(title: "Opening activity…", text: "")
        case .finishing: Words(title: "Finishing a Forget…", text: "Nothing recorded is shown until it is done.")
        case .asks(let change):
            mayResume != nil
                ? Words(title: "A Forget could not begin.", text: Self.uncertain + " Finish it, or discard it.")
                : Words(title: "A Forget was interrupted before it began.",
                        text: "You confirmed it on \(Self.moment(change.confirmedMs)). Nothing has been removed. Finish it, or discard it. Until then Rúnir shows nothing recorded and reads nothing new.")
        case .unclear:
            Words(title: "A Forget could not be finished. Discard it?",
                  text: "Rúnir can’t read what it was about. Nothing recorded is shown, and nothing new is read, while it is there.")
        case .blocked(let why, let canDiscard):
            Words(title: "A Forget is not finished.",
                  text: why + " Nothing recorded is shown until this is settled." + (canDiscard ? " You can also discard the unfinished Forget." : ""))
        }
    }

    /// The question after the first yes.
    var secondQuestion: Words {
        let again = "Items you asked to forget may show again. You can forget them again afterwards."
        guard case .blocked = stage else { return Words(title: "Discard the unfinished Forget?", text: again) }
        return Words(title: "Discard the unfinished Forget?",
                     text: "This can’t undo what was already removed. \(again) If the original capture folder comes back, a removal that had already begun there may still finish.")
    }

    private static let uncertain = "Rúnir could not save whether it may begin. Nothing was removed, but the result is uncertain: if Rúnir closes now, it may carry out this Forget the next time it opens, without asking again."

    /// Said while the app is open, and asked about before it closes. Nil if there is nothing to know.
    var closeWarning: String? {
        switch mayResume {
        case .neverBegan: return Self.uncertain
        case .discarded: return "Rúnir could not save that you discarded a Forget. If Rúnir closes now, it may finish that Forget the next time it opens, without asking again."
        case nil: break
        }
        if leftover == .notWithdrawn {
            return "A Forget was stopped and nothing was removed, but Rúnir could not save that. If Rúnir closes now, it asks you about this Forget again the next time it opens."
        }
        return nil
    }

    /// What quitting has to ask first. The end of the wait falls where it falls, so it says both.
    var quitQuestion: Words? {
        if let closeWarning { return Words(title: "A Forget is not settled.", text: closeWarning) }
        if stage == .finishing {
            return Words(title: "Rúnir is still finishing a Forget.",
                         text: "If you quit now, Rúnir goes on with it the next time it opens, without asking again. Nothing recorded is shown before it is done.")
        }
        guard forget != nil else { return nil }
        return Words(title: "Rúnir is still removing stored activity.",
                     text: "Rúnir will wait up to three seconds before quitting. If the removal has begun by then, Rúnir finishes it the next time it opens. If it has not, nothing is removed, and Rúnir asks you then whether to finish it.")
    }

    private static func moment(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())
    }
}

/// In place of everything recorded, while a Forget is unfinished.
struct UnfinishedForgetView: View {
    let turns: WindowTurn

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            if let words = turns.words {
                if [.looking, .finishing].contains(turns.stage) { ProgressView() }
                Text(words.title).font(Theme.heading).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                if !words.text.isEmpty {
                    Text(words.text).font(Theme.body).foregroundStyle(Theme.dim).multilineTextAlignment(.center)
                        .frame(maxWidth: 560).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: Theme.Space.sm) {
                switch turns.stage {
                case .asks: Button("Finish the Forget") { Task { await turns.finish() } }
                case .blocked: Button("Try again") { Task { await turns.settle() } }
                default: EmptyView()
                }
                if turns.canDiscard { Button("Discard it…") { Task { await turns.askToDiscard() } } }
            }
        }
        .padding(Theme.Space.page)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
        .alert(turns.secondQuestion.title, isPresented: Binding(get: { turns.asked != nil }, set: { if !$0 { turns.keep() } }),
               presenting: turns.asked) { asked in
            Button("Keep it", role: .cancel) {}
            Button("Discard", role: .destructive) { Task { await turns.discard(asked) } }
        } message: { _ in Text(turns.secondQuestion.text) }
    }
}

/// Across every section: what became of an earlier Forget, and what closing now would mean.
struct ForgetNoteBar: View {
    let turns: WindowTurn

    var body: some View {
        if let text = turns.closeWarning ?? turns.note {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                Text(text).font(Theme.small).foregroundStyle(turns.closeWarning == nil ? Theme.ink : Theme.peach)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Space.sm)
                if turns.closeWarning == nil { LinkButton(title: "Dismiss") { turns.dismissNote() } }
            }
            .padding(Theme.Space.sm)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel).stroke(Theme.line))
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, Theme.Space.xs)
            .accessibilityElement(children: .combine)
        }
    }
}
