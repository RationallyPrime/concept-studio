import AppKit
import ConceptCore
@testable import ConceptStudio
import PrevisCore
import SwiftUI
import Testing

private struct ChatGPTPreviewWire: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        guard request.url?.absoluteString == "https://api.openai.com/v1/models" else {
            throw StudioError.message("Only the synthetic model catalog is available in previews.")
        }
        return HTTPResponse(status: 200, body: Data("""
        {"models":[
          {"slug":"example-vision","display_name":"Example vision model","visibility":"list"},
          {"slug":"example-fast","display_name":"Example fast model","visibility":"list"}
        ]}
        """.utf8))
    }
}

@Suite(
    "offscreen app previews",
    .enabled(if: ProcessInfo.processInfo.environment["CONCEPTSTUDIO_RENDER_PREVIEWS"] == "1")
)
@MainActor
struct PreviewRenderTests {
    private let sizes: [(String, CGSize)] = [
        ("minimum", CGSize(width: 980, height: 680)),
        ("default", CGSize(width: 1240, height: 820)),
    ]

    @Test func renderActualScreens() async throws {
        let output = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["CONCEPTSTUDIO_PREVIEW_OUTPUT"]
                ?? "/tmp/conceptstudio-offscreen-previews",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let filter = Set((ProcessInfo.processInfo.environment["CONCEPTSTUDIO_PREVIEW_SCREENS"] ?? "")
            .split(separator: ",").map(String.init))
        let suite = "ConceptStudio.previews." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let demoDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: demoDirectory) }
        let session = makeTestSession(preferences: preferences, demoDirectory: demoDirectory)
        session.recentPaths = []
        session.demoMode = true
        session.gpu = makeIsolatedWorkspace(demoMode: true, preferences: preferences)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let originalAppearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = originalAppearance }
        var captures: [[String: String]] = []
        await prewarmPreviewGarden()
        try await captureWelcome(session: session, output: output, filter: filter, captures: &captures)
        session.useDemo()
        await session.task?.value
        #expect(session.errorMessage == nil)
        #expect(session.demoMode)
        let projectDirectory = try #require(session.project?.directory)
        #expect(projectDirectory.standardizedFileURL == demoDirectory.standardizedFileURL)
        session.gpu = makeIsolatedWorkspace(demoMode: true, preferences: preferences)
        await prewarmThumbnails(session.project?.images.map(\.url) ?? [])
        for step in StudioStep.allCases {
            if step == .review {
                session.caption()
                await session.task?.value
            }
            if step == .pods { await session.gpu.refreshOffers() }
            if step == .training {
                session.gpu.gpuCount = 2
                await session.gpu.rent()
                await session.gpu.refresh()
            }
            if step == .monitor {
                await session.gpu.train(datasetRepo: session.repoID)
                for _ in 0 ..< 4 {
                    await session.gpu.refresh()
                }
            }
            session.step = step
            let name = step == .pods ? "gpu" : String(describing: step)
            try await capture(
                name,
                view: StudioRootView(session: session),
                output: output,
                filter: filter,
                captures: &captures
            )
            try await captureStates(of: step, session: session, output: output, filter: filter, captures: &captures)
        }
        try await captureShots(session: session, output: output, filter: filter, captures: &captures)
        try await captureAdvancedModes(session: session, output: output, filter: filter, captures: &captures)
        try await captureAuxiliaryScreens(session: session, output: output, filter: filter, captures: &captures)
        try await captureUpscale(session: session, output: output, filter: filter, captures: &captures)
        try await captureFollowupScreens(session: session, output: output, filter: filter, captures: &captures)
        try await captureNewHelpAndTraining(
            preferences: preferences, output: output, filter: filter, captures: &captures
        )
        await session.gpu.stopEverything()
        #expect(!session.gpu.hasRunningPod)
        try await captureChatGPT(
            project: session.project,
            preferences: preferences,
            output: output,
            filter: filter,
            captures: &captures
        )
        try writeManifest(captures, to: output)
        print("OFFSCREEN PREVIEWS: \(output.path) (\(captures.count) PNGs)")
    }

    private func prewarmPreviewGarden() async {
        if let garden = Bundle.module.url(forResource: "Demo", withExtension: nil)?
            .appendingPathComponent("images/window.jpg") {
            await prewarmThumbnails([garden])
        }
    }

    private func captureShots(
        session: StudioSession, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        let previousStore = session.shots, previousWorkspace = session.workspace
        defer { session.shots = previousStore; session.workspace = previousWorkspace }
        let catalog = try ContentCatalog.bundled()
        session.workspace = .shots
        for (name, document) in [
            ("shots-empty", ShotsDocument(version: ShotsDocument.currentVersion, scenes: [])),
            ("shots-sample", ShotsSamples.twoPersonWalk()),
        ] {
            session.shots = ShotsStore(catalog: catalog, document: document, saveURL: nil)
            try await capture(
                name, view: StudioRootView(session: session), output: output, filter: filter, captures: &captures
            )
        }
        try await captureShotInspectors(
            session: session,
            catalog: catalog,
            output: output,
            filter: filter,
            captures: &captures
        )
        try await captureShotsStates(
            session: session, catalog: catalog, output: output, filter: filter, captures: &captures
        )
    }

    /// Extra states of a journey screen: a prefilled suggestion, a multi-selection, a running computer, tabs.
    private func captureStates(
        of step: StudioStep, session: StudioSession, output: URL, filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        let root = StudioRootView(session: session)
        switch step {
        case .images:
            session.preferences.set(false, forKey: "studio.trainingExplanationExpanded")
            try await capture("images-collapsed", view: root, output: output, filter: filter, captures: &captures)
            let images = session.project?.images ?? []
            session.project?.images = []
            try await capture("images-empty", view: root, output: output, filter: filter, captures: &captures)
            session.project?.images = images
            session.preferences.set(true, forKey: "studio.trainingExplanationExpanded")
        case .mapping:
            try await captureMappingStates(session: session, output: output, filter: filter, captures: &captures)
        case .captioning:
            let images = session.project?.images ?? []
            session.project?.images = []
            try await capture("captioning-empty", view: root, output: output, filter: filter, captures: &captures)
            session.project?.images = images
            session.project?.images[0].status = .failed
            session.project?.images[0]
                .notes = ["Simulated connection failure. Check the provider in Settings and retry."]
            try await capture("captioning-failed", view: root, output: output, filter: filter, captures: &captures)
            session.project?.images = images
        case .review:
            let ids = session.project?.images.map(\.id) ?? []
            session.reviewSelection = Set(ids.prefix(2))
            try await capture("review-several", view: root, output: output, filter: filter, captures: &captures)
            try reviewCompState(session)
            try await capture(
                "review-comp", view: root, output: output, filter: filter, captures: &captures,
                renderSizes: [
                    ("comp", CGSize(width: 1536, height: 1024)),
                    ("default", CGSize(width: 1240, height: 820)),
                ]
            )
            session.reviewSelection = Set(ids.prefix(1))
        case .training:
            session.step = .pods
            try await capture("gpu-running", view: root, output: output, filter: filter, captures: &captures)
        case .monitor:
            for tab in [MonitorTab.tensorBoard, .log, .results, .runs] {
                session.monitorTab = tab
                let name = "monitor-" + [
                    MonitorTab.log: "log", .tensorBoard: "tensorboard", .results: "results", .runs: "runs",
                ][tab]!
                try await capture(name, view: root, output: output, filter: filter, captures: &captures)
            }
            session.monitorTab = .progress
        default:
            return
        }
    }

    private func captureAuxiliaryScreens(
        session: StudioSession, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        try await captureGlossaryPopovers(
            preferences: session.preferences, output: output, filter: filter, captures: &captures
        )
        try await capture(
            "concept-editor", view: ConceptEditor(session: session, existing: session.project?.job.concepts.first),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("sheet", CGSize(width: 660, height: 650))]
        )
        try await capture(
            "settings",
            view: StudioSettingsView(session: session),
            output: output,
            filter: filter,
            captures: &captures
        )
        if let image = session.project?.images.first {
            try await capture(
                "crop-editor", view: MediaEditorView(session: session, media: image),
                output: output, filter: filter, captures: &captures,
                renderSizes: [("sheet", CGSize(width: 720, height: 660))]
            )
        }
        if filter.isEmpty || filter.contains("video-editor") {
            let directory = temporaryTestDirectory("video-editor-preview")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let clip = directory.appendingPathComponent("synthetic-motion.mp4")
            try await MediaFixtures.video(
                at: clip, times: (0 ..< 49).map { Double($0) / 24 }, width: 512, height: 288
            )
            try await capture(
                "video-editor", view: MediaEditorView(session: session, media: ProjectImage(url: clip)),
                output: output, filter: filter, captures: &captures,
                renderSizes: [("sheet", CGSize(width: 720, height: 660))], settleFor: .seconds(1)
            )
        }
        let results: [(String, TrainingResult.State?)] = [
            ("result-pending", .pending),
            ("result-pushed", .pushed(repo: "your-name/nora7-lora")),
            ("result-saved", .saved(folder: "/Users/you/NORA7 project/results/concept-0123456789ab")),
        ]
        for (name, state) in results {
            try await capture(
                name,
                view: TrainingResultSection(state: state, busy: false) {}.padding(24)
                    .frame(maxHeight: .infinity, alignment: .top),
                output: output, filter: filter, captures: &captures,
                renderSizes: [("section", CGSize(width: 760, height: 240))]
            )
        }
    }

    private func captureNewHelpAndTraining(
        preferences: UserDefaults, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        preferences.set(GlossaryReadingLevel.plain.rawValue, forKey: "studio.glossaryReadingLevel")
        try await capture(
            "help", view: StudioHelpView().defaultAppStorage(preferences),
            output: output, filter: filter, captures: &captures,
            renderSizes: [
                ("minimum", CGSize(width: 640, height: 480)),
                ("default", CGSize(width: 780, height: 720)),
            ]
        )
        try await capture(
            "help-credits", view: StudioHelpView(page: .credits).defaultAppStorage(preferences),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("minimum", CGSize(width: 640, height: 480)), ("default", CGSize(width: 780, height: 720))]
        )
        preferences.set(GlossaryReadingLevel.technical.rawValue, forKey: "studio.glossaryReadingLevel")
        try await capture(
            "help-technical", view: StudioHelpView().defaultAppStorage(preferences),
            output: output, filter: filter, captures: &captures,
            renderSizes: [
                ("minimum", CGSize(width: 640, height: 480)),
                ("default", CGSize(width: 780, height: 720)),
            ]
        )
        try await capture(
            "glossary-technical", view: StudioDefinitionView(term: .alpha).defaultAppStorage(preferences),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("popover-content", CGSize(width: 430, height: 440))]
        )
        preferences.set(GlossaryReadingLevel.plain.rawValue, forKey: "studio.glossaryReadingLevel")
        let workspace = makeIsolatedWorkspace(demoMode: true, preferences: preferences)
        workspace.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        workspace.profile = "h3-still"
        try await capture(
            "advanced-training", view: ScrollView { AdvancedTrainingControls(workspace: workspace).padding(24) },
            output: output, filter: filter, captures: &captures,
            renderSizes: [
                ("minimum", CGSize(width: 720, height: 600)),
                ("default", CGSize(width: 950, height: 750)),
            ]
        )
    }

    func prewarmThumbnails(_ urls: [URL]) async {
        for url in urls {
            for pixels in PhotoThumbnails.buckets {
                _ = await PhotoThumbnails.load(PhotoThumbnails.Key(url: url, pixels: pixels))
            }
        }
    }

    private func captureChatGPT(
        project: StudioProject?, preferences: UserDefaults, output: URL, filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        guard filter.isEmpty || filter.contains(where: { $0.hasPrefix("chatgpt-") }) else { return }
        let state = ChatGPTSavedState(hostID: "urn:uuid:preview-only", registrations: [
            ChatGPTRegistration(
                clientID: "oaiapp_preview_account", subject: "preview-only", email: "preview@example.invalid",
                tokens: ChatGPTTokens(
                    accessToken: "synthetic-preview-access", refreshToken: "synthetic-preview-refresh",
                    idToken: "synthetic-preview-identity", scopes: [ChatGPTAuth.directScope],
                    expiresAt: Date.distantFuture, nonce: "preview-only"
                )
            ),
        ])
        let data = try JSONEncoder().encode(state)
        let accounts = ChatGPTAccounts(
            preferences: preferences, transport: ChatGPTPreviewWire(),
            loadCredentials: { data }, saveCredentials: { _ in },
            openBrowser: { _ in throw StudioError.message("Browser sign-in is disabled in previews.") }
        )
        let session = makeTestSession(preferences: preferences, chatGPT: accounts)
        session.gpu = makeIsolatedWorkspace(demoMode: true, preferences: preferences)
        session.project = project
        session.step = .captioning
        session.endpointKind = "openai"
        session.modelName = "example-vision"
        session.openAIUsesChatGPT = true
        // Render the actual account section without Settings' unrelated API-key status reads.
        try await capture(
            "chatgpt-sign-in", view: ChatGPTSettingsSection(session: session).padding(24)
                .frame(maxHeight: .infinity, alignment: .top),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("section", CGSize(width: 700, height: 300))]
        )
        await accounts.load()
        await accounts.refreshModels()
        #expect(accounts.availableModels.count == 2)
        try await capture(
            "chatgpt-captioning",
            view: StudioRootView(session: session),
            output: output,
            filter: filter,
            captures: &captures
        )
        await accounts.cancelAndWait()
    }

    private func writeManifest(_ captures: [[String: String]], to output: URL) throws {
        var metadata: [String: Any] = [
            "method": "NSHostingView in a never-shown NSWindow; offscreen cacheDisplay, no desktop screenshot",
            "fixtures": "Actual DemoProject, demo model actions and DemoGPUProvider; isolated UserDefaults. "
                + "ChatGPT captures use a synthetic account/model catalog and injected credentials/HTTP/browser seams.",
            "appearance": "Light/dark scheme with simulated controlActiveState.key; no key window or activation",
            "limits": "Content only; native sidebar vibrancy may differ from a visible window. "
                + "Concept editor and trained-model result sections are standalone content. "
                + "Shots inspector-column and export captures are standalone content at the inspector's widths. "
                + "Window alerts (close, quit, discard, budget prompts) are not drawn offscreen. "
                + "No titlebar, input, focus, VoiceOver or live-service proof.",
            "captures": captures,
        ]
        let scales = Set(captures.compactMap { $0["pixel_scale"].flatMap(Int.init) })
        if scales.count == 1, let scale = scales.first { metadata["pixel_scale"] = scale }
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("render-manifest.json"))
    }

    func capture(
        _ name: String, view: some View, output: URL, filter: Set<String>, captures: inout [[String: String]],
        renderSizes: [(String, CGSize)]? = nil, settleFor: Duration = .milliseconds(40)
    ) async throws {
        guard filter.isEmpty || filter.contains(name) else { return }
        for (theme, scheme, appearanceName) in [
            ("light", ColorScheme.light, NSAppearance.Name.aqua),
            ("dark", ColorScheme.dark, NSAppearance.Name.darkAqua),
        ] {
            for (sizeName, size) in renderSizes ?? sizes {
                let content = view
                    .disclosureGroupStyle(StudioDisclosureStyle())
                    .environment(\.colorScheme, scheme)
                    .environment(\.controlActiveState, .key)
                    .environment(\.locale, Locale(identifier: "en_US"))
                    .frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor))
                let appearance = try #require(NSAppearance(named: appearanceName))
                NSApplication.shared.appearance = appearance
                let host = NSHostingView(rootView: content)
                host.appearance = appearance
                host.frame = CGRect(origin: .zero, size: size)
                let window = NSWindow(
                    contentRect: CGRect(origin: .zero, size: size),
                    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
                )
                window.isReleasedWhenClosed = false
                window.appearance = appearance
                window.contentView = host
                defer {
                    window.contentView = nil
                    window.delegate = nil
                    window.close()
                }
                host.layoutSubtreeIfNeeded()
                await Task.yield()
                try await Task.sleep(for: settleFor)
                var bitmap: NSBitmapImageRep?
                appearance.performAsCurrentDrawingAppearance {
                    host.layoutSubtreeIfNeeded()
                    bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)
                    if let bitmap { host.cacheDisplay(in: host.bounds, to: bitmap) }
                }
                let image = try #require(bitmap)
                let scale = max(1, Int(window.backingScaleFactor.rounded()))
                #expect(!window.isVisible)
                #expect(image.pixelsWide == Int(size.width) * scale)
                #expect(image.pixelsHigh == Int(size.height) * scale)
                let png = try #require(image.representation(using: .png, properties: [:]))
                let filename = "\(name)-\(theme)-\(sizeName).png"
                try png.write(to: output.appendingPathComponent(filename))
                captures.append([
                    "screen": name, "theme": theme, "size": sizeName, "file": filename,
                    "pixel_scale": String(scale),
                    "width": String(image.pixelsWide), "height": String(image.pixelsHigh),
                ])
            }
        }
    }
}

