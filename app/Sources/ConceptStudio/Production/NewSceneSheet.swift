import SwiftUI

/// Folder selection belongs to the sheet until Start scene. Cancel can discard every choice.
struct NewSceneSheet: View {
    @Bindable var session: StudioSession
    @State private var name = ""
    @State private var choices: [Destination] = []
    @State private var directory: URL?
    @FocusState private var editingName: Bool

    private struct Destination: Identifiable {
        let url: URL
        var id: URL {
            url.standardizedFileURL
        }

        let project: ProductionProject?

        var title: String {
            project?.name ?? id.lastPathComponent
        }
    }

    private var selection: Destination? {
        choices.first { $0.id == directory }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StudioSection(
                title: "New scene",
                subtitle: "A scene belongs to one project and can use everything in that project's Cast & World."
            ) {
                TextField("Name", text: $name, prompt: Text("Scene name")).focused($editingName)
                Picker("Project", selection: $directory) {
                    if directory == nil { Text("Choose a project").tag(nil as URL?) }
                    ForEach(choices) { choice in
                        Text(label(for: choice)).tag(Optional(choice.id))
                    }
                }
                HStack {
                    Button("Open production folder…") {
                        if let url = ProjectAccess.chooseFolder(prompt: "Use project") { chooseExisting(url) }
                    }
                    Button("New project…") {
                        if let url = ProjectAccess.chooseNewProject(name: "Untitled Production", kind: .production) {
                            add(Destination(url: url, project: nil))
                        }
                    }
                }
            }
            if let selection {
                Divider()
                StudioSection(title: "Cast & World in \(selection.title)") {
                    if let project = selection.project, !project.assets.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(project.assets) { asset in
                                    LabeledContent(asset.name, value: asset.role.displayName)
                                }
                            }
                        }.frame(maxHeight: 160)
                    } else {
                        Text("Add people, outfits, items, places or styles in Cast & World as you plan.")
                            .foregroundStyle(StudioStyle.supportingText)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { session.showingNewScene = false }
                    .keyboardShortcut(.cancelAction).disabled(session.busy)
                Button("Start scene") {
                    if let selection {
                        session.startScene(named: name, in: selection.url, creatingProduction: selection.project == nil)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .disabled(session.busy || selection == nil || name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty)
            }
        }
        .padding(24).frame(width: 500)
        .interactiveDismissDisabled(session.busy)
        .onAppear { loadChoices() }
    }

    private func label(for choice: Destination) -> String {
        if choice.id == session.production?.directory.standardizedFileURL { return "\(choice.title) (current project)" }
        if choices.contains(where: { $0.id != choice.id && $0.title == choice.title }) {
            return "\(choice.title) — \(RecentProjects.parentLabel(choice.id.path))"
        }
        return choice.title
    }

    private func loadChoices() {
        if let project = session.production {
            add(Destination(url: project.directory, project: project))
        }
        for path in session.recentPaths {
            guard let url = try? session.recents.restore(path),
                  !choices.contains(where: { $0.id == url.standardizedFileURL }),
                  let project = try? readProduction(url) else { continue }
            choices.append(Destination(url: url, project: project))
        }
        if directory == nil { directory = choices.first?.id }
        editingName = true
    }

    private func readProduction(_ url: URL) throws -> ProductionProject {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try ProductionProject.open(at: url)
    }

    private func chooseExisting(_ url: URL) {
        do {
            let project = try readProduction(url)
            add(Destination(url: url, project: project))
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func add(_ choice: Destination) {
        choices.removeAll { $0.id == choice.id }
        choices.append(choice)
        directory = choice.id
    }
}
