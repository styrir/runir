import SwiftUI

/// What the owner is offered after tightening a rule: one compact bar at the top of the Capture section, naming the
/// app or site. Tightening removes nothing that is stored; this is the one-step way to Forget it too. With several
/// pending, it lists them in this one bar, three at a time.
struct ForgetOffersBar: View {
    let model: CaptureModel
    @State private var expanded = false
    /// How many items each offer matches in the store now: nil if it cannot be counted, absent while counting.
    @State private var counts: [String: Int?] = [:]

    static let visibleLimit = 3

    /// The offers to list and how many more there are behind "+N more".
    static func split(_ offers: [CaptureModel.ForgetOffer], expanded: Bool) -> (shown: [CaptureModel.ForgetOffer], more: Int) {
        expanded || offers.count <= visibleLimit ? (offers, 0) : (Array(offers.prefix(visibleLimit)), offers.count - visibleLimit)
    }

    static func countText(_ count: Int??) -> String {
        switch count {
        case .none: "counting…"
        case .some(.none): "count unavailable"
        case .some(.some(let stored)): "\(stored.formatted()) stored"
        }
    }

    var body: some View {
        // It keeps counts of what is stored.
        let offers = model.isHidden ? [] : model.forgetOffers
        if !offers.isEmpty {
            let (shown, more) = Self.split(offers, expanded: expanded)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                    Text(CaptureModel.ForgetOffer.sentence(offers, count: offers.count == 1 ? counts[offers[0].id] : nil))
                        .font(Theme.small).foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Theme.Space.sm)
                    if offers.count == 1 { forgetLink(offers[0]) }
                    LinkButton(title: "Not now", tint: Theme.dim) { model.dismissAllOffers() }
                }
                if offers.count > 1 {
                    ForEach(shown) { offer in
                        HStack(spacing: Theme.Space.sm) {
                            Text(offer.name).font(Theme.small.weight(.semibold)).foregroundStyle(Theme.ink)
                            Text(offer.isSite ? "site" : "app").font(Theme.caption).foregroundStyle(Theme.dim)
                            Text(Self.countText(counts[offer.id])).font(Theme.small).foregroundStyle(Theme.dim)
                            Spacer(minLength: Theme.Space.sm)
                            forgetLink(offer)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if more > 0 || expanded {
                        LinkButton(title: expanded ? "Show fewer" : "+\(more) more") { expanded.toggle() }
                    }
                }
            }
            .padding(Theme.Space.sm)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel).stroke(Theme.line))
            .task(id: offers.map(\.id)) { await count(offers) }
            .onDisappear { counts = [:] }
        }
    }

    /// Takes up exactly this offer: the target the bar shows is the one the Forget confirms.
    private func forgetLink(_ offer: CaptureModel.ForgetOffer) -> some View {
        LinkButton(title: "Forget…") { Task { await model.planForget(offer) } }
            .accessibilityLabel("Forget what is stored from \(offer.name)")
    }

    private func count(_ offers: [CaptureModel.ForgetOffer]) async {
        for offer in offers where counts[offer.id] == nil {
            guard let request = offer.request else { counts[offer.id] = .some(nil); continue }
            let stored = await model.matchCount(request)
            guard !Task.isCancelled else { return }
            counts[offer.id] = .some(stored)
        }
    }
}
