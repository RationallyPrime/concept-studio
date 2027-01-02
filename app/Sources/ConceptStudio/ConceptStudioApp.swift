import AppKit
import ConceptCore
import ShotsMedia
import SwiftUI

/// Headless commands exit before telemetry, session construction and the SwiftUI lifecycle.
@main
enum ConceptStudioLaunch {
    @MainActor
    static func main() async {
        let arguments = CommandLine.arguments.dropFirst()
        OutsideEdit.isOutside = ["production", "caption", "mcp"].contains(arguments.first)
        if arguments.first == "production" {
            do {
                try await print(ProductionCommand.run(Array(arguments.dropFirst())))
                return
            } catch {
                FileHandle.standardError.write(Data((StudioSession.describe(error) + "\n").utf8))
                exit(1)
            }
        }
        if arguments.first == "caption" {
            do {
                try await print(CaptionCommand.run(Array(arguments.dropFirst())))
                return
            } catch {
                FileHandle.standardError.write(Data((StudioSession.describe(error) + "\n").utf8))
                exit(1)
            }
        }
        if arguments.first == "mcp" {
            do {
                let connector = StudioConnector(recents: RecentProjects(preferences: .standard))
                if arguments.contains("--list-tools") {
                    try await print(connector.packageTools())
                } else if arguments.contains("--check") {
                    try await print(connector.setupReport(app: nil))
                } else {
                    try await connector.serve()
                }
                return
            } catch {
                FileHandle.standardError.write(Data((StudioSession.describe(error) + "\n").utf8))
                exit(1)
            }
        }
        if arguments.first == "--shots-commands" {
            exit(ShotsCommandFile.run(Array(arguments.dropFirst())))
        }
        if arguments.contains("--shots-self-test") {
            let code = await ShotsSelfTest.run()
            exit(code)
        }
        StudioTelemetry.shared.launch()
        DevTrace.shared.start()
        ConceptStudioApp.main()
    }
}

struct ConceptStudioApp: App {
    @State private var session: StudioSession = {
        let session = StudioSession(
            preferences: .standard, secrets: KeychainStore(), computeURL: ComputeStore.defaultURL
        )
        session.filmSharing.present = { await FilmLabQuestion.review($0) }
        session.compute.presentLicenceNotice = { await ModelLicenceNotice.review($0) }
        session.compute.presentRefPackEndpointNotice = { await ModelLicenceNotice.reviewRefPackEndpoint() }
        session.compute.confirmRefPackStop = { [weak session] warning in
            await session?.ask(.checkRefPackStop(warning)) == .confirm
        }
        return session
    }()

    @State private var showNewHub = false
    @FocusedValue(\.captionSaveAction) private var captionSaveAction
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("ConceptStudio", id: "studio") {
            StudioRootView(session: session).disclosureGroupStyle(StudioDisclosureStyle()).onAppear {
                delegate.showStudioWindow = { openWindow(id: "studio") }
                delegate.attach(session)
                session.openToAIApps()
            }
            .task { await session.collectServerlessRenders() }
            .sheet(isPresented: $showNewHub) { NewHubProjectSheet(session: session) }
            .sheet(
                isPresented: Binding(
                    get: { session.showsBeforeYouStart }, set: { _ in }
                ),
                // macOS refuses to quit an app whose window still carries a sheet.
                onDismiss: { if session.leavingFirstLaunch { NSApplication.shared.terminate(nil) } },
                content: {
                    BeforeYouStartSheet(telemetry: session.telemetry) { session.leavingFirstLaunch = true }
                        .interactiveDismissDisabled()
                }
            )
        }
        .defaultSize(width: 1240, height: 820)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New scene…") { session.showingNewScene = true }
                    .keyboardShortcut("n")
                Button("New film…") {
                    if let url = ProjectAccess.chooseNewProject(name: "Untitled Film", kind: .production) {
                        session.createProduction(at: url)
                    }
                }
                Button("New adapter…") {
                    if let url = ProjectAccess
                        .chooseNewProject() { session.createProject(at: url, keepProduction: true) }
                }
                Button("New adapter from Hugging Face dataset…") { showNewHub = true }
                    .disabled(session.busy)
                Button("Open project…") {
                    if let url = ProjectAccess.chooseFolder(prompt: "Open project") { session.openProject(url: url) }
                }
                .keyboardShortcut("o")
                Menu("Open Recent") {
                    ForEach(session.recentPaths.prefix(15), id: \.self) { path in
                        Button(RecentProjects.menuLabel(path, among: session.recentPaths)) {
                            session.openRecent(path)
                        }
                        .help(path)
                    }
                }
                .disabled(session.recentPaths.isEmpty || session.busy)
                Divider()
                Button("Try the demo") { session.useDemo() }
                    .disabled(session.busy || session.hasStoppableCloudWork || session.gpu.isBusy)
            }
            CommandGroup(replacing: .saveItem) {
                Button(captionSaveAction == nil ? "Save project" : "Save caption") {
                    if let captionSaveAction { captionSaveAction.save() } else { session.saveProject() }
                }.keyboardShortcut("s")
                    .disabled(captionSaveAction?.disabled ?? (!session.hasOpenFolder || session.busy))
                Button("Close project") { session.requestClose() }
                    .keyboardShortcut("w", modifiers: [.command, .shift])
                    .disabled(!session.hasOpenFolder)
            }
            AppUpdateCommands()
            JourneyCommands(session: session)
            ShotsUndoCommands(session: session)
            SearchCommands()
            CommandGroup(replacing: .help) {
                Button("ConceptStudio Help") { openWindow(id: "help") }
                    .keyboardShortcut("?", modifiers: .command)
                Button("Help for This Screen") { ManualWindow.shared.show(session.screenHelp.anchor) }
                    .keyboardShortcut("/", modifiers: [.command, .option])
                Divider()
                ProblemReportCommands()
            }
        }
        Settings { StudioSettingsView(session: session).disclosureGroupStyle(StudioDisclosureStyle()) }
        Window("ConceptStudio Help", id: "help") {
            StudioHelpView().disclosureGroupStyle(StudioDisclosureStyle()).tint(StudioStyle.accent)
                // Studio can reopen with only Help showing.
                .onAppear { delegate.showStudioWindow = { openWindow(id: "studio") } }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ComputeWindowFooter(session: session, context: "Help") { openWindow(id: "studio") }
                }
        }
        .defaultSize(width: 780, height: 720)
    }
}

