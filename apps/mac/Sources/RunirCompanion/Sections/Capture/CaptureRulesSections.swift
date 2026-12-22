import MinniCore
import SwiftUI

/// Sites the capture agent never reads. Each entry also covers the site's subdomains.
struct BlockedSitesSection: View {
    let model: CaptureModel

    /// The form an entry is compared in: no wildcard, lower case.
    nonisolated static func bare(_ entry: String) -> String {
        let lower = entry.lowercased()
        return lower.hasPrefix("*.") ? String(lower.dropFirst(2)) : lower
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Hairline().padding(.bottom, Theme.Space.sm)
            SectionHeading("Blocked websites")
            Text("\(model.isViewOnly ? "View only for now" : "Editable") · Each entry blocks the domain and its subdomains, with or without a wildcard. Blocking stops new capture only: activity already stored stays until you forget it, and you are offered that when you block.")
                .font(Theme.small)
                .foregroundStyle(Theme.dim)

            VStack(alignment: .leading, spacing: 0) {
                if model.snapshot.blockedSites.isEmpty {
                    Text("No websites are blocked.")
                        .font(Theme.small)
                        .foregroundStyle(Theme.dim)
                        .padding(.vertical, Theme.Space.sm)
                }
                ForEach(model.snapshot.blockedSites, id: \.self) { site in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(site)
                                .font(Theme.mono.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                                .textSelection(.enabled)
                            if let pending = model.pendingChange(for: .site(Self.bare(site))) {
                                Text("Not saved: \(pending.label). " + (pending.kind == .tighten ? "Capture continues until it is saved." : ""))
                                    .font(Theme.caption).foregroundStyle(Theme.peach)
                            } else {
                                Text(SiteRules.describe(entry: site))
                                    .font(Theme.caption)
                                    .foregroundStyle(Theme.dim)
                            }
                        }
                        Spacer()
                        LinkButton(title: "Remove", tint: Theme.dim) { model.removeSite(site) }
                            .accessibilityLabel("Remove \(site)")
                    }
                    .padding(.vertical, 9)
                }
            }
            .disabled(model.isViewOnly)

            // A block that is not in the file yet is still shown, and says so.
            ForEach(model.unsavedTightenings.filter { change in
                if case .site(let domain) = change.key { !model.snapshot.blockedSites.contains { Self.bare($0) == domain } } else { false }
            }) { change in
                VStack(alignment: .leading, spacing: 2) {
                    if case .site(let domain) = change.key { Text(domain).font(Theme.mono.weight(.semibold)).foregroundStyle(Theme.ink) }
                    Text("Not saved. Capture continues until it is saved.").font(Theme.caption).foregroundStyle(Theme.peach)
                }
                .padding(.vertical, 9)
            }

            HStack(spacing: Theme.Space.xs) {
                TextField("*.bank.example", text: $model.newSite)
                    .textFieldStyle(.plain)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 12)
                    .frame(width: 220, height: 36)
                    .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
                    .onSubmit { model.addSite() }
                    .accessibilityLabel("Website to block")
                Button {
                    model.addSite()
                } label: {
                    Text("Never capture this site")
                        .font(Theme.small)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Theme.control, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.controlBorder))
                }
                .buttonStyle(.plain)
                .disabled(model.newSite.trimmedOfSpaces.isEmpty)
            }
            .disabled(model.isViewOnly)
            if let problem = model.siteProblem {
                Text(problem).font(Theme.small).foregroundStyle(Theme.peach)
            } else if !model.newSite.trimmedOfSpaces.isEmpty {
                sitePreview
            }
        }
    }
}

/// What the typed entry would block, said before it is saved.
extension BlockedSitesSection {
    @ViewBuilder fileprivate var sitePreview: some View {
        switch Result(catching: { try SiteRules.check(model.newSite) }) {
        case .success(let check):
            VStack(alignment: .leading, spacing: 2) {
                Text(check.blocks)
                if let correction = check.correction { Text(correction) }
            }
            .font(Theme.small).foregroundStyle(Theme.dim)
        case .failure(let error):
            Text((error as? LocalizedError)?.errorDescription ?? "").font(Theme.small).foregroundStyle(Theme.dim)
        }
    }
}

/// The rules no choice can change, stated as read-only text.
struct FixedProtectionsSection: View {
    let config: MinniConfig?

    private var protectedFolderCount: Int {
        guard let config else { return 0 }
        return (config.areasRoot?.isEmpty == false ? 1 : 0) + config.obsidianVaultRoots.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Hairline().padding(.bottom, Theme.Space.sm)
            SectionHeading("Fixed protections")
            Text("These rules apply even when you allow an app.")
                .font(Theme.small)
                .foregroundStyle(Theme.dim)
            VStack(alignment: .leading, spacing: 0) {
                Hairline()
                rule("Private browser windows", "Rúnir skips windows it recognises as private or incognito. It recognises them by their window titles, so a browser that words these differently may not be recognised.")
                rule("Protected folders", folderText)
                rule("Password fields and concealed clipboard items",
                     "Rúnir skips secure fields and clipboard items marked as hidden, temporary or generated.")
                rule("Unreadable pages", "Rúnir skips pages when it can’t check the address or read the page.")
                rule("Masking before storage",
                     "Rúnir replaces detected keys, tokens and passwords with masked text before anything is stored. Other people’s contact details are also masked for cloud-based readers.")
            }
        }
    }

    private var folderText: String {
        let base = "Files inside your protected personal folders and note vaults are never read."
        return protectedFolderCount == 0 ? base + " None are set up yet." : base
    }

    private func rule(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: Theme.Space.md) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Theme.small.weight(.semibold)).foregroundStyle(Theme.ink)
                    Text(detail)
                        .font(Theme.small)
                        .foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Space.md)
                HStack(spacing: 5) {
                    Image(systemName: "lock").font(.system(size: 12))
                    Text("Fixed").font(Theme.small)
                }
                .foregroundStyle(Theme.dim)
            }
            .padding(.vertical, Theme.Space.sm)
            .accessibilityElement(children: .combine)
            Hairline()
        }
    }
}
