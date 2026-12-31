import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
struct LTXPromptReviewRegressionTests {
    @Test func sharedAdapterIDAcrossMultipleAssetsDoesNotTrapInInspectorOrProduction() throws {
        let root = temporaryTestDirectory("ltx-f06-shared-adapter")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }

        let adapterFolder = root.appendingPathComponent("SharedAdapter")
        let adapterProject = try StudioProject.create(at: adapterFolder)
        var job = adapterProject.job
        job.concepts = try [Concept(trigger: "shared_elena", classNoun: "woman")]
        try job.save(to: ProjectFolderKind.adapter.recordURL(in: adapterProject.directory))
        let library = AdapterLibrary(fileURL: root.appendingPathComponent("adapters.json"))
        let sharedAdapterID = try library.register(adapterProject.directory).id

        let projectDir = root.appendingPathComponent("Production")
        var project = try ProductionProject.create(at: projectDir)
        try project.saveDefaultRenderModel(.ltx25)
        var elena = ProductionAsset(assetID: UUID(), slug: "elena", name: "Elena", role: .character)
        elena.adapterID = sharedAdapterID
        var elenaMirror = ProductionAsset(assetID: UUID(), slug: "elena-double", name: "Elena Double", role: .character)
        elenaMirror.adapterID = sharedAdapterID
        var unused = ProductionAsset(assetID: UUID(), slug: "unused", name: "Unused", role: .character)
        unused.adapterID = sharedAdapterID
        for asset in [elena, elenaMirror, unused] {
            try project.storeAsset(asset)
        }

        let scene = try project.createScene(named: "Shared Adapter")
        let shot = scene.shots[0]
        var plan = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
        plan.routes = [
            ShotRoute(slug: "elena", method: .adapter),
            ShotRoute(slug: "elena-double", method: .adapter),
        ]
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)

        let session = StudioSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "ltx-fixture-key"]),
            adapterLibrary: library,
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.production = project
        let catalog = try ContentCatalog.bundled()
        let store = ShotsStore(
            catalog: catalog,
            document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: project.shotsURL(for: scene.id)
        )
        session.sceneShots = store

        let inspectorFacts = try ShotsShotInspector.promptFacts(
            for: scene, shot: shot, catalog: catalog, store: store, session: session
        )
        let triggers = project.adapterTriggers(for: plan, library: library)
        let productionFacts = try project.ltxPromptFacts(
            scene: scene, shot: shot, plan: plan, catalog: catalog, adapterTriggers: triggers
        )
        #expect(inspectorFacts == productionFacts)
        #expect(inspectorFacts.cast?.map(\.slug) == ["elena", "elena-double"])
        #expect(inspectorFacts.cast?.map(\.trigger) == ["shared_elena", "shared_elena"])
    }

    @Test func lateLTXPromptReplyIsDiscardedAfterManualEditOrShotSwitch() async throws {
        let root = temporaryTestDirectory("ltx-f06-late-reply")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }

        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "Late Reply")
        let shot = scene.shots[0]
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "ltx-fixture-key"])
        )
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "gpt-6.2-sol"
        session.production = project
        let catalog = try ContentCatalog.bundled()
        let replyJSON = #"{"prompt":"Late model prompt that must not overwrite manual edits."}"#

        // Case 1: User edits writtenShot while the model request is in flight.
        var liveWrittenShot: String? = "Initial draft."
        var persistedCount = 0
        let editTransport = OnSendTransport(reply: Self.openAIReply(replyJSON)) {
            await MainActor.run { liveWrittenShot = "Director manual edit." }
        }
        var plan = ShotPlan(writtenShot: liveWrittenShot)
        let appliedAfterEdit = await ShotSetupStep.writeLTXPrompt(
            project: project, scene: scene, shot: shot, plan: &plan,
            catalog: catalog, session: session, transport: editTransport,
            waitForDeadline: ShotPromptWriter.neverExpires,
            currentShotID: { shot.id },
            currentWrittenShot: { liveWrittenShot },
            persist: { _ in persistedCount += 1 }
        )
        #expect(!appliedAfterEdit)
        #expect(liveWrittenShot == "Director manual edit.")
        #expect(plan.writtenShot == "Initial draft.")
        #expect(persistedCount == 0)

        // Case 2: User switches to a different shot while the model request is in flight.
        var activeShotID: ShotID? = shot.id
        let switchTransport = OnSendTransport(reply: Self.openAIReply(replyJSON)) {
            await MainActor.run { activeShotID = "shot-other" }
        }
        var planForSwitch = ShotPlan(writtenShot: "Shot A draft.")
        let appliedAfterSwitch = await ShotSetupStep.writeLTXPrompt(
            project: project, scene: scene, shot: shot, plan: &planForSwitch,
            catalog: catalog, session: session, transport: switchTransport,
            waitForDeadline: ShotPromptWriter.neverExpires,
            currentShotID: { activeShotID },
            currentWrittenShot: { "Shot A draft." },
            persist: { _ in persistedCount += 1 }
        )
        #expect(!appliedAfterSwitch)
        #expect(planForSwitch.writtenShot == "Shot A draft.")
        #expect(persistedCount == 0)
    }

    private static func openAIReply(_ text: String) -> HTTPResponse {
        let escaped = JSONValue.string(text).pythonDumps()
        let body = #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","#
            + #""content":[{"type":"output_text","text":\#(escaped)}]}]}"#
        return HTTPResponse(status: 200, body: Data(body.utf8))
    }
}

private actor OnSendTransport: HTTPStreamingTransport {
    private let reply: HTTPResponse
    private let onSend: @Sendable () async -> Void

    init(reply: HTTPResponse, onSend: @escaping @Sendable () async -> Void) {
        self.reply = reply
        self.onSend = onSend
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        await onSend()
        return reply
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamResponse {
        let response = try await send(request)
        return HTTPStreamResponse(status: response.status, body: AsyncThrowingStream {
            $0.yield(response.body)
            $0.finish()
        })
    }
}
