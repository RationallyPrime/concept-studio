import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

@Suite("model choices")
@MainActor
struct ModelChoicesTests {
    private func session(
        _ saved: [String: Any] = [:], secrets: [String: String] = [:], in preferences: IsolatedDefaults
    ) -> StudioSession {
        for (key, value) in saved {
            preferences.defaults.set(value, forKey: key)
        }
        return makeTestSession(preferences: preferences.defaults, secrets: MemorySecretStore(secrets))
    }

    @Test(arguments: [
        ("openrouter", "google/gemini-3.8-flash"), ("vercel", "google/gemini-helium"),
        ("google", "gemini-3.8-flash"), ("anthropic", "claude-sonnet-4-6"),
        ("gateway/anthropic", "claude-sonnet-4-6"), ("openai", "gpt-5.2"),
    ])
    func aStartingModelOfAnOlderReleaseMovesToOurPick(kind: String, model: String) {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = session([
            "endpointKind": kind, "modelName": model, "shotPromptProvider": kind, "shotPromptModel": model,
        ], in: preferences)
        #expect(session.endpointKind == kind)
        #expect(session.modelName == session.defaultModel(for: kind))
        #expect(session.shotPromptProvider == kind)
        #expect(session.model(for: .nameTake).model
            == session.models.selection(for: .nameTake, account: ModelAccount(rawValue: kind))?.model)
    }

    @Test func anyOtherSavedModelStaysChosenForTheJobsItDid() {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let saved = [
            "endpointKind": "anthropic", "modelName": "claude-opus-4-6",
            "shotPromptProvider": "google", "shotPromptModel": "gemini-3.1-pro-preview",
        ]
        for session in [session(saved, in: preferences), session(in: preferences)] {
            #expect(session.modelName == "claude-opus-4-6")
            #expect(session.model(for: .datasetAdvice).model == "claude-opus-4-6")
            for job in ModelJob.promptModelJobs {
                #expect(session.model(for: job).account == .google)
                #expect(session.model(for: job).model == "gemini-3.1-pro-preview")
            }
        }
    }

    @Test func aCustomCaptionModelStillWritesPromptsThatFollowCaptioning() {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = session(["endpointKind": "openrouter", "modelName": "someone/own-model"], in: preferences)
        #expect(session.promptModelRoute == .followCaptioning(kind: "openrouter", model: "someone/own-model"))
    }

    /// A project captioned with an old model finishes with it, and does not pass it on to the next project.
    @Test func aStartedProjectKeepsItsModelAndNewWorkGetsOurPick() throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let folder = temporaryTestDirectory("kept-model")
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try StudioProject.create(at: folder)
        project.job.endpoints = try Endpoints(captioner: EndpointSpec(kind: "anthropic", model: "claude-sonnet-4-6"))
        let session = session(["endpointKind": "anthropic"], in: preferences)
        session.project = project
        session.applyJobChoices(project.job)
        session.modelTier = .large
        #expect(try session.jobForCaptioning().endpoints?.captioner.model == "claude-sonnet-4-6")
        session.rememberChoices()
        #expect(session.modelChoices.isEmpty)
        #expect(session.model(for: .datasetAdvice).model
            == session.models.selection(for: .datasetAdvice, account: .anthropic, tier: .large)?.model)

        session.project = nil
        session.loadSavedChoices()
        #expect(session.modelName == session.defaultModel(for: "anthropic"))
        #expect(session.modelName != "claude-sonnet-4-6")
    }

    /// Captioning stays on screen when another started project is opened from the sidebar.
    @Test func openingAStartedProjectOnAnotherProviderKeepsItsModels() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let folder = temporaryTestDirectory("two-projects")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func started(_ name: String, captioner: EndpointSpec, critic: EndpointSpec) throws -> URL {
            var project = try StudioProject.create(at: folder.appending(path: name))
            project.job.endpoints = Endpoints(captioner: captioner, critic: critic)
            try project.save()
            return project.directory
        }
        let first = try started(
            "first", captioner: EndpointSpec(kind: "google", model: "gemini-3.8-flash"),
            critic: EndpointSpec(kind: "google", model: "gemini-3.8-flash")
        )
        let second = try started(
            "second", captioner: EndpointSpec(kind: "anthropic", model: "claude-sonnet-4-6"),
            critic: EndpointSpec(kind: "gateway/anthropic", model: "claude-opus-4-6")
        )
        let session = session(in: preferences)
        session.openProject(url: first)
        await session.task?.value
        let host = NSHostingView(rootView: CaptioningView(session: session))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        session.openProject(url: second)
        await session.task?.value
        for _ in 0 ..< 5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(session.project?.directory == second)
        let endpoints = try session.jobForCaptioning().endpoints
        #expect(endpoints?.captioner.model == "claude-sonnet-4-6")
        #expect(endpoints?.critic?.model == "claude-opus-4-6")
        await session.closeProject()
    }

    /// Our pick can move on after a project started with it. The project keeps it, and it is still our pick.
    @Test func ourPickIsNotSavedAsAChoiceWhenTheSizeChangesAfterCaptioningStarts() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let folder = temporaryTestDirectory("started-then-resized")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = session(["endpointKind": "anthropic"], in: preferences)
        var project = try StudioProject.create(at: folder)
        project.job.concepts = try [Concept(trigger: "sks", targetConcept: .facialIdentity)]
        session.project = project
        let ours = session.modelName
        // No key is saved, so the run stops after it has written the project's model and before any request.
        session.caption()
        await session.task?.value
        #expect(session.project?.job.endpoints?.captioner.model == ours)

        session.modelTier = .large
        session.rememberChoices()
        #expect(session.modelName == ours)
        #expect(session.modelChoices.isEmpty)
        let large = session.models.selection(for: .datasetAdvice, account: .anthropic, tier: .large)?.model
        #expect(large != ours)
        #expect(session.model(for: .datasetAdvice).model == large)
        session.project = nil
        session.loadSavedChoices()
        #expect(session.modelName == session.defaultModel(for: "anthropic"))
        #expect(session.modelName != ours)
    }

    @Test func aModelTheUserPicksIsRememberedUntilTheyReturnToOurs() {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = session(["endpointKind": "google"], in: preferences)
        let ours = session.modelName
        session.modelName = "gemini-4-carbon"
        session.rememberChoices()
        #expect(makeTestSession(preferences: preferences.defaults).modelName == "gemini-4-carbon")
        session.modelName = ours
        session.rememberChoices()
        #expect(makeTestSession(preferences: preferences.defaults).modelChoices.isEmpty)
    }

    /// ADR-0002: a plan never turns into a paid key, and a key is not swapped for the plan.
    @Test func aJobUsesOnlyTheAccountChosenForIt() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = session(["endpointKind": "openai"], secrets: ["openai": "paid-key"], in: preferences)
        session.openAIUsesChatGPT = true
        #expect(throws: StudioError.self) { try session.endpoint(for: .datasetAdvice) }
        await #expect(throws: ShotPromptWriter.Failure.self) { try await session.promptEndpoint(for: .nameTake) }

        session.modelChoices[.datasetAdvice] = ModelChoice(account: .openai)
        #expect(try session.endpoint(for: .datasetAdvice).client is OpenAIResponsesClient)
        session.openAIUsesChatGPT = false
        session.modelChoices[.datasetAdvice] = ModelChoice(account: .chatgpt)
        #expect(throws: StudioError.self) { try session.endpoint(for: .datasetAdvice) }
    }

    @Test func requestSettingsMadeForTheCaptionerStayWithIt() throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let folder = temporaryTestDirectory("caption-settings")
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try StudioProject.create(at: folder)
        project.job.endpoints = try Endpoints(captioner: EndpointSpec(
            kind: "anthropic", model: "claude-sonnet-4-6", outputMode: .tool, settings: ["temperature": .double(0.2)]
        ))
        let session = session(
            ["endpointKind": "anthropic"], secrets: ["anthropic": "key"], in: preferences
        )
        session.project = project
        session.applyJobChoices(project.job)
        let caption = try session.endpoint(), advice = try session.endpoint(for: .datasetAdvice)
        #expect(caption.settings.temperature == 0.2 && caption.outputMode == .tool)
        #expect(advice.settings.temperature == nil && advice.outputMode == .native)
        #expect(advice.requested != caption.requested)
    }

    @Test func aNewerListMovesOnlyWorkThatHasNotStarted() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let folder = temporaryTestDirectory("new-list")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try #require(URL(string: #filePath)?.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/ConceptCore/Resources/ModelList.json"))
        let text = try String(contentsOfFile: source.path, encoding: .utf8)
            .replacingOccurrences(of: "\"gemini-helium\"", with: "\"gemini-next\"")
            .replacing(/"revision": \d+/, with: "\"revision\": 1000")
        let store = ModelListStore(
            file: folder.appending(path: "ModelList.json"), transport: ModelListFixture(body: Data(text.utf8))
        )
        func open() -> StudioSession {
            StudioSession(
                preferences: preferences.defaults, secrets: MemorySecretStore(),
                computeURL: folder.appending(path: "compute.json"), modelList: store
            )
        }
        preferences.defaults.set("google", forKey: "endpointKind")
        let idle = open(), started = open()
        var project = try StudioProject.create(at: folder.appending(path: "project"))
        project.job.endpoints = try Endpoints(captioner: EndpointSpec(kind: "google", model: "gemini-helium"))
        started.project = project
        started.applyJobChoices(project.job)
        await idle.refreshModelList()
        await started.refreshModelList()
        #expect(idle.modelName == "gemini-next")
        #expect(started.modelName == "gemini-helium")
        #expect(started.model(for: .datasetAdvice).model == "gemini-next")
    }
}

private struct ModelListFixture: HTTPTransport {
    let body: Data

    func send(_: URLRequest) async throws -> HTTPResponse {
        HTTPResponse(status: 200, body: body)
    }
}
