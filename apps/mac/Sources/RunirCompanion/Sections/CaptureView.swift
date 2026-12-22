import AppKit
import SwiftUI

/// What may be recorded, app by app, over the capture agent's real settings.
/// All reading and writing goes through `CaptureSettings`.
struct CaptureView: View {
    @Environment(CaptureModel.self) private var model
    @State private var showingForget = false

    var body: some View {
        SectionPage(title: "Activity capture") {
            ScrollViewReader { scroll in
                VStack(alignment: .leading, spacing: Theme.Space.xl) {
                    ForgetOffersBar(model: model)
                    ForgetResultNote(model: model, control: .offer)
                    statusLine
                    if model.isViewOnly { ViewOnlyNote() }
                    if let problem = model.coordinator?.cleanupProblem { PlainNote(problem) }
                    if let problem = model.snapshot.configProblem {
                        PlainNote(problem)
                    } else if model.snapshot.config == nil {
                        PlainNote(model.loaded
                            ? "The capture agent hasn't written its settings yet. Once it has run, its apps and rules appear here."
                            : "Reading the capture settings…")
                    } else {
                        CaptureAppsSection(model: model, showForget: { showingForget = true }, jumpToRules: {
                            withAnimation { scroll.scrollTo(CaptureAnchor.rules, anchor: .top) }
                        })
                        BlockedSitesSection(model: model)
                        FixedProtectionsSection(config: model.snapshot.config)
                            .id(CaptureAnchor.rules)
                    }
                }
            }
        }
        .sheet(isPresented: $showingForget) {
            ForgetSheet(model: model) { showingForget = false }
        }
        .task(id: model.coordinator?.reconciledCapture) { await watch() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.reload() }
        }
    }

    private var statusLine: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Capture choices")
                .font(Theme.subheading)
                .foregroundStyle(Theme.ink)
            Text(model.isViewOnly ? "You can read everything here. Changes are switched off for now."
                 : !model.unsavedTightenings.isEmpty ? "Some changes are not saved yet. Capture of those apps and sites continues until they are."
                 : "Changes here apply at the next capture, within seconds once saved.")
                .font(Theme.small)
                .foregroundStyle(Theme.dim)
        }
        .padding(.bottom, Theme.Space.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Hairline().offset(y: Theme.Space.sm) }
    }

    /// Loads once with the store, then re-reads the settings every few seconds so a choice made
    /// in the agent's own prompt shows up. The store is not reopened on a timer: opening it
    /// briefly locks the agent's database.
    private func watch() async {
        await model.reload()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            if Task.isCancelled { break }
            await model.reload(includeStore: model.finishingForget)
        }
    }
}

enum CaptureAnchor { case rules }

// MARK: Shared pieces

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1) }
}

struct SectionHeading: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(Theme.heading)
            .foregroundStyle(Theme.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

struct PlainNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Theme.small)
            .foregroundStyle(Theme.dim)
            .frame(maxWidth: 620, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shown while the safety latch is on: one plain line saying why nothing can be changed.
struct ViewOnlyNote: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "eye")
            Text(CaptureLatch.message).fixedSize(horizontal: false, vertical: true)
        }
        .font(Theme.small)
        .foregroundStyle(Theme.ink)
        .padding(Theme.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel).stroke(Theme.line))
        .accessibilityElement(children: .combine)
    }
}

/// Text-only action in the accent colour, as the design uses for "Ask again" and "Forget…".
struct LinkButton: View {
    let title: String
    var tint: Color = Theme.accent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(Theme.small).foregroundStyle(tint)
        }
        .buttonStyle(.plain)
    }
}
