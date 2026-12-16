import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

struct ShotWordingCheckTests {
    let text = "She enters the mirrored ballroom."

    func check() throws -> ShotWordingCheck {
        let map = ShotReferenceMap(groups: [.init(
            slug: "set", name: "Upstairs", role: .location, roleID: 1, tags: ["<Picture 1>"],
            description: "A tiled bathroom with a single window.", packagePath: "private/set.safetensors"
        )])
        let prompt = ShotPrompt(text: text, sceneRevision: 0, writtenBy: "user")
        let report = ShotPromptCompiler.referenceUsage(prompt: prompt, referenceMap: map)
        #expect(report.unaddressedGroups.count == 1)
        return try #require(ShotWordingCheck(shot: text, report: report))
    }

    @MainActor
    @Test func unconfiguredPromptModelExplainsHowToEnableTheCheck() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: directory.appendingPathComponent("compute.json")
        )
        session.shotPromptProvider = "openai"
        session.shotPromptModel = ""
        let view = try ShotWordingCheckView(input: check(), session: session)
        let controls = ShotControls(content: view)
        defer { controls.close() }
        try await controls.requireText("Check shot wording")
        try await controls.requireText(#require(session.promptModelUnavailableReason))
    }

    @Test func onlyQuotesTheSelectedRoomAndExactWording() async throws {
        let input = try check()
        let model = WordingModel(words: "mirrored ballroom")
        let conflicts = try await input.check(using: ResolvedEndpoint(client: model))
        let conflict = try #require(conflicts.first)
        #expect(conflict.words == "mirrored ballroom" && conflict.detail == "tiled bathroom")
        #expect(input.shot == text)
        #expect(await model.calls == 1)
    }

    @Test func cannotReplaceTheDirectorsWordsWithAnInventedConflict() async throws {
        let input = try check()
        let model = WordingModel(words: "empty theatre")
        await #expect(throws: (any Error).self) { try await input.check(using: ResolvedEndpoint(client: model)) }
        #expect(await model.calls == 1)
    }
}

private actor WordingModel: ModelClient {
    nonisolated let requestedModel = "text-comparison-fixture"
    let words: String
    private(set) var calls = 0

    init(words: String) {
        self.words = words
    }

    func request(
        instructions _: String, messages: [ChatMessage], output: OutputRequest, settings _: RequestSettings,
        onPartialText _: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        calls += 1
        #expect(output.name == "ShotWording")
        let content = messages.flatMap(\.content)
        try #require(content.count == 1)
        guard case let .text(input) = content.first else { throw CancellationError() }
        #expect(input.contains("mirrored ballroom") && input.contains("tiled bathroom"))
        #expect(!input.contains("safetensors"))
        return ModelReply(text: """
        {"conflicts":[{"words":"\(words)","name":"Upstairs","detail":"tiled bathroom"}]}
        """, servedModel: requestedModel)
    }
}
