import Foundation
import MinniCore
import SwiftUI
import Testing
import TestSupport
@testable import RunirCompanion

/// The offer to forget what is already stored: one compact bar in the Capture section, naming the app or site.
@Suite(.limited) @MainActor
struct OffersBarTests {
    private typealias Offer = CaptureModel.ForgetOffer

    private func offers(_ count: Int) -> [Offer] {
        (0..<count).map { Offer(target: .app("dev.example.app\($0)"), name: "App \($0)") }
    }

    @Test func theSentenceNamesTheAppOrSiteAndSaysTheStoredActivityStays() {
        let app = Offer.sentence([Offer(target: .app("dev.example.calendar"), name: "Calendar")])
        #expect(app.hasPrefix("Calendar is no longer captured."))
        #expect(app.contains("stays until you forget it"))
        let site = Offer.sentence([Offer(target: .site("shop.example"), name: "shop.example")])
        #expect(site.hasPrefix("shop.example is now blocked."))
        #expect(site.contains("stays until you forget it"))
        // Several: counted in the sentence, named in the rows below it.
        let several = Offer.sentence(offers(3))
        #expect(several.hasPrefix("3 apps and sites are no longer captured.") && several.contains("stays until you forget it"))
    }

    @Test func theSentenceShowsTheStoredCountWhenItIsKnown() {
        let one = [Offer(target: .app("dev.example.calendar"), name: "Calendar")]
        #expect(Offer.sentence(one, count: .some(3_671)).contains("3,671 stored items stay until you forget them"))
        #expect(Offer.sentence(one, count: .some(1)).contains("1 stored item stays until you forget it"))
        #expect(Offer.sentence(one, count: .some(0)).contains("Nothing is stored from it"))
        // Not counted yet, or not countable: no number is made up.
        #expect(Offer.sentence(one, count: nil).contains("Its stored activity stays until you forget it"))
        #expect(Offer.sentence(one, count: .some(nil)).contains("Its stored activity stays until you forget it"))
        #expect(ForgetOffersBar.countText(.some(40)) == "40 stored" && ForgetOffersBar.countText(.some(nil)) == "count unavailable" && ForgetOffersBar.countText(nil) == "counting…")
    }

    @Test func threeAreListedAndTheRestAreBehindPlusMore() {
        for count in 1...3 {
            let (shown, more) = ForgetOffersBar.split(offers(count), expanded: false)
            #expect(shown.count == count && more == 0)
        }
        let (shown, more) = ForgetOffersBar.split(offers(5), expanded: false)
        #expect(shown.map(\.name) == ["App 0", "App 1", "App 2"] && more == 2)
        let (all, none) = ForgetOffersBar.split(offers(5), expanded: true)
        #expect(all.count == 5 && none == 0)
    }

