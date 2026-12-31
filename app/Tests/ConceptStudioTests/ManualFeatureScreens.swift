import AppKit
import ConceptCore
@testable import ConceptStudio
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

/// The figures that need a film further along than the practice project. Most work on a copy of it.
/// Snapshot the editable film before adding any preview-only services or weights.
extension PreviewRenderTests {
    func featureScreens(sample: URL, output: URL, folder: URL) async throws {
        try await newFilmScreen(output, folder: folder)
        let root = folder.appendingPathComponent("Features/City Lights")
        try FileManager.default.createDirectory(
            at: root.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: sample, to: root)
        var project = try ProductionProject.open(at: root)
        let script = ScreenplayTests.fixture.deletingLastPathComponent().appending(path: "City Lights.fountain")
        try FileManager.default.copyItem(at: script, to: root.appendingPathComponent(script.lastPathComponent))
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        try await reviewCutScreen(session, project, output)
        let reviews = try #require(try project.editorialReview(for: project.storyboard[0]))
        try FileManager.default.copyItem(
            at: project.directory.appendingPathComponent("City Lights.fountain"),
            to: sample.appendingPathComponent("City Lights.fountain")
        )
        try ProductionProject.open(at: sample).saveEditorialReview(reviews, for: project.storyboard[0])
        try await screenplayFigure(session, project, output)
        try await finishScreens(session, project: project, output: output)
        try await castScreens(session, &project, output)
        try await sequenceScreen(&project, output: output)
        let other = folder.appendingPathComponent("Tokens")
        try FileManager.default.copyItem(at: sample, to: other)
        var tokens = try ProductionProject.open(at: other)
        try await tokenScreen(session, &tokens, output: output)
    }

