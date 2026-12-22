import SwiftUI

/// The result of a finished Forget, beside the control that started it and only as wide as its words need.
/// Progress and failures stay in `CaptureStatusBar`, which shows whichever section is open.
struct ForgetResultNote: View {
    let model: CaptureModel
    let control: CaptureModel.ForgetControl

    var body: some View {
        if case .finished(let text) = model.forgetStatus, model.forgetControl == control {
            let pending = model.coordinator?.pendingErasure == true
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                Text(pending ? text + " Removed items are still being cleared from Rúnir’s store. Rúnir will retry on the next update." : text)
                    .font(Theme.small)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                LinkButton(title: "Dismiss") { model.dismissForgetStatus() }
            }
            .padding(Theme.Space.sm)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel).stroke(Theme.line))
            .accessibilityElement(children: .combine)
            .frame(maxWidth: 620, alignment: .leading)
        }
    }
}
