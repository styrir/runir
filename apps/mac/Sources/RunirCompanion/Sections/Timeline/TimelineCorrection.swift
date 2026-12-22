import RunirSources
import SwiftUI

struct TimelineCorrection: View {
    let provider: StoreTimeline
    let stretch: TimelineStretch
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [String] = []
    @State private var projects: [Project] = []
    @State private var folder = ""
    @State private var projectID = ""
    @State private var message: String? = "Reading this stretch…"
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("This is a different project…").font(Theme.heading).foregroundStyle(Theme.ink)
            if let message {
                Text(message)
            } else {
                if folders.count == 1 {
                    Text(folder).font(Theme.mono).textSelection(.enabled)
                } else {
                    Picker("Recorded folder", selection: $folder) {
                        Text("Choose a folder").tag("")
                        ForEach(folders, id: \.self) { Text($0).tag($0) }
                    }
                }
                Text("This changes existing and future activity for this exact folder only. Subfolders keep their assignments.")
                Picker("Project", selection: $projectID) {
                    Text("Choose a project").tag("")
                    ForEach(projects, id: \.id) { project in
                        Text(project.name + "  ·  " + (project.rootFolder ?? project.id)).tag(project.id)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Assign folder") {
                    saving = true
                    Task {
                        do {
                            try await provider.correct(stretch, folder: folder, projectID: projectID)
                            dismiss()
                        } catch {
                            message = "Couldn’t assign this folder. Reopen the stretch and check the project."
                            saving = false
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(message != nil || folder.isEmpty || projectID.isEmpty)
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .font(Theme.body)
        .foregroundStyle(Theme.navText)
        .padding(Theme.Space.lg)
        .frame(width: 520, alignment: .leading)
        .background(Theme.surface)
        .task {
            do {
                try await provider.answers.ask({ [provider, stretch] in try await provider.correctionChoices(for: stretch) }) { choices in
                    folders = choices.folders
                    projects = choices.projects
                    if folders.count == 1 { folder = folders[0] }
                    if folders.isEmpty { message = "This stretch has no recorded folder to assign." }
                    else if projects.isEmpty { message = "There are no other projects to choose from." }
                    else { message = nil }
                }
            } catch {
                message = "Couldn’t read this stretch’s folders and projects."
            }
        }
    }
}