extension PreviewRenderTests {
    private func captureGlossaryPopovers(
        preferences: UserDefaults, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        preferences.set(GlossaryReadingLevel.plain.rawValue, forKey: "studio.glossaryReadingLevel")
        try await capture(
            "glossary-definition",
            view: StudioDefinitionView(term: .conceptBoundary).defaultAppStorage(preferences),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("popover-content", CGSize(width: 430, height: 440))]
        )
        try await capture(
            "glossary-popover-plain",
            view: StudioDefinitionView(term: .conceptBoundary).defaultAppStorage(preferences),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("popover", CGSize(width: 430, height: 440))]
        )
        preferences.set(GlossaryReadingLevel.technical.rawValue, forKey: "studio.glossaryReadingLevel")
        try await capture(
            "glossary-popover-technical",
            view: StudioDefinitionView(term: .conceptBoundary).defaultAppStorage(preferences),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("popover", CGSize(width: 430, height: 440))]
        )
        preferences.set(GlossaryReadingLevel.plain.rawValue, forKey: "studio.glossaryReadingLevel")
        try await capture(
            "definitions-popover",
            view: StudioDefinitionsList(terms: StudioStep.training.definitionTerms),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("popover", CGSize(width: 420, height: 480))]
        )
    }

    private func captureWelcome(
        session: StudioSession, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        try await capture(
            "welcome", view: StudioRootView(session: session),
            output: output, filter: filter, captures: &captures
        )
    }

    /// The Upscale sheet, and the Images screen with one upscaled result waiting beside its original. The
    /// "result" is a copy of the demo photo: layout evidence, not an upscale.
    private func captureUpscale(
        session: StudioSession, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        try await capture(
            "upscale-sheet", view: UpscaleSheet(session: session, selection: Set(session.upscaleSuggestions)),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("sheet", CGSize(width: 620, height: 780))]
        )
        guard let project = session.project, let image = project.images.first,
              filter.isEmpty || filter.contains("images-upscale-review") else { return }
        let pending = PendingUpscale(
            sourceID: image.id, resultPath: "upscaled/preview/u0001.jpg", model: .standard, shortSide: 1024,
            created: Date()
        )
        let result = pending.resultURL(in: project.directory)
        try FileManager.default.createDirectory(
            at: result.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? FileManager.default.copyItem(at: image.url, to: result)
        session.project?.mediaState.pendingUpscales = [pending]
        defer { session.project?.mediaState.pendingUpscales = [] }
        let step = session.step
        session.step = .images
        defer { session.step = step }
        await prewarmThumbnails([result])
        try await capture(
            "images-upscale-review", view: StudioRootView(session: session),
            output: output, filter: filter, captures: &captures
        )
    }

    /// The approved Review comp's situation: most captions final, a few edited, one flagged by the critic,
    /// three excluded, and the window photo open.
    func reviewCompState(_ session: StudioSession) throws {
        let edited = ["kitchen.jpg", "gym.jpg", "brick-wall.jpg", "bed.jpg"]
        let excluded = ["looking-down.jpg", "eyes-closed.jpg", "smiling.jpg"]
        guard var project = session.project else { return }
        for index in project.images.indices {
            let id = project.images[index].id
            if id == "studio.jpg" {
                project.images[index].status = .rejected
                project.images[index].notes = ["Describes the concept itself: remove curly dark hair."]
            } else if id != "window.jpg", !edited.contains(id) {
                project.images[index].isFinal = true
            }
        }
        project.mediaState.editedCaptions = Set(edited)
        for id in excluded {
            try project.setIncluded(id, false, recordUndo: false)
        }
        session.project = project
        session.reviewSelection = ["window.jpg"]
    }

    private func captureAdvancedModes(
        session: StudioSession, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        let originalMode = session.advancedUser
        let originalStep = session.step
        defer {
            session.advancedUser = originalMode
            session.step = originalStep
        }
        for enabled in [false, true] {
            session.advancedUser = enabled
            let mode = enabled ? "on" : "off"
            try await capture(
                "advanced-\(mode)-settings", view: StudioSettingsView(session: session),
                output: output, filter: filter, captures: &captures,
                renderSizes: [("window", CGSize(width: 700, height: 680))]
            )
            session.step = .concepts
            try await capture(
                "advanced-\(mode)-concepts", view: StudioRootView(session: session),
                output: output, filter: filter, captures: &captures,
                renderSizes: [("window", CGSize(width: 1240, height: 1100))]
            )
            session.step = .training
            try await capture(
                "advanced-\(mode)-training", view: StudioRootView(session: session),
                output: output, filter: filter, captures: &captures
            )
        }
    }
}

private extension PreviewRenderTests {
    func captureShotInspectors(
        session: StudioSession, catalog: ContentCatalog, output: URL,
        filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        let store = ShotsStore(catalog: catalog, document: ShotsSamples.twoPersonWalk(), saveURL: nil)
        session.shots = store
        let scene = try #require(store.currentScene)
        let shot = try #require(store.currentShot)
        let track = try #require(scene.blocking.first?.tracks.first)
        let actorMark = try #require(track.marks.first)
        let cameraMark = try #require(shot.camera.marks.first)
        let selections: [(String, ShotsSelection)] = [
            ("shot", .none), ("entity", .entities([track.entityID])), ("camera", .camera),
            ("actor-mark", .actorMark(track.entityID, actorMark.id)), ("camera-mark", .cameraMark(cameraMark.id)),
        ]
        for (name, selection) in selections {
            store.selection = selection
            try await capture(
                "shots-inspector-\(name)",
                view: StudioRootView(session: session),
                output: output,
                filter: filter,
                captures: &captures
            )
        }
    }
}
