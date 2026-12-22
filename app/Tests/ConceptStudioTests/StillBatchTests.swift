import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Cast & World pictures")
struct StillBatchTests {
    let quote = ProductionOperationQuote(podID: "localfixture", lease: UUID(), hourlyRate: 2.4, budget: 3)

    private func fitting(_ root: URL) throws -> (ProductionProject, StillDraft) {
        var project = try ProductionProject.create(at: root)
        _ = try project.createScene(named: "Window")
        var draft = StillDraft(prompt: "The wearer turns towards the window.", width: 64, height: 64)
        for (index, role) in [ReferenceAssetRole.character, .outfit, .location].enumerated() {
            var asset = project.newAsset(name: ["Ava", "Suit", "Room"][index], role: role)
            asset.description = "Keep the appearance of \(asset.name)."
            try project.storeAsset(asset)
            _ = try writeTestRefPackBuild(
                in: root, slug: asset.slug, name: asset.name, role: role, buildID: "one",
                imageCount: 3 - index, includeAudio: index == 0, seedByte: UInt8(index + 1)
            )
            draft.routes.append(ShotRoute(slug: asset.slug, buildID: "one", wornBy: index == 1 ? "ava" : nil))
        }
        return (project, draft)
    }

    @Test func aPictureDressesPeopleTheWayAShotDoes() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, draft) = try fitting(root)
        var ava = try #require(project.assets.first { $0.slug == "ava" })
        ava.wears = ["suit"]
        try project.storeAsset(ava)
        draft.dress(in: project)
        #expect(draft.routes.map(\.slug) == ["ava", "suit", "room"])

        // Taking Ava out takes off the suit nobody asked for on its own.
        var without = draft
        without.remove(ava, in: project)
        #expect(without.routes.map(\.slug) == ["room"])

        var guest = project.newAsset(name: "Guest", role: .character)
        guest.wears = ["suit"]
        try project.storeAsset(guest)
        _ = try writeTestRefPackBuild(
            in: root, slug: guest.slug, name: guest.name, role: .character, buildID: "one",
            imageCount: 1, includeAudio: false, seedByte: 9
        )
        draft.routes.append(ShotRoute(slug: guest.slug, buildID: "one"))
        draft.dress(in: project)
        #expect { try draft.freeze(in: project, quote: quote) } throws: {
            $0.localizedDescription.contains("Ava and Guest both wear Suit")
        }
    }

    private func files(_ batch: StillBatch) -> [CockpitComfyMovie] {
        batch.seeds.indices.map {
            CockpitComfyMovie(filename: "still-\(batch.id.uuidString)_\($0).png", subfolder: "", type: "output")
        }
    }

    private func picture(_ byte: UInt8, width: Int = 64, height: Int = 64) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: CGFloat(byte) / 255, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try MediaEditor.png(#require(context.makeImage()))
    }

    @Test func freezeFourEditOneApproveAndReopen() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, draft) = try fitting(root)
        var batch = try draft.freeze(in: project, quote: quote)
        #expect(Set(batch.seeds).count == 4)
        #expect(batch.prompt.contains("<Subject 1> wears the outfit in <Picture 4> and <Picture 5>."))
        #expect(batch.prompt.contains("Keep the appearance of Room."))
        let original = batch
        let artifacts = files(batch)
        try await batch.collect(files: artifacts, in: project) { file, url in
            let index = try #require(artifacts.firstIndex(of: file))
            try picture(UInt8(40 * index)).write(to: url)
        }
        try project.saveStills(batch)
        let saved = try ProductionProject.open(at: root)
        #expect(try saved.stillGallery() == [batch])
        let third = batch.pictures[2]
        #expect(try Data(contentsOf: third.file(in: saved)) == picture(80))
        var edit = StillDraft(prompt: "Move the chair.", width: 64, height: 64, original: third, count: 1)
        var edited = try edit.freeze(in: saved, quote: quote)
        #expect(edited.input?.digest == third.sha256 && edited.parent == third)
        #expect(edited.routes == draft.routes && edited.prompt == "Move the chair.")
        #expect(try edited.graph()["original"] != nil)
        let outputs = files(edited)
        try await edited.collect(files: outputs, in: saved) { _, url in try picture(254).write(to: url) }
        try saved.saveStills(edited)
        let chosen = try #require(edited.pictures.first)
        let scene = try #require(saved.scenes.first)
        let shot = try #require(scene.shots.first)
        try saved.setFirstFrame(chosen, scene: scene, shot: shot, reuseCast: false)
        let reopened = try ProductionProject.open(at: root)
        let plan = try reopened.plan(sceneID: scene.id, shot: shot)
        #expect(plan.routes.isEmpty)
        guard case let .picture(path) = plan.source(for: .first) else {
            Issue.record("The approved edit was not saved as the first frame.")
            return
        }
        #expect(try RunArtifacts.sha256(of: root.appendingPathComponent(path)) == chosen.sha256)
        #expect(try reopened.stillGallery().count == 2)
        #expect(try reopened.stillBatch(original.id).pictures[2] == third)
        var ltx = scene
        ltx.shots[0].setRenderModel(.ltx25)
        #expect(throws: StudioError.self) {
            try reopened.setFirstFrame(third, scene: ltx, shot: ltx.shots[0], reuseCast: true)
        }
        try reopened.setFirstFrame(third, scene: ltx, shot: ltx.shots[0], reuseCast: false)
        let guided = try reopened.plan(sceneID: ltx.id, shot: ltx.shots[0], scene: ltx)
        #expect(guided.routes.isEmpty && guided.source(for: .first) != .none)
        try reopened.setFirstFrame(third, scene: scene, shot: shot, reuseCast: true)
        let reused = try reopened.plan(sceneID: scene.id, shot: shot)
        #expect(reused.routes == draft.routes && reused.outfit(wornBy: "ava") == "suit")
        #expect(reused.source(for: .last) == .none)
        try picture(0).write(to: third.file(in: reopened))
        edit.prompt = "Change one thing."
        #expect(throws: StudioError.self) { try edit.freeze(in: reopened, quote: quote) }
    }

    @Test func eitherBuildOfTheSameAssetFreezesItsOwnPictures() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, draft) = try fitting(root)
        _ = try writeTestRefPackBuild(
            in: root, slug: "ava", name: "Ava", role: .character, buildID: "two", imageCount: 1, seedByte: 9
        )
        let choices = project.refPackBuilds(slug: "ava").map(\.buildDirectory.lastPathComponent)
        #expect(Set(choices) == ["one", "two"])
        let first = try draft.freeze(in: project, quote: quote)
        draft.routes[0].buildID = "two"
        let second = try draft.freeze(in: project, quote: quote)
        #expect(first.input?.digest != second.input?.digest)
        #expect(second.prompt.contains("<Subject 1> wears the outfit in <Picture 2> and <Picture 3>."))
        draft.routes[0].buildID = "one"
        #expect(try draft.freeze(in: project, quote: quote).input?.digest == first.input?.digest)
    }

    @Test func pictureInputsReusePublishedVisualPinsAndExcludeTheVoice() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, draft) = try fitting(root)
        let hub = RefPackTestHub()
        let records = project.refPacksPendingPublication(for: draft.routes)
        let pins = try await RefPackPublishing.publish(
            records,
            owner: "artist",
            client: HubClient(token: "write", transport: hub)
        )
        #expect(hub.uploads == 4 && pins.count == 4)
        let person = try #require(project.refPackBuilds(slug: "ava").first)
        let voice = try #require(person.publishedOrigin(.refpackAudio))
        let first = try draft.freeze(in: project, quote: quote)
        let second = try draft.freeze(in: project, quote: quote)
        #expect(first.input?.digest == second.input?.digest)
        let sources = try #require(first.input?.hubSources)
        #expect(Set(sources.map(\.sha256)) == Set(pins.filter { $0 != voice }.map(\.sha256)))
        #expect(Set(first.input?.bundleLayout?.parts.values.map(\.digest) ?? []) == Set(sources.map(\.sha256)))
        let video = try project.freezeRoutes(draft.routes, adapterFolder: { _ in throw CancellationError() })
        #expect(video.first?.hubSources?.contains(voice) == true)
        #expect(hub.uploads == 4 && hub.commitCount == 1)
    }

    @Test func invalidCastAndWrongOutputsFailBeforeApproval() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, draft) = try fitting(root)
        var batch = try draft.freeze(in: project, quote: quote)
        draft.routes.removeFirst()
        #expect(throws: StudioError.self) { try draft.freeze(in: project, quote: quote) }
        let voice = project.newAsset(name: "Voice", role: .audio)
        try project.storeAsset(voice)
        _ = try writeTestRefPackBuild(
            in: root, slug: voice.slug, name: voice.name, role: .audio, imageCount: 0, includeAudio: true
        )
        draft.routes = [ShotRoute(slug: voice.slug, buildID: "build-1")]
        #expect(throws: StudioError.self) { try draft.freeze(in: project, quote: quote) }
        let partial = Array(files(batch).dropLast())
        await #expect(throws: StudioError.self) {
            try await batch
                .collect(files: partial, in: project) { _, _ in Issue.record("Incomplete output downloaded") }
        }
        #expect(batch.pictures.isEmpty && batch.completedAt == nil)
    }

    @MainActor @Test func sheetSelectsARealBatchThenStartsTheShotOnItsEdit() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, _) = try fitting(root)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let chat = ChatGPTAccounts(
            preferences: preferences.defaults, transport: RunNameTestTransport(),
            loadCredentials: { nil }, saveCredentials: { _ in }
        )
        let session = StudioSession(
            preferences: preferences.defaults, chatGPT: chat, secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.production = project
        var submissions = [StillBatch]()
        let sheet = StillSheet(session: session, project: project, quote: { quote }, submit: { original in
            var batch = original
            let outputs = files(batch)
            try await batch.collect(files: outputs, in: project) { file, url in
                let order = try #require(outputs.firstIndex(of: file))
                let content = try picture(
                    original.parent == nil ? UInt8(order * 40) : 254, width: original.width, height: original.height
                )
                try content.write(to: url)
            }
            try project.saveStills(batch)
            submissions.append(batch)
        })
        let controls = ShotControls(content: sheet)
        defer { controls.close() }
        for asset in project.assets {
            try await controls.press(asset.name)
        }
        try await controls.write("A walk to the window.", in: "Picture direction")
        try #require(session.stillDraft.routes.count == 3)
        try #require(session.stillDraft.prompt == "A walk to the window.")
        try await controls.press("Review inputs and price…")
        await session.editTask?.value
        try await controls.requireText("Review before sending")
        #expect(submissions.isEmpty)
        try await controls.press("Make four pictures")
        await session.task?.value
        let first = try #require(submissions.first)
        #expect(first.routes.count == 3 && first.pictures.count == 4)
        try await controls.press("Picture 3 in \(first.created.formatted())")
        try await controls.press("Edit this one")
        try await controls.requireText("Edit this picture")
        try await controls.write("Move the chair.", in: "Picture direction")
        try #require(session.stillDraft.prompt == "Move the chair.")
        try await controls.press("Review inputs and price…")
        await session.editTask?.value
        try await controls.press("Make one picture")
        await session.task?.value
        let second = try #require(submissions.last)
        #expect(second.parent == first.pictures[2])
        let reuse = "Add this picture’s RefPacks and replace matching assignments"
        let warning = "Visual RefPacks can change the opening pose and framing."
        try await controls.requireText(reuse)
        #expect(!controls.containsText(warning))
        try await controls.press(reuse)
        try await controls.requireText(warning)
        try await controls.press(reuse)
        try await controls.press("Set first frame")
        let opened = try ProductionProject.open(at: root)
        let scene = try #require(opened.scenes.first)
        let plan = try opened.plan(sceneID: scene.id, shot: scene.shots[0])
        #expect(try plan.source(for: .first) == opened.importFramePicture(second.pictures[0].file(in: opened)))
        #expect(plan.routes.isEmpty && submissions.count == 2 && session.compute.jobs.records.isEmpty)
    }
}

