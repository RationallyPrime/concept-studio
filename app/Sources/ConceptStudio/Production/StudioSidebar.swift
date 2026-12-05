import SwiftUI

struct StudioSidebar: View {
    let session: StudioSession
    @State private var showingLegacyImport = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("ConceptStudio").font(.system(size: 15.5, weight: .bold)).foregroundStyle(InstantPrint.frameText)
                .padding(.leading, 96).frame(height: 38)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle()).gesture(WindowDragGesture())
            Rectangle().fill(InstantPrint.frameRule).frame(height: 1).padding(.trailing, 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    sidebarHeading("Make a scene", bottom: 3)
                    if let production = session.production {
                        workspaceButton("Production", symbol: "house", workspace: .production(production.id)) {
                            session.selectProduction()
                        }
                        workspaceButton("Cast & World", symbol: "person.2", workspace: .castWorld(production.id)) {
                            session.selectCast()
                        }
                        Button { showingLegacyImport = true } label: {
                            sidebarAction("Copy from adapter folder…", symbol: "square.and.arrow.down")
                        }.buttonStyle(.plain)
                        sidebarHeading("Scenes", bottom: 2).padding(.top, 8)
                        ForEach(production.scenes) { scene in
                            Button { session.openScene(scene.id) } label: {
                                sidebarAction(
                                    session.selectedSceneID == scene.id ? session.sceneShots?.currentScene?
                                        .name ?? scene.name : scene.name,
                                    symbol: session.selectedSceneID == scene.id
                                        ? "chevron.down" : "chevron.right"
                                )
                            }.buttonStyle(.plain)
                            if session.selectedSceneID == scene.id {
                                workspaceButton(
                                    "Shots",
                                    symbol: "film",
                                    workspace: .sceneShots(production.id, scene.id)
                                ) {
                                    session.openScene(scene.id)
                                }.padding(.leading, 12)
                                workspaceButton(
                                    "Edit",
                                    symbol: "scissors",
                                    workspace: .sceneEdit(production.id, scene.id)
                                ) {
                                    session.openScene(scene.id, edit: true)
                                }.padding(.leading, 12)
                            }
                        }
                    }
                    Button { session.showingNewScene = true } label: {
                        sidebarAction("New scene…", symbol: "plus")
                    }.buttonStyle(.plain)
                    Divider()
                    sidebarHeading("Train an adapter", bottom: 3).padding(.top, 6)
                    workspaceButton("Adapter library", symbol: "books.vertical", workspace: .adapterLibrary) {
                        session.selectAdapterLibrary()
                    }
                    AdapterProgressLinks(session: session) { entry in
                        workspaceButton(entry.name, symbol: "photo.stack", workspace: .adapter(entry.id)) {
                            session.openAdapter(entry.id)
                        }
                        if entry.id == session.adapterID {
                            adapterJourney
                        }
                    }
                    if session.project != nil, session.adapterID == nil {
                        adapterJourney
                    }
                    Button {
                        if let url = ProjectAccess.chooseNewProject(name: "Untitled Adapter") {
                            session.createProject(at: url, keepProduction: true)
                        }
                    } label: { sidebarAction("New adapter…", symbol: "plus") }.buttonStyle(.plain)
                }.padding(.vertical, 8)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            Rectangle().fill(InstantPrint.frameRule).frame(height: 1).padding(.trailing, 1)
            VStack(alignment: .leading, spacing: 2) {
                SettingsLink { sidebarAction("Settings", symbol: "gearshape") }
                    .buttonStyle(.plain)
                    .help("Accounts and settings (⌘,)")
                Button { session.requestClose() } label: {
                    sidebarAction(
                        session.demoMode ? "Leave the demo" : "Close project",
                        symbol: "rectangle.portrait.and.arrow.right"
                    )
                }
                .buttonStyle(.plain)
                .help(session.demoMode ? "Return to the Welcome screen (⇧⌘W)" : "Close this project (⇧⌘W)")
            }
            .padding(.vertical, 10)
        }
        .frame(width: 220)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(InstantPrint.frame)
        .sheet(isPresented: $showingLegacyImport) { LegacyProductionImportSheet(session: session) }
    }

    private var adapterJourney: some View {
        VStack(alignment: .leading, spacing: 2) {
            stepList(compact: true)
            legacyMaterial
        }.padding(.leading, 8)
    }

    private var legacyMaterial: some View {
        VStack(alignment: .leading, spacing: 2) {
            sidebarHeading("Adapter folder material", bottom: 3)
            workspaceButton("References", symbol: "square.stack", workspace: .references) {
                guard session.flushShots() else { return }
                session.workspace = .references
            }
            workspaceButton("Shots", symbol: "film", workspace: .shots) {
                guard session.flushShots(), session.adapterShots != nil else { return }
                session.workspace = .shots
            }
            workspaceButton("Cockpit", symbol: "movieclapper", workspace: .cockpit) {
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

    private func workspaceButton(
        _ title: String, symbol: String, workspace: StudioWorkspace, action: @escaping () -> Void
    ) -> some View {
        let selected = session.workspace == workspace
        return Button(action: action) {
            sidebarAction(title, symbol: symbol, selected: selected)
                .background(selected ? InstantPrint.selectedStep : Color.clear)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sidebarAction(_ title: String, symbol: String, selected: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 16, weight: .light)).frame(width: 26)
            Text(title).font(.system(size: 14))
        }
        .foregroundStyle(selected ? Color.white : InstantPrint.frameItem)
        .padding(.leading, 24)
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func stepList(compact: Bool) -> some View {
        let hasConcepts = session.project?.job.concepts.isEmpty != true
        return VStack(alignment: .leading, spacing: 0) {
            stepGroup(
                "Prepare training data",
                session.journeySteps.filter { $0.rawValue < 3 },
                top: compact ? 10 : 22,
                compact: compact
            )
            if hasConcepts {
                stepGroup(
                    "Write captions",
                    Array(StudioStep.allCases.dropFirst(3).prefix(3)),
                    top: compact ? 12 : 36,
                    compact: compact
                )
            }
            stepGroup(
                "Train your model",
                hasConcepts ? [.pods, .training, .monitor] : [.pods],
                top: compact ? 12 : 36,
                compact: compact
            )
        }
        .padding(.bottom, compact ? 4 : 16)
    }

    private func stepGroup(_ title: String, _ steps: [StudioStep], top: CGFloat, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 1 : 2) {
            sidebarHeading(title, bottom: compact ? 3 : 10)
            ForEach(steps) { step in stepRow(step, height: compact ? 33 : 44) }
        }
        .padding(.top, top)
    }

    private func sidebarHeading(_ title: String, bottom: CGFloat) -> some View {
        Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(InstantPrint.frameMuted)
            .padding(.leading, 23).padding(.bottom, bottom)
            .accessibilityAddTraits(.isHeader)
    }

    private func stepRow(_ step: StudioStep, height: CGFloat) -> some View {
        let selected = session.workspace.isTraining && (session.step ?? .images) == step
        return Button { session.showTraining(step) } label: {
            HStack(spacing: 14) {
                Image(systemName: step.symbol).font(.system(size: 18, weight: .light)).frame(width: 26)
                Text(step.title).font(.system(size: 15))
            }
            .foregroundStyle(selected ? Color.white : InstantPrint.frameItem)
            .padding(.leading, 14)
            .frame(width: 197, height: height, alignment: .leading)
            .background { if selected { RoundedRectangle(cornerRadius: 8).fill(InstantPrint.selectedStep) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 10)
        .overlay(alignment: .leading) {
            if selected { UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3)
                .fill(InstantPrint.developer).frame(width: 8, height: height)
            }
        }
        .accessibilityLabel("\(step.title), step \(step.rawValue + 1) of \(StudioStep.allCases.count)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(step.title) (⌘\(step.rawValue + 1))")
    }
}
