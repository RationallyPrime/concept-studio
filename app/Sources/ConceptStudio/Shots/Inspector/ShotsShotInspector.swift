import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

/// Blockout's SceneInspector/shot notes are adapted to the agreed per-shot notes and H3 compiler seam.
struct ShotsShotInspector: View {
    let store: ShotsStore
    let session: StudioSession
    let shot: Shot
    @State private var promptTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ShotsShotSettings(store: store)
            ShotsSceneEditInspector(store: store, shot: shot)
            ShotsDialogueEditor(store: store, shot: shot).id(ObjectIdentifier(store))
            Divider()
            ShotsPlateSection(store: store, shot: shot, projectDirectory: session.planningDirectory, session: session)
            Divider()
            ShotsReferenceEditor(store: store, shot: shot)
            ShotsShotReferenceSection(store: store, shot: shot, projectDirectory: session.planningDirectory)
            ShotsFightEditor(store: store, shot: shot)
            Divider()
            Text("Guide frames").font(.headline).accessibilityAddTraits(.isHeader)
                .help("These marks add stills to the Blockout export. Choose first and last frame guides in Staging.")
            ForEach(shot.guideFrames, id: \.self) { frame in
                HStack {
                    Text("Frame \(frame)")
                    Spacer()
                    Button("Remove") {
                        store.run(.setGuideFrames(shot.id, shot.guideFrames.filter { $0 != frame }))
                    }.accessibilityLabel("Remove guide frame \(frame)")
                }
            }
            Button("Add guide frame here") { store.addGuideAtPlayhead() }
                .disabled(!store.canAddGuideAtPlayhead)
                .help("Add the playhead's frame as a guide. Move the playhead between the first and last frames first.")
            Divider()
            Text("Shot notes").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Describe what the blocking can't show. The prompt is written from these notes and the blocking.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ShotsTextField(
                title: "Setting and action", text: notes(\.description),
                explanation: "Where the shot happens and what the people do.", multiline: true
            )
            ForEach(store.currentScene?.entities.filter { $0.assetID.hasPrefix("person.") } ?? []) { entity in
                ShotsTextField(title: "\(entity.name) appearance", text: Binding(get: {
                    shot.notes.characters.first { $0.entityID == entity.id }?.appearance ?? ""
                }, set: { appearance in
                    var changed = shot.notes
                    changed.characters.removeAll { $0.entityID == entity.id }
                    if !appearance.isEmpty { changed.characters.append(CharacterNote(
                        entityID: entity.id,
                        appearance: appearance
                    )) }
                    store.run(.setNotes(shot.id, changed), coalescing: true)
                }), explanation: "Clothes, hair and other looks the stand-in figure can't show.", multiline: true)
            }
            ShotsTextField(
                title: "Sound", text: notes(\.sound),
                explanation: "Sounds heard in the shot, such as rain or footsteps.", multiline: true
            )
            ShotsTextField(
                title: "Music", text: notes(\.music),
                explanation: "Soundtrack music, if any. Music playing in the scene, such as a radio, goes under Sound.",
                multiline: true
            )
            Divider()
            Text(shot.model == .ltx25 ? "LTX-2.5 prompt" : "H3 prompt").font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let prompt = shot.prompt {
                Text(prompt.text).font(.callout).textSelection(.enabled)
                if prompt.sceneRevision < (store.currentScene?.revision ?? 0) {
                    Label(
                        "Older than the blocking. Write it again to include the latest changes.",
                        systemImage: "clock.arrow.circlepath"
                    )
                    .shotsAttention()
                }
                ForEach(brokenTagWarnings(for: prompt), id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle").shotsAttention()
                }
            } else {
                Text(
                    shot.model == .ltx25
                        ? "The written description of this shot that the LTX-2.5 video model reads."
                        : "The written description of this shot that the H3 video model reads. "
                        + "It goes in the shot package."
                )
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button(writePromptTitle) { writePrompt() }
                .disabled(promptTask != nil)
                .help("Write the prompt from the blocking and notes with your shot prompt model.")
            if promptTask != nil {
                ProgressView("Writing prompt…")
                Button("Cancel") { promptTask?.cancel() }.accessibilityLabel("Cancel writing the prompt")
            }
        }
        .onDisappear { promptTask?.cancel() }
        .onChange(of: shot.id) { _, _ in promptTask?.cancel() }
    }

    private func notes(_ key: WritableKeyPath<ShotNotes, String>) -> Binding<String> {
        Binding(get: { shot.notes[keyPath: key] }, set: { value in
            var changed = shot.notes
            changed[keyPath: key] = value
            store.run(.setNotes(shot.id, changed), coalescing: true)
        })
    }

    private func promptContext(for scene: PrevisScene, shot: Shot) throws
        -> (scene: PrevisScene, references: ShotReferenceMap?) {
        try Self.promptContext(for: scene, shot: shot, store: store, session: session)
    }

    @MainActor
    static func promptContext(
        for scene: PrevisScene,
        shot: Shot,
        store: ShotsStore,
        session: StudioSession
    ) throws -> (scene: PrevisScene, references: ShotReferenceMap?) {
        if store === session.sceneShots, let project = session.production {
            return try project.renderContext(
                scene: scene,
                shot: shot,
                plan: project.plan(sceneID: scene.id, shot: shot, scene: scene)
            )
        }
        guard let directory = session.planningDirectory else { return (scene, nil) }
        let map = ReferenceAssetCatalog.resolve(
            scene: scene, shot: shot, in: ReferenceAssetCatalog.folder(inProject: directory)
        )
        return (scene, map.isEmpty ? nil : map)
    }

    private var writePromptTitle: String {
        switch (shot.model, shot.prompt == nil) {
        case (.ltx25, true): "Write LTX-2.5 prompt"
        case (.ltx25, false): "Write LTX-2.5 prompt again"
        case (.h3, true): "Write H3 prompt"
        case (.h3, false): "Write H3 prompt again"
        }
    }

    private func brokenTagWarnings(for prompt: ShotPrompt) -> [String] {
        if shot.model == .ltx25 {
            return ShotPromptCompiler.ltxProblems(in: prompt.text)
        }
        guard let scene = store.currentScene else { return [] }
        do {
            let context = try promptContext(for: scene, shot: shot)
            return ShotPromptCompiler.referenceTagProblems(prompt, referenceMap: context.references)
        } catch { return [error.localizedDescription] }
    }

    @MainActor
    static func promptFacts(
        for scene: PrevisScene,
        shot target: Shot,
        catalog: ContentCatalog,
        store: ShotsStore,
        session: StudioSession
    ) throws -> PromptFacts {
        if target.model == .ltx25 {
            if store === session.sceneShots, let project = session.production {
                let plan = try project.plan(sceneID: scene.id, shot: target, scene: scene)
                let triggers = project.adapterTriggers(for: plan, library: session.adapterLibrary)
                return try project.ltxPromptFacts(
                    scene: scene, shot: target, plan: plan, catalog: catalog, adapterTriggers: triggers
                )
            }
            let context = try promptContext(for: scene, shot: target, store: store, session: session)
            let keys = ShotPlan.suggested(for: target, in: scene).ltxKeyframeMode
            return try ShotPromptCompiler.facts(
                scene: context.scene,
                shotID: target.id,
                catalog: catalog,
                referenceMap: context.references,
                keys: keys
            )
        }
        let context = try promptContext(for: scene, shot: target, store: store, session: session)
        return try ShotPromptCompiler.facts(
            scene: context.scene, shotID: target.id, catalog: catalog, referenceMap: context.references
        )
    }

    @MainActor
    @discardableResult
    static func writePrompt(
        store: ShotsStore,
        session: StudioSession,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async -> Bool {
        do {
            try await ShotsPromptAction.write(
                store: store,
                facts: { scene, shotID, catalog in
                    guard let target = scene.shots.first(where: { $0.id == shotID }) else {
                        throw ShotsEditingError.missing("shot")
                    }
                    return try promptFacts(for: scene, shot: target, catalog: catalog, store: store, session: session)
                },
                writer: { facts in
                    // Blockout in an adapter project has no film around it.
                    guard store === session.sceneShots, let project = session.production,
                          let scene = store.currentScene,
                          let shot = store.currentShot else {
                        return try await session.writeShotPrompt(facts, transport: transport)
                    }
                    let around = try await session.shotPromptFacts(
                        about: FactPlace(scene: scene.id, shot: shot.id),
                        in: FilmFacts(project: project, openScene: scene)
                    )
                    return try await session.writeShotPrompt(
                        facts, knowing: around, film: project, transport: transport
                    )
                }
            )
            return true
        } catch is CancellationError {
            // Cancellation intentionally leaves the previous prompt and edits intact.
            return false
        } catch {
            if Task.isCancelled { return false }
            store.onError?(StudioError.message(StudioSession.describePromptError(error)))
            return false
        }
    }

    private func writePrompt() {
        guard promptTask == nil else { return }
        let model = shot.model
        promptTask = Task { @MainActor in
            defer { promptTask = nil }
            if await Self.writePrompt(store: store, session: session) {
                AccessibilityNotification.Announcement(
                    model == .ltx25 ? "LTX-2.5 prompt written." : "H3 prompt written."
                ).post()
            }
        }
    }
}