    private func newFilmScreen(_ output: URL, folder: URL) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let sheet = NewSceneSheet(
            session: makeTestSession(preferences: preferences), name: "Night market",
            newProject: folder.appendingPathComponent("City Lights"), start: SceneStart(shape: .landscape)
        )
        try await captureWindow(output, "new-film", sheet, width: 720, height: 650)
    }

    private func reviewCutScreen(
        _ session: StudioSession, _ project: ProductionProject, _ output: URL
    ) async throws {
        session.production = project
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        let baseline = try EditorialReviewBaseline.capture(edit: edit, cut: cut, scene: scene)
        func note(
            _ ordinal: Int, _ shotName: String, title: String, body: String,
            alternative: (EditorialReviewBaseline.PlacementSnapshot) throws -> EditorialAlternative
        ) throws -> EditorialReviewNote {
            let place = try #require(baseline.placements.first { $0.shotName == shotName })
            return try EditorialReviewNote(
                id: UUID(), ordinal: ordinal, title: title, body: body,
                placementID: place.placementID, shotID: place.shotID, expectedTakeID: place.takeID,
                timelineStartFrame: place.timelineStartFrame,
                timelineEndFrameExclusive: place.timelineEndFrameExclusive,
                contextBeforeFrames: 24, contextAfterFrames: 24,
                sourceStartFrame: place.inFrame, sourceEndFrameExclusive: place.outFrameExclusive,
                alternatives: [alternative(place)], decision: .pending, baselineRevision: baseline.revision
            )
        }
        let notes = try [
            note(1, "Arrival", title: "Come closer", body: "Her look back is small in the wide framing.") { place in
                let takes = try project.takes(sceneID: scene.id, shotID: place.shotID)
                let closer = try #require(takes.first { $0.id.uuidString != place.takeID })
                return .unusedTake(.init(
                    id: UUID(), label: "Closer framing", shotID: place.shotID, takeID: closer.id,
                    sourceStartFrame: place.inFrame, sourceEndFrameExclusive: place.outFrameExclusive
                ))
            },
            note(2, "Railing", title: "Tighten the insert", body: "Fill the frame with the rail.") { place in
                .cropAudition(.init(
                    id: UUID(), label: "Tighter crop", placementID: place.placementID,
                    sourceStartFrame: place.inFrame, sourceEndFrameExclusive: place.outFrameExclusive,
                    crop: .centered(zoom: 1.4)
                ))
            },
        ]
        try project.saveEditorialReview(EditorialReviewSession(
            sessionID: UUID(), sceneID: scene.id, title: "First cut", summary: "Two notes on the rooftop cut.",
            createdAt: Date(), updatedAt: Date(), baseline: baseline, notes: notes
        ), for: scene.id)
        try await captureWindow(
            output, "review-cut",
            EditorialReviewSheet(session: session, project: project, scene: scene, onClose: {})
        )
    }

    private func castScreens(
        _ session: StudioSession, _ project: inout ProductionProject, _ output: URL
    ) async throws {
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let nora = project.assets[0], jacket = project.assets[1], rooftop = project.assets[3]
        session.production = project
        session.openScene(scene.id, shotID: scene.shots[1].id)
        let store = try #require(session.sceneShots)
        try await captureWindow(output, "scene-cast", SceneCastSheet(
            session: session, project: project, store: store, scene: scene, start: [
                .init(slug: nora.slug), .init(slug: jacket.slug, wornBy: nora.slug), .init(slug: rooftop.slug),
            ]
        ), width: 480, height: 420)

        let library = session.worldLibrary
        try project.saveToWorld([project.entries[0].id], note: "Nora’s first pictures", in: library)
        try project.saveToWorld(
            Set(project.entries.dropFirst().map(\.id)), note: "Two outfits and the rooftop", in: library
        )
        var changed = try #require(project.assets.first { $0.id == nora.id })
        changed.description = "NORA7, dark wavy hair"
        try project.storeAsset(changed)
        session.production = project
        let world = try #require(library.world(project.world.worldID))
        try await captureWindow(output, "world-versions", CastWorldVersions(
            session: session, world: world, membership: project.worldMembership(), finished: {}
        ), width: 480, height: 440)

        let hair = try project.addAppearance(named: "Short hair", copying: nora.id)
        session.production = project
        session.workspace = .production(project.id)
        session.selectCast()
        session.castSelection = hair.id
        try await captureWindow(output, "appearances", StudioRootView(session: session))
        try await voiceScreen(session, &project, role: nora, output)
    }

    private func voiceScreen(
        _ session: StudioSession, _ project: inout ProductionProject, role: ProductionAsset, _ output: URL
    ) async throws {
        let wav = VoiceCastingTests.makeWAV(amplitude: 0, seconds: 3)
        let voice = VoiceCatalog.builtIn[0]
        let saved = try project.saveVoiceAudition(VoiceAuditionResult(
            audioData: wav, sha256: VoiceCastingTests.sha256(wav),
            request: VoiceAuditionRequest(
                provider: voice.provider, voiceID: voice.voiceID,
                lines: ["I thought the city would be louder from up here."],
                direction: "Quiet and surprised. Leave a breath before the last three words."
            ),
            provenance: VoiceAuditionProvenance(
                requestedModel: "example", returnedModel: "example", apiVersion: "example", endpoint: "example"
            ),
            recordedAt: Date(), audioFormat: VoiceWAV.inspect(wav)
        ), for: role.id)
        try project.setChosenVoice(
            VoiceChoice(provider: voice.provider, voiceID: voice.voiceID, chosenAt: Date()), for: role.id
        )
        try project.setApprovedVoicePerformance(saved.id, for: role.id)
        session.production = project
        try await captureWindow(output, "casting-room", VoiceCastingView(
            session: session, project: project, selectedRoleID: .constant(role.id), onClose: {}
        ))
    }

    private func sequenceScreen(_ project: inout ProductionProject, output: URL) async throws {
        let nora = project.assets[0]
        let jacket = try #require(project.assets.first { $0.name == "Leather jacket" })
        for asset in [nora, jacket] {
            _ = try writeTestRefPackBuild(
                in: project.directory, slug: asset.slug, name: asset.title, role: asset.role
            )
        }
        var scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        for index in scene.shots.indices {
            scene.shots[index].frameCount = 124
            scene.shots[index].referenceAssetSlugs = index == 1 ? [jacket.slug, nora.slug] : [nora.slug]
        }
        scene.shots[1].prompt = ShotPrompt(
            text: "<Subject 1> wears the leather jacket from <Picture 1>. "
                + "She pauses by the railing and looks back at the camera.",
            sceneRevision: scene.revision, writtenBy: "manual"
        )
        scene = try saveShots(of: scene, in: &project)
        let arrival = scene.shots[1]
        let plan = try fiveSecondPlan(arrival, [
            .init(slug: jacket.slug, buildID: "build-1", wornBy: nora.slug), .init(slug: nora.slug, buildID: "build-1"),
        ], scene: scene, project: project)
        _ = try fiveSecondPlan(
            scene.shots[2], [.init(slug: nora.slug, buildID: "build-1")], scene: scene, project: project
        )
        try await reviewScreen(project, scene: scene, shot: arrival, plan: plan, output: output)
    }

    private func saveShots(of scene: PrevisScene, in project: inout ProductionProject) throws -> PrevisScene {
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        return try #require(project.scenes.first { $0.id == scene.id })
    }

    private func fiveSecondPlan(
        _ shot: Shot, _ routes: [ShotRoute], scene: PrevisScene, project: ProductionProject
    ) throws -> ShotPlan {
        var plan = ShotPlan(routes: routes, requestedSeconds: 5)
        plan.namedAspect = .landscape
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.6)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        return try project.plan(sceneID: scene.id, shot: shot, scene: scene)
    }

    private func finishScreens(
        _ session: StudioSession, project: ProductionProject, output: URL
    ) async throws {
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let arrival = scene.shots[1]
        let takes = try project.takes(sceneID: scene.id, shotID: arrival.id)
        let take = try #require(takes.last)
        let clip = try #require(take.completedMovie)
        let media = try #require(clip.media)
        let marked = 12 ..< 48
        let mask = try RepairMaskSheet.open(take, sceneID: scene.id, marked: marked, in: project)
        try await captureWindow(output, "repair", RepairMaskSheet(
            project: project, sceneID: scene.id, take: take, takeName: "Take 3",
            movie: project.directory.appendingPathComponent(clip.relativePath), media: media,
            marked: marked, mask: mask
        ), width: 970, height: 760)
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: arrival.id, takeID: take.id))
        let before = try project.edit(for: scene.id)
        var edit = before
        edit.placements[1].outFrameExclusive = 100
        try project.saveEdit(edit, replacing: before, for: scene.id)
        try snapshot(project, "04 Screening", output)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        try await captureWindow(output, "export", SceneExportSheet(
            session: session, cut: cut, mode: .movie, codec: .h264, project: project,
            scene: scene, edit: edit, target: .constant(.noChange), didExport: { _ in }
        ), width: 670, height: 640)
        try await captureWindow(output, "film", FilmSheet(session: session, project: project), width: 940, height: 620)
    }

    private func tokenScreen(
        _ session: StudioSession, _ project: inout ProductionProject, output: URL
    ) async throws {
        let nora = try #require(project.assets.first { $0.name == "NORA7" })
        let jacket = try #require(project.assets.first { $0.name == "Leather jacket" })
        var dressed = try project.addAppearance(named: "Leather jacket", copying: nora.id)
        dressed.pictures = dressed.pictures.filter { $0.name == "rooftop.jpg" }
        try #require(dressed.pictures.count == 1)
        try project.storeAsset(dressed)
        let size = ReferenceTokenCalculator.estimateStill(width: 768, height: 1536)
        let columns = size.refPackWidth / 32, rows = size.refPackTokens / columns
        for asset in [nora, jacket, dressed] {
            _ = try writeTestRefPackBuild(
                in: project.directory, slug: asset.slug, name: asset.title, role: asset.role,
                latentEdge: columns * 2, latentHeight: rows * 2, tokensPerImage: size.refPackTokens
            )
        }
        var scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let action = "pauses by the railing and looks back."
        func shot(_ slugs: [String], _ text: String) -> Shot {
            var shot = scene.shots[1]
            shot.frameCount = 124
            shot.referenceAssetSlugs = slugs
            shot.prompt = ShotPrompt(text: text, sceneRevision: scene.revision, writtenBy: "manual")
            return shot
        }
        let apart = shot(
            [jacket.slug, nora.slug],
            "<Subject 1> wears the leather jacket from <Picture 1>. She " + action
        )
        scene.shots[1] = apart
        scene = try saveShots(of: scene, in: &project)
        let together = shot([dressed.slug], "<Subject 1> " + action)
        let one = try fiveSecondPlan(
            together, [.init(slug: dressed.slug, buildID: "build-1")], scene: scene, project: project
        )
        let two = try fiveSecondPlan(apart, [
            .init(slug: jacket.slug, buildID: "build-1", wornBy: nora.slug), .init(
                slug: nora.slug,
                buildID: "build-1"
            ),
        ], scene: scene, project: project)
        session.production = project
        session.openScene(scene.id, shotID: apart.id)
        let store = try #require(session.sceneShots), film = project
        // The caption says both versions get the same graphics card and time estimate.
        let fits = try [(apart, two), (together, one)].map {
            try #require(NativeH3Shot(shot: $0.0, plan: $0.1, project: film))
        }
        try #require(fits.map(\.referenceTokens) == [1332, 666] && fits[0].referenceSeconds == fits[1].referenceSeconds)
        try await captureWindow(output, "refpack-tokens", VStack(spacing: 0) {
            ForEach([two, one], id: \.routes.count) { plan in
                ShotCastStep(
                    session: session, project: film, store: store,
                    shot: plan == two ? apart : together, plan: .constant(plan),
                    remove: { _ in }
                ).padding(16).frame(height: 520)
                Divider()
            }
        }, width: 1100, height: 1042)
    }

    private func reviewScreen(
        _ project: ProductionProject, scene: PrevisScene, shot: Shot, plan: ShotPlan, output: URL
    ) async throws {
        let profile = try HuggingFaceProfile(data: Data(
            #"{"sub":"example","preferred_username":"your-name","name":"Your name"}"#.utf8
        ), oauth: true)
        let record = HuggingFaceOAuthRecord(
            clientID: "fixture-public-client", profile: profile, tokens: HuggingFaceTokens(
                accessToken: "example", refreshToken: "example",
                expiresAt: huggingFaceTestNow.addingTimeInterval(3600), scopes: Set(HuggingFaceAuthorization.scopes)
            )
        )
        let secrets = try HuggingFaceTestSecrets([
            HuggingFaceSession.oauthAccount: #require(String(bytes: JSONEncoder().encode(record), encoding: .utf8)),
        ])
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            huggingFace: huggingFaceTestConnection(secrets, HuggingFaceAuthFixture()), secrets: secrets,
            computeURL: temporaryTestDirectory().appendingPathComponent("compute.json")
        )
        session.gpu.provider = RunPodProvider(key: "rpa_fixture", transport: FilmAccountFixture())
        try secrets.save("read-only", account: session.gpu.renderTokenKey)
        let sequence = try NativeH3Plan.sequence(
            from: shot, draft: plan, scene: scene, project: project, edit: project.edit(for: scene.id),
            adapterFolder: { _ in throw CancellationError() }
        )
        try #require(sequence.map(\.shot.name) == ["Arrival", "Railing"])
        let finished = try await finishedNativeTake(project, scene: scene, item: sequence[0])
        try #require(sequence[0].canReroll(finished))
        try await captureWindow(output, "render-review", HStack(alignment: .top, spacing: 0) {
            ForEach([2, 0], id: \.self) { selection in
                ServerlessRenderSheet(
                    session: session, project: project, draft: plan, priorTakes: [finished],
                    nativeShot: sequence[0].fit, sequence: sequence, submitNative: { _, _ in },
                    selection: selection, renderRepos: .constant(""), transport: FilmAccountFixture(), onCancel: {},
                    onSubmit: { _, _, _ in }
                )
            }
        }, width: 1080, height: 760)
    }

    private func finishedNativeTake(
        _ project: ProductionProject, scene: PrevisScene, item: NativeH3Plan
    ) async throws -> TakeRecord {
        var take = try await project.freezeTake(
            scene: scene, shot: item.shot, plan: item.plan, catalog: .bundled(),
            adapterFolder: { _ in throw CancellationError() }
        )
        try item.fit.prepare(&take)
        let source = try #require(try project.takes(sceneID: scene.id, shotID: item.shot.id).first)
        let output = try #require(source.outputs.first)
        let folder = try project.takeFolder(sceneID: scene.id, shotID: item.shot.id, id: take.id)
            .appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("take.mp4")
        try FileManager.default.copyItem(at: project.directory.appendingPathComponent(output.relativePath), to: movie)
        take.outputs = try [TakeOutput(
            server: output.server, role: .playable,
            relativePath: ComputeJobRequest.relative(movie, within: project.directory), format: output.format,
            byteCount: output.byteCount, digest: output.digest, downloadedAt: Date(), media: output.media
        )]
        take.execution.state = .done
        try project.saveTake(take, sceneID: scene.id)
        return try project.attempt(take, sceneID: scene.id)
    }
}