@MainActor
extension StudioSession {
    var showsBeforeYouStart: Bool {
        !telemetry.hasAcceptedTerms && !leavingFirstLaunch
    }

    func next() {
        goForward()
    }

    var journeySteps: [StudioStep] {
        if project?.job.concepts.isEmpty == true { return [.images, .concepts, .pods] }
        return StudioStep.allCases.filter { $0 != .mapping || project?.job.requiresLocatorMapping != false }
    }

    var previousStep: StudioStep? {
        let current = step ?? .images
        return journeySteps.last { $0.rawValue < current.rawValue }
    }

    var nextStep: StudioStep? {
        let current = step ?? .images
        return journeySteps.first { $0.rawValue > current.rawValue }
    }

    func goBack() {
        if let earlier = previousStep { step = earlier }
    }

    func goForward() {
        if let later = nextStep { step = later }
    }
}

/// Go menu: Back and Next through the journey, and a direct shortcut to each screen.
struct JourneyCommands: Commands {
    let session: StudioSession

    var body: some Commands {
        CommandMenu("Go") {
            // The actions read the step when pressed, not when the menu body was last evaluated.
            Button("Back") { session.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(session.project == nil || !session.workspace.isTraining || session.previousStep == nil)
            Button("Next") { session.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(session.project == nil || !session.workspace.isTraining || session.nextStep == nil)
            Divider()
            Button("Production") { session.selectProduction() }
                .keyboardShortcut("1", modifiers: [.option, .command]).disabled(session.production == nil)
            Button("Cast & World") { session.selectCast() }
                .keyboardShortcut("2", modifiers: [.option, .command]).disabled(session.production == nil)
            Button("Scene Shots") {
                if let id = session.selectedSceneID { session.openScene(id) }
            }.keyboardShortcut("3", modifiers: [.option, .command]).disabled(session.selectedSceneID == nil)
            Button("Scene Edit") {
                if let id = session.selectedSceneID { session.openScene(id, edit: true) }
            }.keyboardShortcut("4", modifiers: [.option, .command]).disabled(session.selectedSceneID == nil)
            Button("Screenplay") { session.selectScreenplay() }
                .keyboardShortcut("5", modifiers: [.option, .command]).disabled(!session.screenplay.isPresent)
            Button("Shots") { session.showShots() }.keyboardShortcut("0", modifiers: .command)
                .disabled(!session.canShowShots)
            Button("Training workspace") { session.showTraining() }.disabled(session.project == nil)
            Button("Adapter library") { session.selectAdapterLibrary() }
            Button("Budgets for AI apps…") { session.agentBudgets.isPresented = true }
            Divider()
            ForEach(session.journeySteps) { step in
                let button = Button(step.title) { session.showTraining(step) }
                    .disabled(!session.workspace.isTraining || session.project == nil)
                button.keyboardShortcut(KeyEquivalent(Character("\(step.rawValue + 1)")), modifiers: .command)
            }
        }
    }
}