extension StillBatchTests {
    @MainActor @Test(arguments: [true, false])
    func cacheProbesOnlyGoToGuardsThatAdvertiseThem(_ probes: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let wire = CockpitRentalWire()
        let rental = CockpitPodRentalTests.model(
            prefs,
            wire: wire,
            acceptsRefPackProbe: probes ? true : nil,
            isReady: { _ in true }
        )
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        await rental.refresh()
        let (project, draft) = try fitting(root)
        // Use just the room. A shot with a companion voice gets a different bundle.
        let routes = Array(draft.routes.dropFirst(2))
        let request = StillDraft(prompt: "The empty room.", routes: routes)
        let batch = try request.freeze(in: project, quote: quote)
        let first = try #require(batch.input)
        let video = try project.freezeRoutes(routes, adapterFolder: { _ in throw CancellationError() })
        let again = try #require(video.first)
        #expect(first.digest == again.digest)
        let retained = try batch.sourceURL(in: project)
        let url = try #require(retained)
        let name = try await rental.installTakeInput(first, file: url, takeID: batch.id)
        let second = try await rental.installTakeInput(again, file: url, takeID: UUID())
        #expect(name == second && name.hasSuffix(".references.safetensors"))
        let requests = await wire.requests.filter { $0.url?.path == "/take-input" }
        let bytes = try Data(contentsOf: url)
        #expect(requests.compactMap(\.httpBody).map(\.count) == (probes ? [0, bytes.count, 0] : [
            bytes.count,
            bytes.count,
        ]))
    }

    @Test func recoveryDelayDoesNotChangeTheExecutionEstimate() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        var batch = try StillDraft(prompt: "Window.").freeze(in: project, quote: quote)
        batch.submittedAt = Date(timeIntervalSince1970: 1)
        batch.completedAt = Date(timeIntervalSince1970: 7200)
        batch.measureExecution([:])
        #expect(batch.gpuCost == nil)
        batch.measureExecution(["status": .object(["messages": .array([
            .array([.string("execution_start"), .object(["timestamp": .int(2000)])]),
            .array([.string("execution_success"), .object(["timestamp": .int(12000)])]),
        ])])])
        #expect(batch.gpuCost == 10 * quote.hourlyRate / 3600)
    }
}

