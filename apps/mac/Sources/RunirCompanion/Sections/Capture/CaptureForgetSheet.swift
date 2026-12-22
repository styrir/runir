import MinniCore
import SwiftUI

/// Forget by app, by site or by time range. Pressing the button freezes the request, counts what it
/// matches and asks for confirmation; the confirmation shows exactly that request, and that same
/// request is what runs.
struct ForgetSheet: View {
    let model: CaptureModel
    let close: () -> Void

    private enum Kind: Hashable { case everything, app, site }

    @State private var kind: Kind = .app
    @State private var bundleID = ""
    @State private var site = ""
    @State private var range: ForgetRange = .lastHour
    @State private var customStart = Date().addingTimeInterval(-3_600)
    @State private var customEnd = Date()
    @State private var counting = false
    @State private var frozen: CaptureModel.ForgetPlan?
    @State private var confirming = false

    /// The chosen app, falling back to the first one so the picker is never empty once apps load.
    private var chosenApp: ForgetAppChoice? {
        model.forgetApps.first { $0.bundleID == bundleID } ?? model.forgetApps.first
    }

    /// What was typed as a site, checked the way a blocked site is: a `www.` address becomes the whole
    /// site, and a bare word or a top-level domain is refused.
    private var typedSite: Result<SiteCheck, Error>? {
        let text = site.trimmedOfSpaces
        return text.isEmpty ? nil : Result { try SiteRules.check(text) }
    }

    /// nil until the choices make a complete, valid request.
    private var request: ForgetRequest? {
        let target: ForgetTarget
        switch kind {
        case .everything: target = .everything
        case .app: guard let app = chosenApp else { return nil }; target = .app(app.bundleID)
        case .site:
            guard case .success(let check)? = typedSite else { return nil }
            target = .site(check.domain)
        }
        let custom = customStart <= customEnd ? customStart...customEnd : nil
        guard let bounds = range.bounds(custom: custom) else { return nil }
        return ForgetRequest(target: target, start: bounds.start, end: bounds.end)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("Forget activity?")
                .font(Theme.heading)
                .foregroundStyle(Theme.ink)
            Text("Remove stored activity. Capture choices stay the same, and imported history is kept. Copies already sent to readers can’t be taken back.")
                .font(Theme.small)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            if model.finishingForget { PlainNote(model.snapshot.storeProblem ?? CaptureReadError.finishingForget.description) }

            field("What to forget") {
                Segments("What to forget", selection: $kind,
                         options: [(Kind.everything, "All apps and sites"), (Kind.app, "One app"), (Kind.site, "One site")])
            }

            switch kind {
            case .everything: EmptyView()
            case .app:
                field("App") { appChoice }
            case .site:
                field("Site") { siteChoice }
            }

            field("Time range") {
                Picker("Time range", selection: $range) {
                    ForEach(ForgetRange.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                if range == .custom {
                    HStack(spacing: Theme.Space.sm) {
                        DatePicker("From", selection: $customStart).labelsHidden()
                        Text("to").font(Theme.small).foregroundStyle(Theme.dim)
                        DatePicker("To", selection: $customEnd).labelsHidden()
                    }
                    if customStart > customEnd {
                        Text("The start is after the end.").font(Theme.small).foregroundStyle(Theme.peach)
                    }
                }
            }

            HStack(spacing: Theme.Space.sm) {
                Button(action: freeze) {
                    Text(counting ? "Counting…" : "Forget activity…")
                        .font(Theme.small.weight(.semibold))
                        .foregroundStyle(Theme.canvas)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                }
                .buttonStyle(.plain)
                .disabled(request == nil || counting || model.isViewOnly || model.finishingForget)
                .opacity(request == nil || counting ? 0.45 : 1)

                Button(action: close) {
                    Text("Cancel")
                        .font(Theme.small)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.top, Theme.Space.xxs)
        }
        .padding(Theme.Space.lg)
        .frame(width: 460)
        .background(Theme.surface)
        .preferredColorScheme(.dark)
        .task(id: model.finishingForget) { if !model.finishingForget { await model.loadStoredSites() } }
        .alert("Forget this activity?", isPresented: $confirming, presenting: frozen) { plan in
            if !plan.isEmpty {
                Button("Forget", role: .destructive) {
                    model.forget(plan.request, sentence: plan.sentence, subject: plan.subject, from: .sheet)
                    close()
                }
            }
            Button(plan.isEmpty ? "OK" : "Cancel", role: .cancel) {}
        } message: { plan in
            Text(plan.confirmation)
        }
    }

    /// Fixes the request at this moment, counts what it matches, then asks. The alert shows this value and
    /// runs this value.
    private func freeze() {
        guard let request else { return }
        let app = chosenApp
        let sentence = request.summary(range: range, appName: app?.name)
        let subject: String
        switch request.target {
        case .everything: subject = "all apps and sites"
        case .app: subject = app?.name ?? "this app"
        case .site(let domain): subject = domain
        }
        counting = true
        Task {
            let count = await model.matchCount(request)
            frozen = CaptureModel.ForgetPlan(request: request, sentence: sentence, subject: subject, count: count)
            counting = false
            confirming = true
        }
    }

    @ViewBuilder private var appChoice: some View {
        if model.finishingForget { EmptyView() }
        else if model.forgetApps.isEmpty {
            Text(model.loaded ? "No app has stored activity." : "Reading what is stored…")
                .font(Theme.small).foregroundStyle(Theme.dim)
        } else {
            Picker("App", selection: Binding(get: { chosenApp?.bundleID ?? "" }, set: { bundleID = $0 })) {
                ForEach(model.forgetApps) { Text($0.label).tag($0.bundleID) }
            }
            .labelsHidden()
            if let app = chosenApp {
                Text(app.bundleID).font(Theme.mono).foregroundStyle(Theme.dim)
            }
        }
    }

    @ViewBuilder private var siteChoice: some View {
        HStack(spacing: Theme.Space.xs) {
            TextField("example.com", text: $site)
                .textFieldStyle(.plain)
                .font(Theme.mono)
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
                .accessibilityLabel("Site to forget")
            if case .ready(let sites) = model.storedSites, !sites.isEmpty {
                Menu("Stored sites") {
                    ForEach(sites.prefix(100), id: \.self) { host in Button(host) { site = host } }
                }
                .fixedSize()
            }
        }
        switch typedSite {
        case .success(let check)?:
            Text(check.correction ?? "Forgets \(check.domain) and every address under it, such as www.\(check.domain).")
                .font(Theme.small).foregroundStyle(Theme.dim)
        case .failure(let error)?:
            Text((error as? LocalizedError)?.errorDescription ?? "").font(Theme.small).foregroundStyle(Theme.peach)
        case nil: EmptyView()
        }
        switch model.storedSites {
        case .loading: Text("Reading the stored sites…").font(Theme.small).foregroundStyle(Theme.dim)
        case .failed: Text("The stored sites could not be listed. You can still type one.").font(Theme.small).foregroundStyle(Theme.dim)
        case .ready(let sites) where sites.isEmpty: Text("No site has stored activity.").font(Theme.small).foregroundStyle(Theme.dim)
        case .ready(let sites):
            Text(sites.count > 100 ? "Showing the 100 most recent of \(sites.count) sites. Type any other."
                 : "Choose a stored site or type one. Subdomains are included.")
                .font(Theme.small).foregroundStyle(Theme.dim)
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.small.weight(.semibold)).foregroundStyle(Theme.ink)
            content()
        }
    }
}
