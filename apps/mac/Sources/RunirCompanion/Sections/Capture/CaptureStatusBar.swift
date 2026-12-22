import SwiftUI

/// What the capture model is doing or has just done, pinned under the top bar so it shows whichever
/// section is open: a Forget in progress or failed, changes that could not be saved, and anything else the
/// owner should see. The offers to forget what is already stored, and the result of a Forget that finished, are
/// not here; they are in the Capture section.
struct CaptureStatusBar: View {
    let model: CaptureModel

    private var isQuiet: Bool {
        forgetIsQuiet && model.notice == nil && model.countingOffer == nil
            && model.failedChanges.isEmpty
    }

    private var forgetIsQuiet: Bool {
        switch model.forgetStatus {
        case .idle, .finished: true
        case .running, .failed: false
        }
    }

    var body: some View {
        VStack(spacing: Theme.Space.xs) {
            switch model.forgetStatus {
            case .idle, .finished: EmptyView()
            case .running(let sentence) where model.canCancelForget:
                bar(kind: .info, spinning: true, text: "Waiting to remove stored activity… Nothing has been removed yet. " + sentence,
                    actions: [("Cancel", Theme.accent, { model.cancelForget() })])
            case .running(let sentence):
                bar(kind: .info, spinning: true, text: "Removing stored activity… This can take several seconds on a large store, and capture of other apps may wait meanwhile. “Don’t allow” still saves. Closing the window will not stop it. " + sentence, actions: [])
            case .failed(let text):
                bar(kind: .problem, spinning: false, text: text, actions: [("Dismiss", Theme.accent, { model.dismissForgetStatus() })])
            }
            ForEach(model.failedChanges) { change in
                // The core keeps trying to save what it holds and cannot be told to stop, so those say so and
                // offer nothing. A removal that failed, or a refusal, waits for the owner.
                bar(kind: .problem, spinning: Self.isRetrying(change), text: change.message, actions: statusActions(for: change))
            }
            if let counting = model.countingOffer {
                bar(kind: .info, spinning: true, text: "Counting what’s stored from \(counting.name)…", actions: [("Cancel", Theme.dim, { model.cancelPlan() })])
            }
            if let notice = model.notice {
                bar(kind: notice.kind, spinning: false, text: notice.text, actions:
                    (notice.undoSite.map { site in [("Undo", Theme.accent, { model.undoRemoveSite(site); model.dismissNotice() })] } ?? [])
                    + [("Dismiss", Theme.accent, { model.dismissNotice() })])
            }
        }
        .padding(.horizontal, Theme.Space.lg)
        .padding(.vertical, isQuiet ? 0 : Theme.Space.xs)
        .frame(maxWidth: .infinity)
        .background(Theme.canvas)
        .alert("Forget this activity?", isPresented: Binding(get: { model.pendingPlan != nil }, set: { if !$0 { model.cancelPlan() } }),
               presenting: model.pendingPlan) { plan in
            if !plan.isEmpty { Button("Forget", role: .destructive) { model.confirmPlan(plan) } }
            Button(plan.isEmpty ? "OK" : "Cancel", role: .cancel) {}
        } message: { plan in
            Text(plan.confirmation)
        }
    }

    private static func isRetrying(_ change: PendingChange) -> Bool {
        if case .retrying = change.state { true } else { false }
    }

    private func statusActions(for change: PendingChange) -> [(title: String, tint: Color, run: () -> Void)] {
        if change.viaCore, case .retrying = change.state { return [] }
        if !change.viaCore, case .failed = change.state { return [("Try again", Theme.accent, { model.retry(change.key) }), ("Dismiss", Theme.dim, { model.dismissChange(change.key) })] }
        return [("Dismiss", Theme.dim, { model.dismissChange(change.key) })]
    }

    private func bar(kind: CaptureModel.Notice.Kind, spinning: Bool, text: String,
                     actions: [(title: String, tint: Color, run: () -> Void)]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            if spinning { ProgressView().controlSize(.small) }
            Text(text)
                .font(Theme.small)
                .foregroundStyle(kind == .problem ? Theme.peach : Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Space.sm)
            ForEach(actions.indices, id: \.self) { index in
                LinkButton(title: actions[index].title, tint: actions[index].tint, action: actions[index].run)
            }
        }
        .padding(Theme.Space.sm)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel).stroke(Theme.line))
        .accessibilityElement(children: .combine)
    }
}