@MainActor
extension StillBatchTests {
    @Test func keepingTheShotCastUntilExplicitRemovalLeavesOnlyTheFrameGuide() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, draft) = try fitting(root)
        var scene = try #require(project.scenes.first)
        scene.shots[0].referenceAssetSlugs = ["room"]
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let shot = scene.shots[0]
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        plan.writtenShot = "A slow push towards the window."
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        draft.count = 1
        var batch = try draft.freeze(in: project, quote: quote)
        try await batch.collect(files: files(batch), in: project) { _, url in try picture(80).write(to: url) }
        try project.saveStills(batch)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.production = project
        let sheet = ShotControls(content: StillSheet(
            session: session, project: project, quote: { quote },
            submit: { _ in Issue.record("Setting a guide must not render.") }
        ))
        defer { sheet.close() }
        try await sheet.requireText(
            "This shot keeps its assignments. For the frame alone, remove them in Cast & References."
        )
        try await sheet.requireText("Visual RefPacks can change the opening pose and framing.")
        try await sheet.press("Set first frame")
        let saved = try project.plan(sceneID: scene.id, shot: shot)
        #expect(saved.routes == plan.routes && saved.routes.map(\.slug) == ["room"])
        #expect(saved.source(for: .first) != .none)
        session.openScene(scene.id)
        session.showShotStep(.cast)
        let controls = ShotControls(session: session)
        defer { controls.close() }
        try await controls.press("Remove from shot")
        let store = try #require(session.sceneShots)
        try #require(await eventually { !controls.containsText("Remove from shot") })
        store.undo()
        try await controls.requireText("Remove from shot")
        #expect(store.currentShot?.referenceAssetSlugs == ["room"])
        store.redo()
        try #require(await eventually { !controls.containsText("Remove from shot") })
        try #require(session.flushShots())
        let opened = try ProductionProject.open(at: root)
        let current = try #require(opened.scenes.first)
        let cleared = try opened.plan(sceneID: current.id, shot: current.shots[0])
        #expect(current.shots[0].referenceAssetSlugs.isEmpty && cleared.routes.isEmpty)
        #expect(cleared.source(for: .first) == saved.source(for: .first))
        #expect(opened.assets == project.assets && opened.refPackBuilds(slug: "room").count == 1)
        let take = try await opened.freezeTake(
            scene: current, shot: current.shots[0], plan: cleared, catalog: .bundled(),
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(take.inputs.map(\.role) == [ShotFrameEndpoint.first.branch.rawValue])
        #expect(try H3VideoVariant(graph: take.request.graph) == .fl2va)
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func removingStillAssignmentsProtectsWardrobeAndSceneBindings() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, draft) = try fitting(root)
        let scene = try #require(project.scenes.first)
        let shot = scene.shots[0]
        let store = try ShotsStore(
            catalog: .bundled(), document: .init(version: ShotsDocument.currentVersion, scenes: [scene]), saveURL: nil
        )
        var plan = ShotPlan(routes: draft.routes)
        func persist(_ plan: ShotPlan) throws {
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }
        #expect(project.removalIssue(for: draft.routes[0], plan: plan, in: scene)?.contains("outfit") == true)
        #expect(throws: StudioError.self) {
            try plan.removeAssignment("ava", from: shot, in: store, project: project, persist: persist)
        }
        #expect(plan.routes == draft.routes)
        try plan.removeAssignment("suit", from: shot, in: store, project: project, persist: persist)
        #expect(plan.outfit(wornBy: "ava") == nil)
        #expect(plan.routes == [draft.routes[0], draft.routes[2]])
        try plan.removeAssignment("ava", from: shot, in: store, project: project, persist: persist)
        let reopened = try ProductionProject.open(at: root)
        #expect(try reopened.plan(sceneID: scene.id, shot: shot).routes == [draft.routes[2]])
        var linked = scene
        linked.entities.append(PrevisEntity(
            id: "location", assetID: "set.wall", name: "Back wall",
            placement: .init(position: .zero, heading: 0, scale: 1), referenceAssetSlug: "room"
        ))
        #expect(plan.removalIssue(for: "room", in: linked)?.contains("Blockout") == true)
        try store.perform(.setShotReferenceAssets(shot.id, ["room"]))
        let bound = try #require(store.currentShot)
        #expect(throws: CancellationError.self) {
            try plan
                .removeAssignment("room", from: bound, in: store, project: project) { _ in throw CancellationError() }
        }
        #expect(store.currentShot == bound && plan.routes == [draft.routes[2]])
    }

    @Test func removingAnOutfitCannotRedirectTheWrittenPictureTagToTheRoom() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, draft) = try fitting(root)
        let scene = try #require(project.scenes.first)
        let shot = scene.shots[0]
        let store = try ShotsStore(
            catalog: .bundled(), document: .init(version: ShotsDocument.currentVersion, scenes: [scene]), saveURL: nil
        )
        let original = ShotPlan(writtenShot: "Copy the jacket in <Picture 4>.", routes: draft.routes)
        var plan = original
        func persist(_ plan: ShotPlan) throws {
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }
        try persist(plan)
        #expect(throws: StudioError.self) {
            try plan.removeAssignment("suit", from: shot, in: store, project: project, persist: persist)
        }
        #expect(!store.canUndo && plan == original)
        #expect(try project.plan(sceneID: scene.id, shot: shot) == original)
        plan.writtenShot = "<Subject 1> turns toward the window."
        try plan.removeAssignment("suit", from: shot, in: store, project: project, persist: persist)
        // A new tag for the room must not move to the jacket when undoing this plan-only removal.
        plan.writtenShot = "Use the window in <Picture 4>."
        try persist(plan)
        var problem: String?
        store.onError = { problem = $0 }
        store.undo()
        #expect(problem?.contains("<Picture 4>") == true)
        #expect(store.canUndo && !store.canRedo)
        #expect(try project.plan(sceneID: scene.id, shot: shot) == plan)
    }

    @Test func undoRestoresTheExactWornAdapterAndItsPositionWithoutOverwritingNewDirection() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, draft) = try fitting(root)
        var scene = try #require(project.scenes.first)
        scene.shots[0].referenceAssetSlugs = ["suit", "room"]
        let shot = scene.shots[0]
        let store = try ShotsStore(
            catalog: .bundled(), document: .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: project.shotsURL(for: scene.id)
        )
        var routes = draft.routes
        routes[1] = ShotRoute(
            slug: "suit", method: .adapter, strength: 0.72, runID: "first", checkpoint: "coat.safetensors",
            wornBy: "ava"
        )
        var plan = ShotPlan(routes: routes)
        func persist(_ plan: ShotPlan) throws {
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }
        try persist(plan)
        try plan.removeAssignment("suit", from: shot, in: store, project: project, persist: persist)
        plan.writtenShot = "Step into the light."
        try persist(plan)
        store.undo()
        try store.flush()
        let reopened = try ProductionProject.open(at: root)
        let restored = try reopened.plan(sceneID: scene.id, shot: #require(store.currentShot))
        #expect(restored.routes == routes && restored.writtenShot == plan.writtenShot)
        #expect(store.currentShot?.referenceAssetSlugs == ["suit", "room"])
        store.redo()
        try store.flush()
        let final = try ProductionProject.open(at: root)
        #expect(store.currentShot?.referenceAssetSlugs == ["room"])
        #expect(try final.plan(sceneID: scene.id, shot: #require(store.currentShot)) == plan)
    }

    @Test func recoveryOnlyRetriesBeforeTheDurableSubmitBoundary() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            chatGPT: ChatGPTAccounts(
                preferences: preferences.defaults, transport: RunNameTestTransport(),
                loadCredentials: { nil }, saveCredentials: { _ in }
            ),
            secrets: MemorySecretStore(), computeURL: root.appendingPathComponent("compute.json")
        )
        let jobs = session.compute.jobs
        jobs.ready = {}
        var batch = try StillDraft(prompt: "Sunset.").freeze(in: project, quote: quote)
        batch.submittedAt = Date()
        try project.saveStills(batch)
        var job = ComputeJob(id: batch.id, kind: .render, origin: root, state: .preparing)
        job.request = .stills
        job.podID = quote.podID
        jobs.restore([job])
        try await session.recoverStills(job, in: project)
        #expect(jobs.records.first?.state == .waiting)
        #expect(try project.stillBatch(batch.id).submittedAt == nil)
        job.state = .unknown
        batch.submittedAt = Date()
        try project.saveStills(batch)
        jobs.restore([job])
        await #expect(throws: StudioError.self) { try await session.recoverStills(job, in: project) }
        #expect(jobs.records.first?.state == .unknown)
        #expect(try project.stillBatch(batch.id).submittedAt != nil)
    }
}
