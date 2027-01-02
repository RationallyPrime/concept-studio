@testable import ConceptCore
import Foundation
import Testing

@Suite("choosing a model")
struct ModelSelectionTests {
    private let list = ModelList.bundled

    @Test(arguments: [
        ModelAccount.anthropic, .openai, .google, ModelAccount(rawValue: "meta"), ModelAccount(rawValue: "xai"),
        .openrouter, .vercel,
    ])
    func tiersMoveOneStepAtTheSameLabAndStopAtTheEnds(account: ModelAccount) throws {
        for job in ModelJob.allCases where job.isChosenFromList {
            let picks = try ModelTier.allCases.map { tier in
                try #require(list.selection(for: job, account: account, tier: tier)).model
            }
            let ids = list.models(on: account).compactMap { $0.id(on: account) }
            let steps = try picks.map { try #require(ids.firstIndex(of: $0)) }
            #expect(steps[1] - steps[0] <= 1 && steps[2] - steps[1] <= 1)
            #expect(steps == steps.sorted())
            let labs = Set(picks.compactMap { pick in
                list.models(on: account).first { $0.id(on: account) == pick }?.lab
            })
            #expect(labs.count == 1)
        }
    }

    @Test func planAnswersOnlyWithModelsItIncludes() throws {
        let key = try #require(list.selection(for: .writeShotPrompt, account: .openai)).model
        let small = try #require(list.selection(for: .writeShotPrompt, account: .openai, tier: .small)).model
        func plan(_ offered: [String]) -> String? {
            list.selection(for: .writeShotPrompt, account: .chatgpt, offered: offered)?.model
        }
        #expect(plan(["something-new", small, key]) == key)
        #expect(plan(["something-new", small]) == small)
        #expect(plan(["something-new", "something-else"]) == "something-new")
        #expect(plan([]) == nil)
    }

    @Test func theUsersModelWinsAndAnUnknownOneIsNotToldHowToThink() {
        let known = list.selection(for: .writeShotPrompt, account: .anthropic)
        let chosen = list.selection(for: .writeShotPrompt, account: .anthropic, tier: .large, override: known?.model)
        #expect(chosen == known && chosen?.thinking != ThinkingLevel.none)
        let typed = list.selection(for: .writeShotPrompt, account: .anthropic, tier: .small, override: "claude-next")
        #expect(typed == ModelSelection(model: "claude-next", thinking: .none))
        #expect(list.selection(for: .caption, account: .ownServer) == nil)
        #expect(list.selection(for: .makePicture, account: .openai) == nil)
    }
}

@Suite("what a listed model takes")
struct ModelMediaTests {
    /// A clip goes out only when both the route and the model can take it.
    @Test func aModelThatCannotWatchAClipIsRefusedBeforeSending() async throws {
        let reply = try StubTransport.json(["choices": [["message": [
            "content": #"{"caption":"NORA7","usable":true,"note":null}"#,
        ]]]])
        let transport = StubTransport { _ in reply }
        func send(_ model: String) async throws {
            let endpoint = try Endpoints.resolve(
                "openrouter:\(model)", keys: StaticKeyStore([.openrouter: "k"]), transport: transport
            )
            _ = try await endpoint.client.request(
                instructions: "Caption.", messages: [.user([.video(data: Data([1]), mediaType: "video/mp4")])],
                output: OutputRequest(name: Caption.schemaName, schema: Caption.jsonSchema, mode: .native),
                settings: endpoint.settings
            )
        }
        await #expect(throws: MediaInput.unsupportedVideo()) { try await send("anthropic/claude-sonnet-5.6") }
        #expect(await transport.requests.isEmpty)
        try await send("google/gemini-helium")
        try await send("someone/typed-by-hand")
        #expect(await transport.requests.count == 2)
    }
}
