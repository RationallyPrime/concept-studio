import PrevisCore
import SwiftUI

/// Folder selection belongs to the sheet until Start scene. Cancel can discard every choice.
struct NewSceneSheet: View {
    @Bindable var session: StudioSession
    var resolveRecent: (Data) throws -> URL
    /// A folder already picked for a new production, selected when the sheet opens.
    private let newProject: URL?

    @State private var name = ""
    @State private var choices: [Destination] = []
    @State private var directory: URL?
    @State private var grants: [URL] = []
    @State private var start = SceneStart()
    @FocusState private var editingName: Bool

    init(
        session: StudioSession, name: String = "", newProject: URL? = nil, start: SceneStart = SceneStart(),
        resolveRecent: @escaping (Data) throws -> URL = { try ProjectBookmark.resolve($0).url }
    ) {
        self.session = session
        self.newProject = newProject
        self.resolveRecent = resolveRecent
        _name = State(initialValue: name)
        _directory = State(initialValue: newProject?.standardizedFileURL)
        _start = State(initialValue: start)
    }

    private struct Destination: Identifiable {
        let url: URL
        let project: ProductionProject?
        var casts: [SceneID: String] = [:]
        var lastOpened: Date?
        var thumbnail: URL?
        var id: URL {
            url.standardizedFileURL
        }

        var title: String {
            project?.name ?? id.lastPathComponent
        }
    }

