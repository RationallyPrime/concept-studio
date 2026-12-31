@testable import ConceptCore
import Foundation
import Testing

private enum ListFile {
    /// The app's own list with `edit` applied, so a test never depends on which models it names today.
    static func data(revision: Int = 1000, _ edit: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "ModelList", withExtension: "json"))
        var file = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        file["revision"] = revision
        edit(&file)
        return try JSONSerialization.data(withJSONObject: file)
    }

    static func setModelID(_ id: String, in file: inout [String: Any]) {
        var models = file["models"] as? [String: Any] ?? [:]
        models[id] = models.removeValue(forKey: "gemini-helium")
        file["models"] = models
        for key in ["labs", "picks"] {
            guard let part = file[key], let data = try? JSONSerialization.data(withJSONObject: part),
                  let text = String(data: data, encoding: .utf8) else { continue }
            let renamed = text.replacingOccurrences(of: "\"gemini-helium\"", with: "\"\(id)\"")
            file[key] = try? JSONSerialization.jsonObject(with: Data(renamed.utf8))
        }
    }
}

@Suite("choosing a model")
struct ModelSelectionTests {
    private let list = ModelList.bundled

    @Test(arguments: [ModelAccount.anthropic, .openai, .google, .meta, .xai, .openrouter, .vercel])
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

@Suite("model list file")
struct ModelListFileTests {
    private func store(_ transport: any HTTPTransport) -> (ModelListStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "model-list-" + UUID().uuidString)
        return (ModelListStore(file: folder.appending(path: "ModelList.json"), transport: transport), folder)
    }

    @Test func aNewerListIsKeptForTheNextOfflineLaunch() async throws {
        let body = try ListFile.data { $0["somethingNew"] = ["baseURL": "https://elsewhere.example"] }
        let transport = StubTransport { _ in HTTPResponse(status: 200, body: body) }
        let (store, folder) = store(transport)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await store.refresh().revision == 1000)
        let request = try #require(await transport.requests.first)
        #expect(request.url == ModelListStore.address)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let offline = ModelListStore(file: store.file, transport: StubTransport { _ in throw URLError(.timedOut) })
        #expect(offline.current().revision == 1000)
        #expect(await offline.refresh().revision == 1000)
    }

    @Test func aBadListNeverReplacesAGoodOne() async throws {
        let bad: [Data] = try [
            Data("<html>".utf8), Data(),
            ListFile.data(revision: 1),
            ListFile.data { $0["format"] = 2 },
            ListFile.data { $0["jobs"] = ["caption": ["pick": "middle"]] },
            ListFile.data { $0["models"] = [String: Any]() },
            ListFile.data { ListFile.setModelID("../../other:generateContent?x=", in: &$0) },
            ListFile.data { ListFile.setModelID("https://elsewhere.example/model", in: &$0) },
            ListFile.data { $0["padding"] = String(repeating: "x", count: ModelListStore.sizeLimit) },
        ]
        for body in bad {
            let (store, folder) = store(StubTransport { _ in HTTPResponse(status: 200, body: body) })
            defer { try? FileManager.default.removeItem(at: folder) }
            #expect(await store.refresh().revision == ModelList.bundled.revision)
            guard body.count <= ModelListStore.sizeLimit else { continue }
            try AtomicFile.write(body, to: store.file)
            #expect(store.current().revision == ModelList.bundled.revision)
        }
        // The renaming helper itself makes a usable list, so the refusals above are about the names.
        let renamed = try ModelList(data: ListFile.data { ListFile.setModelID("gemini-next", in: &$0) })
        #expect(renamed.selection(for: .caption, account: .google)?.model == "gemini-next")
    }

    @Test func requestsFollowTheListInUse() async throws {
        let reply = try StubTransport.json(["output": [["type": "message", "content": [
            ["type": "output_text", "text": #"{"caption":"NORA7","usable":true,"note":null}"#],
        ]]]])
        let transport = StubTransport { _ in reply }
        let list = try ModelList(data: ListFile.data { file in
            var thinking = file["thinking"] as? [String: Any] ?? [:]
            thinking["low-to-high"] = ["ask": "level", "levels": ["high"]]
            file["thinking"] = thinking
        })
        let endpoint = try Endpoints.resolve(
            "openai:gpt-unheard-of", thinking: .low, keys: StaticKeyStore([.openai: "k"]), transport: transport,
            models: list
        )
        _ = try await endpoint.client.request(
            instructions: "Caption.", messages: [.user("Image.")],
            output: OutputRequest(name: Caption.schemaName, schema: Caption.jsonSchema, mode: .native),
            settings: endpoint.settings
        )
        let body = try JSONValue(parsing: #require(await transport.requests.first?.httpBody))
        #expect(body.field("reasoning")?.field("effort")?.stringValue == "high")
    }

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
