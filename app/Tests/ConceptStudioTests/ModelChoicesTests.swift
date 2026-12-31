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

    @Test func aModelChosenForOneJobAnswersNoOther() {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let first = session(["modelAccount": "anthropic"], in: preferences)
        first.modelName = "claude-opus-4-6"
        first.chooseAccount(.google, for: .writeShotPrompt)
        first.chooseModel("gemini-4-carbon", for: .writeShotPrompt)
        first.rememberChoices()
        for session in [first, session(in: preferences)] {
            #expect(session.modelName == "claude-opus-4-6")
            #expect(session.model(for: .writeShotPrompt).account == .google)
            #expect(session.model(for: .writeShotPrompt).model == "gemini-4-carbon")
            for job in [ModelJob.datasetAdvice, .nameTake] {
                #expect(session.model(for: job).account == .anthropic)
                #expect(session.model(for: job).model
                    == session.models.selection(for: job, account: .anthropic)?.model)
            }
        }
    }

    /// A project captioned with an old model finishes with it, and does not pass it on to the next project.
    @Test func aStartedProjectKeepsItsModelAndNewWorkGetsOurPick() throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let folder = temporaryTestDirectory("kept-model")
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try StudioProject.create(at: folder)
        project.job.endpoints = try Endpoints(captioner: EndpointSpec(kind: "anthropic", model: "claude-sonnet-4-6"))
        let session = session(["modelAccount": "anthropic"], in: preferences)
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
        #expect(session.mainAccount == .openrouter)
        #expect(session.model(for: .datasetAdvice).account == .openrouter)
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
        let session = session(["modelAccount": "anthropic"], in: preferences)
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
        let session = session(["modelAccount": "google"], in: preferences)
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
        let session = session(["modelAccount": "chatgpt"], secrets: ["openai": "paid-key"], in: preferences)
        #expect(throws: StudioError.self) { try session.endpoint(for: .datasetAdvice) }
        await #expect(throws: ShotPromptWriter.Failure.self) { try await session.promptEndpoint(for: .nameTake) }

        session.chooseAccount(.openai, for: .datasetAdvice)
        #expect(try session.endpoint(for: .datasetAdvice).client is OpenAIResponsesClient)
        session.mainAccount = .openai
        session.chooseAccount(.chatgpt, for: .datasetAdvice)
        #expect(throws: StudioError.self) { try session.endpoint(for: .datasetAdvice) }
    }

    /// The reviewer's plan stays a plan while the captioner is on another account, also after a restart.
    @Test func aReviewerOnThePlanNeverUsesTheOpenAIKey() throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let keys = ["anthropic": "key", "openai": "paid-key"]
        let first = session(["modelAccount": "anthropic"], secrets: keys, in: preferences)
        first.chooseCriticAccount(.chatgpt)
        first.rememberChoices()
        let session = session(secrets: keys, in: preferences)
        #expect(session.captionerAccount == .anthropic)
        #expect(session.reviewerAccount == .chatgpt)
        #expect(throws: StudioError.self) {
            try session.endpoint(
                model: session.criticModel, kind: session.criticKind, account: session.reviewerAccount
            )
        }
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
            ["modelAccount": "anthropic"], secrets: ["anthropic": "key"], in: preferences
        )
        session.project = project
        session.applyJobChoices(project.job)
        let caption = try session.endpoint(), advice = try session.endpoint(for: .datasetAdvice)
        #expect(caption.settings.temperature == 0.2 && caption.outputMode == .tool)
        #expect(advice.settings.temperature == nil && advice.outputMode == .native)
        #expect(advice.requested != caption.requested)
    }
}