    private var selection: Destination? {
        choices.first { $0.id == directory }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New scene").font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text("A scene belongs to one project and can use everything in that project's Cast & World.")
                    .foregroundStyle(StudioStyle.supportingText)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Name").fontWeight(.semibold)
                TextField("Name", text: $name, prompt: Text("Scene name")).labelsHidden()
                    .controlSize(.large).focused($editingName)
            }
            HStack {
                Text("Project").fontWeight(.semibold)
                Spacer()
                Button { chooseFolder() } label: { Text("Open production folder…").underline() }
                    .buttonStyle(.plain)
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(choices) { choice in
                        projectCard(choice, selected: directory == choice.id) { directory = choice.id }
                    }
                    projectCard(nil, selected: false) {
                        if let url = ProjectAccess.chooseNewProject(name: "Untitled Production", kind: .production) {
                            choices.removeAll { $0.project == nil }
                            add(.init(url: url, project: nil))
                        }
                    }
                }.padding(2)
            }
            .frame(maxHeight: CGFloat(min(choices.count + 1, 3)) * 65)
            if let selection {
                SceneStartFields(project: selection.project, casts: selection.casts, start: $start)
                castStrip(selection)
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Cancel") { session.showingNewScene = false }
                    .keyboardShortcut(.cancelAction).disabled(session.busy)
                Button("Start scene") {
                    if let selection {
                        session.startScene(
                            named: name, in: selection.url, creatingProduction: selection.project == nil, start: start
                        )
                    }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .disabled(session.busy || selection == nil || trimmedName.isEmpty)
            }.controlSize(.large)
        }
        .padding(.horizontal, 30).padding(.vertical, 24).frame(width: 720, height: 650)
        .instantPrintGround()
        .interactiveDismissDisabled(session.busy)
        .onAppear { loadChoices() }
        // Another project has other scenes and another style.
        .onChange(of: directory) { start = SceneStart() }
        .onDisappear {
            for grant in grants {
                grant.stopAccessingSecurityScopedResource()
            }
            grants.removeAll()
        }
    }

    private func projectCard(_ choice: Destination?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "circle.inset.filled" : "circle")
                    .foregroundStyle(selected ? InstantPrint.developer : StudioStyle.supportingText)
                Group {
                    if let url = choice?.thumbnail { PhotoView(url: url, fill: true) } else {
                        Rectangle().strokeBorder(.secondary, style: .init(lineWidth: 1, dash: [3]))
                            .overlay { if choice?.project == nil { Image(systemName: "plus") } }
                    }
                }.frame(width: 40, height: 40).clipped()
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice?.title ?? "New project…").font(.system(size: 14, weight: .semibold))
                    Text(choice?.project?
                        .membershipLabel ??
                        "Starts with an empty Cast & World. Adapters from the library can be added.")
                        .font(.system(size: 12.5)).foregroundStyle(StudioStyle.supportingText)
                }
                Spacer()
                if let choice {
                    Text(tag(for: choice)).font(.system(size: 12)).foregroundStyle(StudioStyle.supportingText)
                }
            }.padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
                .background(selected ? StudioStyle.canvas : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(
                    selected ? InstantPrint.developer : .secondary.opacity(0.4),
                    lineWidth: selected ? 2 : 1
                ) }
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            .help(choice?.url.path ?? "Choose a folder for your new project")
    }

    private func tag(for choice: Destination) -> String {
        if choice.id == session.production?.directory.standardizedFileURL { return "Current project" }
        if let date = choice.lastOpened { return "Last opened " + date.formatted(.dateTime.day().month(.abbreviated)) }
        if choices.contains(where: { $0.id != choice.id && $0.title == choice.title }) {
            return RecentProjects.parentLabel(choice.url.path)
        }
        return ""
    }

    private func castStrip(_ choice: Destination) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("\(trimmedName.isEmpty ? "This scene" : trimmedName) can use").fontWeight(.semibold)
                Text("· from \(choice.title)").foregroundStyle(StudioStyle.supportingText)
            }
            if let project = choice.project, !project.assets.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(project.assets) { asset in
                            VStack(alignment: .leading, spacing: 2) {
                                Group {
                                    if let url = asset.pictures.first
                                        .flatMap({ try? $0.source(in: project.directory) }) {
                                        PhotoView(url: url, fill: true)
                                    } else { Rectangle().strokeBorder(
                                        InstantPrint.rule,
                                        style: .init(lineWidth: 1, dash: [3])
                                    ) }
                                }.frame(width: 92, height: 58).clipped()
                                Text(asset.title).fontWeight(.semibold).lineLimit(1)
                                Text(asset.kindLabel).foregroundStyle(InstantPrint.inkSecondary).lineLimit(1)
                            }
                            .font(.system(size: 11.5)).foregroundStyle(InstantPrint.ink)
                            .padding(4).frame(width: 100, alignment: .leading).background(InstantPrint.paper)
                        }
                    }.padding(.vertical, 1)
                }
            } else {
                Text("Add people, outfits, items, places or styles in Cast & World as you plan.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }

    private func loadChoices() {
        choices = []
        if let project = session.production {
            add(.init(
                url: project.directory, project: project, casts: project.reusableCasts(),
                thumbnail: project.representativePicture()
            ))
        }
        for entry in session.recents.entries {
            guard let url = try? resolveRecent(entry.bookmark),
                  !choices.contains(where: { $0.id == url.standardizedFileURL }),
                  let choice = try? readProduction(url, lastOpened: entry.lastOpened) else { continue }
            choices.append(choice)
        }
        if let newProject { add(.init(url: newProject, project: nil)) }
        if directory == nil { directory = choices.first?.id }
        editingName = true
    }

    private func readProduction(_ url: URL, lastOpened: Date? = nil) throws -> Destination {
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let project = try ProductionProject.open(at: url)
            if scoped { grants.append(url) }
            return Destination(
                url: url,
                project: project,
                casts: project.reusableCasts(),
                lastOpened: lastOpened,
                thumbnail: project.representativePicture()
            )
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private func chooseFolder() {
        guard let url = ProjectAccess.chooseFolder(prompt: "Use project") else { return }
        do { try add(readProduction(url)) } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func add(_ choice: Destination) {
        choices.removeAll { $0.id == choice.id }
        choices.append(choice)
        directory = choice.id
    }
}
