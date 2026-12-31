import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
struct AdapterUseTests {
    private func session(_ name: String) async throws -> (StudioSession, IsolatedDefaults, StudioProject) {
        let preferences = IsolatedDefaults()
        let session = makeTestSession(preferences: preferences.defaults)
        let project = try await DemoProject.create(at: temporaryTestDirectory(name))
        session.project = project
        session.gpu.projectFolder = project.directory
        return (session, preferences, project)
    }

    @Test func nothingIsChosenUntilSomeoneAnswersAndTheAnswerStaysWithTheProject() async throws {
        let (session, preferences, project) = try await session("adapter-use")
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: project.directory)
        }
        let gpu = session.gpu
        #expect(gpu.needsTrainingModel && gpu.adapterUse == nil)
        #expect(!GPUJourneyView(session: session, step: .training).canStartTraining)
        let film = try #require(gpu.modelTable.uses.first { $0.id == "film" })
        session.chooseAdapterUse(film)
        #expect(!gpu.needsTrainingModel && gpu.adapterUse == film)
        #expect(gpu.effectiveModelRow.id == film.model)

        let reopened = makeWorkspace(UnreachableAgentTransport(), preferences.defaults)
        reopened.projectFolder = project.directory
        #expect(reopened.adapterUse == film)
        reopened.projectFolder = nil
        #expect(reopened.needsTrainingModel)

        // Another project's run holds the GPU: the choice can't be used yet, and saving must not erase it.
        let busy = makeWorkspace(UnreachableAgentTransport(), preferences.defaults)
        busy.trainingState = "running"
        busy.projectFolder = project.directory
        #expect(busy.needsTrainingModel && busy.saveProjectRecord())
        #expect(ProjectTrainingRecord.load(from: project.directory).trainingModel == gpu.baseModel)
    }

    @Test func anAnswerSetsTheCaptionFormatOnlyBeforeCaptionsExist() async throws {
        let (session, preferences, project) = try await session("adapter-format")
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: project.directory)
        }
        let uses = session.gpu.modelTable.uses
        let stills = try #require(uses.first { $0.id == "stills" }), film = try #require(uses.first { $0.id == "film" })
        session.chooseAdapterUse(stills)
        #expect(session.project?.job.profile == "h3-image" && session.captionFormatMismatch == nil)
        var captioned = try #require(session.project)
        try await captioned.saveCaption(id: #require(captioned.images.first).id, text: "NORA7, a figure.", final: false)
        session.project = captioned
        session.chooseAdapterUse(film)
        #expect(session.project?.job.profile == "h3-image")
        #expect(session.captionFormatMismatch != nil)
    }

    @Test func theAnswersAreOfferedToEveryoneAndMustNameAModel() throws {
        let table = ModelTable.shared
        let offered = Set(table.selectableRows(advancedUser: false).map(\.id))
        #expect(!table.uses.isEmpty && table.uses.allSatisfy { offered.contains($0.model) })
        var json = try #require(JSONSerialization.jsonObject(with: ModelTable.bundledData()) as? [String: Any])
        json["uses"] = [["id": "film", "title": "A film", "detail": "", "model": "no-such-model"]]
        let broken = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: ModelTableError.self) { try ModelTable(parsing: broken) }
    }

    /// People pay for training on the strength of this answer.
    /// The worker switch decides it, so turning that on also changes the answer.
    @Test func anAnswerSaysWhenStudioCannotUseItsAdapterYet() throws {
        let stills = try #require(ModelTable.shared.uses.first { $0.id == "stills" })
        let limit = try #require(AdapterModel.h3Image.limit(loadsAdapters: false))
        #expect(stills.promise(loadsAdapters: false).contains(limit))
        #expect(stills.promise(loadsAdapters: true) == stills.detail)
        let film = try #require(ModelTable.shared.uses.first { $0.id == "film" })
        #expect(film.promise(loadsAdapters: false) == film.detail)
    }

    /// Signed in to Hugging Face on a Secure Cloud GPU, which used to require publishing the pictures first.
    @Test func aSignedInPersonTrainsWithoutPublishingTheirPictures() async throws {
        let preferences = IsolatedDefaults()
        let project = try await captionedUploadProject()
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: project.directory)
        }
        let transport = UnreachableAgentTransport(agentAvailable: true)
        let gpu = makeWorkspace(transport, preferences.defaults)
        try gpu.configure(runpodKey: "synthetic-key", hubToken: "fixture-hub", imageName: "")
        gpu.chooseTrainingModel(ungatedModel)
        gpu.projectFolder = project.directory
        gpu.datasetItemCount = project.images.count
        await gpu.refreshOffers()
        gpu.chooseStorage("")
        gpu.selectAvailableOffer()
        await gpu.rent()
        await gpu.train(datasetRepo: "")
        gpu.monitorTask?.cancel()
        #expect(gpu.failure == nil && gpu.cloudGPUHoldsHubToken)
        let pull = try await transport.startParams("pull-dataset")
        #expect(pull["local_name"] != nil && pull["repo_id"] == nil)
        #expect(gpu.runHistory.last?.localInputDigest != nil)
    }
}
