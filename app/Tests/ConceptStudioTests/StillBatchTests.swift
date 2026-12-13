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
