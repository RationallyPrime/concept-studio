import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor struct TrainingAccountTests {
    struct Wire: HTTPTransport {
        let status: Int

        func send(_ request: URLRequest) async throws -> HTTPResponse {
            if request.url?.path == "/v2/pods" { return HTTPResponse(status: 200) }
            #expect(request.httpMethod == "GET")
            if request.url?.path == "/api/whoami-v2" { return HTTPResponse(status: 200) }
            #expect(request.url?.absoluteString == "https://huggingface.co/api/models/Lightricks/LTX-2.5/auth-check")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer training-token")
            return HTTPResponse(status: status)
        }
    }

    @Test func expiredTrainingAuthorizationCannotPassForAPublishedDatasetEvenWithAnUngatedModel() async {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        let gpu = session.gpu
        gpu.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        gpu.hubOAuthToken = { throw StudioError.message("Sign in again.") }
        #expect(gpu.trainingOperation == .training(gated: false, publishedDataset: false))
        gpu.trainsFromPublishedDataset = true
        #expect(gpu.trainingOperation == .training(gated: false, publishedDataset: true))
        let failed = await gpu.checkTrainingAccounts(transport: FilmAccountFixture())
        #expect(failed.outstanding(for: gpu.trainingOperation).contains(.publishing))
        gpu.hubOAuthToken = { "renewed" }
        let renewed = await gpu.checkTrainingAccounts(transport: FilmAccountFixture())
        #expect(renewed.outstanding(for: gpu.trainingOperation) == [.runPod])
        #expect(!gpu.hasRunningPod)
    }

    @Test func localMediaNeedsOnlyRunPodAndAGatedModelChecksTheTrainingCredential() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        let gpu = session.gpu
        gpu.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        let missing = await gpu.checkTrainingAccounts(transport: FilmAccountFixture())
        #expect(missing.outstanding(for: gpu.trainingOperation) == [.runPod])
        try await session.saveFilmKey("rpa_training", account: "runpod", transport: FilmAccountFixture())
        try await session.saveFilmKey("hf_reader", account: gpu.renderTokenKey, transport: FilmAccountFixture())
        let local = await gpu.checkTrainingAccounts(transport: FilmAccountFixture())
        #expect(local.outstanding(for: gpu.trainingOperation).isEmpty)
        gpu.chooseTrainingModel("Lightricks/LTX-2.5")
        let gated = await gpu.checkTrainingAccounts(transport: FilmAccountFixture())
        #expect(gated.outstanding(for: gpu.trainingOperation) == [.publishing, .modelAccess])
        gpu.hubToken = "training-token"
        let denied = await gpu.checkTrainingAccounts(transport: Wire(status: 403))
        #expect(denied.outstanding(for: gpu.trainingOperation) == [.modelAccess])
        let accepted = await gpu.checkTrainingAccounts(transport: Wire(status: 200))
        #expect(accepted.outstanding(for: gpu.trainingOperation).isEmpty)
        #expect(session.compute.jobs.records.isEmpty)
        #expect(!gpu.hasRunningPod)
    }
}
