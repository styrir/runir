import RunirSources
import SwiftUI

/// Whether the reader that macOS starts may look at project folders. See `BackgroundChecks`.
@MainActor @Observable final class ProjectChecksModel {
    /// Nil until it was looked up.
    private(set) var isAllowed: Bool?
    private(set) var problem: String?
    private(set) var isSaving = false
    private let directory: URL

    /// `directory` is the one the activity store is in.
    init(directory: URL) { self.directory = directory }

    func load() async { isAllowed = await offMain { [directory] in BackgroundChecks.areAllowed(in: directory) } }

    /// Shows what is on disk afterwards, so a choice that could not be saved is not shown as made.
    func allow(_ isAllowed: Bool) async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await offMain { [directory] in try BackgroundChecks.allow(isAllowed, in: directory) }
            problem = nil
        } catch { problem = "Couldn’t save this" }
        await load()
    }
}

struct ProjectChecksSetting: View {
    @Environment(IngestCoordinator.self) private var ingest
    @State private var model: ProjectChecksModel?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            SectionHeading("Projects in the background")
            Text("""
                Rúnir finds the project of your activity by looking at its folder with Git. The reading that macOS starts in \
                the background does that only if you allow it, also while this window is open. macOS may then ask for access to a \
                folder under the capture agent’s name, also later, when you work in a new place.
                """)
                .font(Theme.small).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            Segments("Looking at project folders in the background", selection: Binding {
                model?.isAllowed
            } set: { choice in
                guard let model, let choice else { return }
                Task { await model.allow(choice) }
            }, options: [(false, "Not allowed"), (true, "Allowed")])
                .disabled(model?.isAllowed == nil || model?.isSaving == true)
            if let problem = model?.problem { Text(problem).font(Theme.small).foregroundStyle(Theme.peach) }
        }
        .task {
            let made = ProjectChecksModel(directory: ingest.store.file.deletingLastPathComponent())
            model = made
            await made.load()
        }
    }
}
