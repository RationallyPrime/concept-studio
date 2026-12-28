import PrevisCore
import SwiftUI

struct SceneDurationLabel: PreferenceKey {
    static let defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) {
        value = nextValue() ?? value
    }
}

struct StudioSidebar: View {
    let session: StudioSession
    static let sceneWidth: CGFloat = 252
    var editDuration: String?
    @State private var showFolderMaterial = false

    private var journey: Bool {
        session.project != nil && (session.workspace.isTraining ||
            [.cockpit, .shots].contains(session.workspace))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    heading("Project")
                    projectSwitcher
                    if let project = session.production {
                        row("Production", "house", selected: session.workspace == .production(project.id)) {
                            session.selectProduction()
                        }
                        row(
                            "Cast & World",
                            "person.2",
                            detail: "\(project.assets.count)",
                            selected: session.workspace == .castWorld(project.id)
                        ) { session.selectCast() }
                        if session.screenplay.isPresent {
                            row(
                                "Screenplay", "doc.plaintext", selected: session.workspace == .screenplay(project.id)
                            ) { session.selectScreenplay() }
                        }
                        if journey {
                            row("Scenes", "film", detail: "\(project.scenes.count)") { session.selectProduction() }
                        } else {
                            sceneHeading
                            ForEach(project.scenes) { scene in
                                SidebarScene(
                                    session: session,
                                    project: project,
                                    scene: session.sceneStores[scene.id]?.currentScene ?? scene,
                                    editDuration: editDuration
                                )
                            }
                        }
                    } else if !journey {
                        sceneHeading
                    }
                    if !session.workspace.isOpenScene { trainingLinks }
                }.padding(.horizontal, 10).padding(.top, 14)
            }
            Spacer(minLength: 0)
            SettingsLink { SidebarLabel(title: "Settings", symbol: "gearshape") }
                .buttonStyle(.plain).help("Accounts and settings (⌘,)")
                .padding(.horizontal, 10).padding(.vertical, 10)
        }
        .frame(width: session.workspace.isOpenScene ? Self.sceneWidth : 212).foregroundStyle(InstantPrint.frameItem)
        .background(InstantPrint.frame).environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var trainingLinks: some View {
        Divider().padding(.vertical, 9)
        HStack(spacing: 4) {
            libraryMenu
            Spacer(minLength: 0)
            if journey { Text("⌘1–⌘9").font(.caption2).foregroundStyle(InstantPrint.frameMuted) }
        }.padding(.horizontal, 10)
        if journey, let project = session.project {
            HStack(spacing: 6) {
                if let concept = project.job.concepts.first {
                    SidebarTrigger(name: concept.trigger)
                    Text(concept.classNoun).font(.caption)
                } else {
                    Text(project.directory.lastPathComponent).font(.headline)
                }
            }.padding(.horizontal, 10).padding(.vertical, 5)
            journeySteps
            DisclosureGroup("Adapter folder material", isExpanded: $showFolderMaterial) {
                folderMaterial
            }.font(.caption).padding(.horizontal, 10).padding(.top, 7)
        } else {
            AdapterProgressLinks(session: session) { entry in
                SidebarAdapter(session: session, entry: entry)
            }
            if session.adapterID == nil, let project = session.project {
                row(
                    project.job.concepts.first?.trigger ?? project.directory.lastPathComponent,
                    "photo.stack",
                    detail: session.step?.title ?? ""
                ) { session.showTraining() }
            }
            row("New adapter…", "plus") { newAdapter() }
        }
    }

    private var projectSwitcher: some View {
        Menu {
            Button("Open a folder…") {
                if let url = ProjectAccess.chooseFolder(prompt: "Open project") { session.openProject(url: url) }
            }
            Menu("Open Recent") {
                ForEach(session.recentPaths, id: \.self) { path in
                    Button(RecentProjects.menuLabel(path, among: session.recentPaths)) { session.openRecent(path) }
                }
            }.disabled(session.recentPaths.isEmpty)
            Button("New production…") {
                if let url = ProjectAccess.chooseNewProject(name: "Untitled Production", kind: .production) {
                    session.createProduction(at: url)
                }
            }
            Button("New scene…") { session.showingNewScene = true }
            if session.production != nil {
                Button("Add screenplay…") { session.chooseScreenplay() }
                    .disabled(session.production?.isWritable != true)
            }
            if session.hasOpenFolder {
                Divider()
                Button(session.demoMode ? "Leave the demo" : "Close project") { session.requestClose() }
            }
        } label: {
            HStack(spacing: 5) {
                Text(session.production?.name ?? "Choose project").font(.system(size: 15, weight: .bold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9))
            }.frame(height: 30)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10).accessibilityLabel("Switch project")
    }

    private var sceneHeading: some View {
        HStack {
            heading("Scenes")
            Spacer()
            Button { session.showingNewScene = true } label: { Image(systemName: "plus") }
                .buttonStyle(.plain).help("New scene…").accessibilityLabel("New scene")
        }.padding(.trailing, 8).padding(.top, 10)
    }

    private var libraryMenu: some View {
        Menu {
            Button("Adapter library") { session.selectAdapterLibrary() }
            Button("New adapter…") { newAdapter() }
        } label: {
            Text("Train an adapter").font(.system(size: 12, weight: .medium)).foregroundStyle(InstantPrint.frameMuted)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("Train an adapter, library and new adapter")
        .help("Open the adapter library or start an adapter")
    }

    private func newAdapter() {
        if let url = ProjectAccess.chooseNewProject(name: "Untitled Adapter") {
            session.createProject(at: url, keepProduction: true)
        }
    }

    private var folderMaterial: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Shots", "film", selected: session.workspace == .shots) {
                guard session.flushShots(), session.adapterShots != nil else { return }
                session.workspace = .shots
            }
            if session.showsCockpit {
                row("Cockpit", "movieclapper", selected: session.workspace == .cockpit) {
                    guard session.flushShots(), let project = session.project else { return }
                    if session.cockpit == nil {
                        session.cockpit = H3CockpitRun(
                            project: project.directory, preferences: session.preferences, demo: session.demoMode
                        )
                    }
                    session.workspace = .cockpit
                }
            }
        }
    }

    private var journeySteps: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(session.journeySteps) { step in
                switch step {
                case .images: heading("Prepare training data").padding(.top, 5)
                case .captioning: heading("Write captions").padding(.top, 5)
                case .pods: heading("Train your model").padding(.top, 5)
                default: EmptyView()
                }
                let selected = session.workspace.isTraining && (session.step ?? .images) == step
                row(
                    step == .pods ? "GPU pods" : step.title,
                    step.symbol,
                    detail: mark(for: step, selected: selected),
                    selected: selected,
                    height: 28
                ) { session.showTraining(step) }
                    .help("\(step.title) (⌘\(step.rawValue + 1))" +
                        ([.pods, .monitor].contains(step) ? " · Opens Compute for this adapter" : ""))
            }
        }
    }

    private func mark(for step: StudioStep, selected: Bool) -> String {
        if [.pods, .monitor].contains(step) { return "↗" }
        guard let project = session.project else { return "" }
        let total = project.images.count
        let completed: Int
        switch step {
        case .review: completed = project.images.count(where: \.isFinal)
        case .mapping: completed = total - session.unmappedCount
        case .captioning: completed = project.images.count { !$0.caption.isEmpty }
        case .images: return selected ? "\(total)" : total > 0 ? "✓" : ""
        case .concepts: return project.job.concepts.isEmpty ? "" : "✓"
        case .publish: return session.projectState.datasetRevision.isEmpty ? "" : "✓"
        default: return ""
        }
        return selected ? "\(completed)/\(total)" : total > 0 && completed == total ? "✓" : ""
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(InstantPrint.frameMuted)
            .padding(.horizontal, 10).accessibilityAddTraits(.isHeader)
    }

    private func row(
        _ title: String,
        _ symbol: String,
        detail: String = "",
        selected: Bool = false,
        height: CGFloat = 32,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            SidebarLabel(title: title, symbol: symbol, detail: detail, selected: selected, height: height)
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarScene: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let editDuration: String?
    @State private var summary: SceneRowSummary?

    var body: some View {
        let shots = session.workspace == .sceneShots(project.id, scene.id)
        let edit = session.workspace == .sceneEdit(project.id, scene.id)
        VStack(alignment: .leading, spacing: 0) {
            Button { session.openScene(scene.id) } label: {
                SidebarLabel(
                    title: scene.name,
                    symbol: "film",
                    detail: shots || edit ? "" :
                        summary?.countLabel ?? "\(scene.shots.count) shots"
                )
            }
            if shots || edit {
                ForEach(scene.shots) { shot in
                    shotRow(shot)
                }
                Button { session.newProductionShot(in: scene.id) } label: {
                    SidebarLabel(title: "New shot", symbol: "plus", height: 30)
                }.disabled(session.sceneShots?.isReadOnly == true).padding(.leading, 16)
                Divider().padding(.leading, 22).padding(.vertical, 5)
                Button { session.openScene(scene.id, edit: true) } label: {
                    SidebarLabel(
                        title: "Edit",
                        symbol: "timeline.selection",
                        detail: (edit ? editDuration : nil) ?? summary?.durationLabel ?? "",
                        selected: edit,
                        height: 30
                    )
                }.padding(.leading, 16)
            }
        }.buttonStyle(.plain)
            .task(id: shots || edit ? savedShotIDs : []) {
                guard shots || edit else { return }
                refreshMarks()
            }
            .onChange(of: session.compute.jobs.records.map(\.id)) { _, _ in
                if shots || edit { refreshMarks() }
            }
            .task(id: RowInput(scene: scene, expanded: shots || edit)) {
                let result = try? await project.sceneRowSummary(scene, includeDuration: shots || edit)
                if !Task.isCancelled { summary = result }
            }
    }

    @State private var shotsWithTakes: Set<ShotID> = []

    private var savedShotIDs: [ShotID] {
        project.scenes.first { $0.id == scene.id }?.shots.map(\.id) ?? []
    }

    private func refreshMarks() {
        do {
            shotsWithTakes = try Set(savedShotIDs.filter {
                try !project.takeIDs(sceneID: scene.id, shotID: $0).isEmpty
            })
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    @ViewBuilder private func shotRow(_ shot: Shot) -> some View {
        let expanded = session.showsSteps(for: shot.id, in: scene.id)
        Button { session.openScene(scene.id, shotID: shot.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: "video").frame(width: 17)
                Text(shot.name).lineLimit(1)
                Spacer()
                Image(systemName: shotsWithTakes.contains(shot.id) ? "circle.fill" : "circle")
                    .font(.system(size: 8)).foregroundStyle(InstantPrint.frameMuted)
            }
            .padding(.horizontal, 10).frame(height: 30).contentShape(Rectangle())
        }
        .accessibilityLabel(shot.name)
        .accessibilityValue(shotsWithTakes.contains(shot.id) ? "Has takes" : "No takes")
        .padding(.leading, 16)
        if expanded {
            ForEach(ShotStep.allCases, id: \.self) { step in
                let selected = step == session.shotStep && !session.editingBlockout
                Button { session.showShotStep(step) } label: {
                    HStack(spacing: 8) {
                        Text(String(step.rawValue)).font(.caption.bold())
                            .frame(width: 19, height: 19)
                            .background(InstantPrint.frameRule, in: Circle())
                        Text(step.title)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).frame(height: 30)
                    .background(selected ? InstantPrint.selectedStep : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("\(step.rawValue) \(step.title)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .padding(.leading, 35)
            }
        }
    }

    private struct RowInput: Equatable {
        let scene: PrevisScene
        let expanded: Bool
    }
}

private struct SidebarLabel: View {
    let title: String
    let symbol: String
    var detail = ""
    var selected = false
    var height: CGFloat = 32

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).frame(width: 17)
            Text(title).lineLimit(1)
            Spacer(minLength: 0)
            Text(detail).font(.system(size: 11.5)).foregroundStyle(InstantPrint.frameMuted)
        }
        .font(.system(size: 13.5)).padding(.horizontal, 10).frame(height: height)
        .background(selected ? InstantPrint.selectedStep : .clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }
}

private struct SidebarTrigger: View {
    let name: String
    var body: some View {
        Text(name).font(InstantPrint.display(size: 13)).lineLimit(1)
            .foregroundStyle(InstantPrint.ink).padding(.horizontal, 5).padding(.vertical, 1)
            .background(InstantPrint.triggerMark, in: RoundedRectangle(cornerRadius: 3))
    }
}

private struct SidebarAdapter: View {
    let session: StudioSession
    let entry: AdapterLibrary.Entry
    @State private var summary: AdapterDisplaySummary?

    var body: some View {
        Button { session.openAdapter(entry.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    if let trigger = summary?.trigger { SidebarTrigger(name: trigger) } else {
                        Text(entry.name).font(.headline).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(stepDetail).font(.system(size: 11.5)).lineLimit(1)
                }
                GeometryReader { box in
                    Capsule().fill(InstantPrint.frameRule).overlay(alignment: .leading) {
                        Capsule().fill(InstantPrint.developer).frame(width: box.size.width * progress)
                    }
                }.frame(height: 3)
            }.padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .task(id: entry.id) {
                guard let folder = try? session.adapterLibrary.resolve(entry.id) else { return }
                summary = try? await AdapterDisplaySummary(directory: folder)
            }
    }

    private var stepDetail: String {
        guard let summary else { return entry.lastStep.title }
        if entry.lastStep == .review { return "Review · \(summary.finalCount)/\(summary.count)" }
        if entry.lastStep == .images { return "Images · \(summary.count)" }
        return entry.lastStep.title
    }

    private var progress: CGFloat {
        if entry.lastStep == .review, let summary, summary.count > 0 {
            return CGFloat(summary.finalCount) / CGFloat(summary.count)
        }
        return CGFloat(entry.lastStep.rawValue + 1) / CGFloat(StudioStep.allCases.count)
    }
}