    @Test func theOffersAreInTheCaptureSectionAndNoLongerInTheWindowWideBar() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RunirCompanion")
        let page = try String(contentsOf: root.appendingPathComponent("Sections/CaptureView.swift"), encoding: .utf8)
        let status = try String(contentsOf: root.appendingPathComponent("Sections/Capture/CaptureStatusBar.swift"), encoding: .utf8)
        #expect(page.contains("ForgetOffersBar(model: model)"))
        #expect(!status.contains("forgetOffers") && !status.contains("planForget"))
    }

    /// The size a view takes when a wide window offers it all its width.
    private func size(_ view: some View) -> CGSize {
        NSHostingController(rootView: VStack(spacing: 0) { view }).sizeThatFits(in: CGSize(width: 1_360, height: 900))
    }

    @Test(arguments: [CaptureModel.ForgetControl.offer, .sheet])
    func theResultOfAForgetSitsWithTheControlThatStartedIt(control: CaptureModel.ForgetControl) async throws {
        let folder = try makeLargeStore(count: 1_300, appEvents: 1_234)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = CaptureModel(settings: CaptureSettings(directory: folder, unsavedStore: MemoryUnsavedStore()))
        let grouped = NumberFormatter.localizedString(from: 1_234, number: .decimal)
        let offer = Offer(target: .app("dev.example.target"), name: "Target App")
        if control == .offer {
            await model.planForget(offer)
            let plan = try #require(model.pendingPlan)
            #expect(plan.confirmation.contains("\(grouped) stored items match"))
            model.confirmPlan(plan)
        } else {
            model.forget(try #require(offer.request), sentence: "x", subject: offer.name, from: .sheet)
        }
        #expect(size(CaptureStatusBar(model: model)).height > 0, "progress still shows whichever section is open")
        await model.settle()

        guard case .finished(let text) = model.forgetStatus else { Issue.record("\(model.forgetStatus)"); return }
        #expect(text.hasPrefix("Removed \(grouped) stored items from Target App."))
        #expect(size(CaptureStatusBar(model: model)).height == 0, "nothing is left across the window")
        let other: CaptureModel.ForgetControl = control == .offer ? .sheet : .offer
        let note = size(ForgetResultNote(model: model, control: control))
        #expect(note.height > 0 && note.width <= 620)
        #expect(size(ForgetResultNote(model: model, control: other)).height == 0)
        model.dismissForgetStatus()
        #expect(size(ForgetResultNote(model: model, control: control)).height == 0)
    }

    @Test func eachControlHasItsResultDirectlyBelowIt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RunirCompanion/Sections")
        func lines(_ file: String) throws -> [String] {
            try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let page = try lines("CaptureView.swift")
        let bar = try #require(page.firstIndex(of: "ForgetOffersBar(model: model)"))
        #expect(page[bar + 1] == "ForgetResultNote(model: model, control: .offer)")
        let apps = try lines("Capture/CaptureAppsSection.swift")
        let link = try #require(apps.firstIndex { $0.contains("\"Forget…\"") })
        #expect(apps[link...].prefix(5).contains("ForgetResultNote(model: model, control: .sheet)"))
    }

    @Test func notNowDismissesEveryPendingOfferAndRemovesNothing() async throws {
        let folder = try makeLargeStore(count: 120, appEvents: 30)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = CaptureModel(settings: CaptureSettings(directory: folder, unsavedStore: MemoryUnsavedStore()))
        model.choose(.deny, bundleID: "dev.example.target", name: "Target App")
        model.choose(.deny, bundleID: "dev.example.other1", name: "Other 1")
        await model.settleSaved()
        #expect(model.forgetOffers.count == 2)
        model.dismissAllOffers()
        #expect(model.forgetOffers.isEmpty)
        #expect(try countStored(folder) == 120)
    }

    /// The count on the bar is the core's exact count of the same request the Forget then confirms and runs.
    @Test func theCountShownAndTheForgetConfirmedAreTheSameTarget() async throws {
        let folder = try makeLargeStore(count: 400, appEvents: 40)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = CaptureModel(settings: CaptureSettings(directory: folder, unsavedStore: MemoryUnsavedStore()))
        model.choose(.deny, bundleID: "dev.example.target", name: "Target App")
        model.choose(.deny, bundleID: "dev.example.other3", name: "Other 3")
        await model.settleSaved()
        let target = try #require(model.forgetOffers.first { $0.name == "Target App" })
        let other = try #require(model.forgetOffers.first { $0.name == "Other 3" })

        let request = try #require(target.request)
        #expect(request.target == .app("dev.example.target"))
        #expect(await model.matchCount(request) == 40)

        // Taking up the second offer confirms that app's request, not the first's, and counts what the bar would show.
        await model.planForget(other)
        let plan = try #require(model.pendingPlan)
        #expect(plan.request.target == .app("dev.example.other3"))
        #expect(plan.count == (try countStored(folder, where: "bundle_id = 'dev.example.other3'")))
        #expect(model.forgetOffers.map(\.name) == ["Target App"], "the offer taken up leaves the bar; the other stays")
    }
}

/// How many events the invented capture store holds, optionally matching a condition. Nothing but a count is read.
private func countStored(_ folder: URL, where condition: String = "1") throws -> Int {
    try EventStore.reading(directory: folder) { store in
        condition == "1" ? try store.capturedCount(start: .min, end: .max)
            : try store.capturedCount(app: condition.split(separator: "'")[1].description, start: .min, end: .max)
    }
}
