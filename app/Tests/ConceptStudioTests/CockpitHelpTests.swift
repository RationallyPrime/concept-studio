import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

private actor CockpitHelpWire: HTTPTransport {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        let reply = #"""
        {"model":"help-model","choices":[
          {"message":{"content":"{\"explanation\":\"Use fewer steps for a quick preview.\"}"}}
        ]}
        """#
        return HTTPResponse(status: 200, body: Data(reply.utf8))
    }
}

@Suite("Cockpit contextual help")
struct CockpitHelpTests {
    @Test func previewsStationHelpAndOmitsPrivateValues() throws {
        let (station, context) = try fixture()
        #expect(context.station == station.title)
        #expect(context.preview.contains("Generation · Steps"))
        #expect(context.preview.contains("Controls sampling iterations."))
        #expect(context.preview.contains("Start with a short take."))
        #expect(context.preview.contains("Steps = 8"))
        #expect(context.preview.contains("Guidance = 1.25"))
        #expect(context.preview.contains("Enhance = On"))
        #expect(context.preview.contains("Preset = Preview"))
        #expect(!context.preview.contains("private"))

        let overview = CockpitHelpContext(station: station, value: { _ in nil })
        #expect(overview.preview == "Generation\n\nGenerate a new take.")
    }

    @MainActor
    @Test func configuredProviderReceivesThePreviewAndQuestion() async throws {
        let (_, context) = try fixture()
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["vllm": "test-provider-key"])
        )
        let directory = temporaryTestDirectory("cockpit-help")
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = try StudioProject.create(at: directory)
        project.job.endpoints = try Endpoints(captioner: EndpointSpec(
            kind: "vllm", model: "help-model", baseURL: "https://job.example/v1",
            settings: [
                "extra_body": .object(["private_project_body": .string("private-project-value")]),
                "extra_headers": .object(["Private-Project-Header": .string("private-header-value")]),
            ]
        ))
        session.project = project
        session.applyJobChoices(project.job)
        // Opening a project does not change the main account, which is what help asks.
        session.mainAccount = .ownServer
        session.customBaseURL = "https://assistant.example/v1"
        let wire = CockpitHelpWire()
        let question = "What changes when I lower the steps?"
        let reply = try await session.askCockpitHelp(context, question: question, transport: wire)
        #expect(reply == "Use fewer steps for a quick preview.")

        let requests = await wire.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString == "https://assistant.example/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-provider-key")
        #expect(request.value(forHTTPHeaderField: "Private-Project-Header") == nil)
        let data = try #require(request.httpBody)
        let body = try #require(try JSONValue(parsing: data).objectValue)
        #expect(body["model"] == .string("help-model"))
        #expect(body["private_project_body"] == nil)
        let bodyText = try #require(String(bytes: data, encoding: .utf8))
        #expect(!bodyText.contains("test-provider-key"))
        let messages = try #require(body["messages"]?.arrayValue)
        let userContent = messages.last?.objectValue?["content"]?.arrayValue
        #expect(userContent == [context.preview, question].map {
            .object(["type": .string("text"), "text": .string($0)])
        })
    }

    @MainActor
    @Test func demoHelpStaysLocal() async throws {
        let (_, context) = try fixture()
        let session = makeTestSession()
        session.demoMode = true
        let wire = CockpitHelpWire()
        let reply = try await session.askCockpitHelp(context, question: "What does this control?", transport: wire)
        #expect(reply == "Controls sampling iterations.\n\nStart with a short take.")
        #expect(await wire.requests.isEmpty)
    }

    private func fixture() throws -> (H3CockpitStation, CockpitHelpContext) {
        let catalog = """
        {"id":"generate","title":"Generation","summary":"Generate a new take.","fields":[
          {"key":"steps","label":"Steps","section":"Sampling","kind":"integer","help":"Controls sampling iterations.",
           "tip":"Start with a short take."},
          {"key":"guidance","label":"Guidance","section":"Sampling","kind":"decimal","help":"Guidance strength."},
          {"key":"enhance","label":"Enhance","section":"Sampling","kind":"stage","help":"Enhancement mode."},
          {"key":"preset","label":"Preset","section":"Sampling","kind":"choice","help":"A named preset.",
           "options":["preview","full"]},
          {"key":"unregistered","label":"Unregistered","section":"Sampling","kind":"choice","help":"A named preset.",
           "options":["normal"]},
          {"key":"prompt","label":"Scene","section":"Inputs","kind":"multiline","help":"Scene description."},
          {"key":"plate","label":"Plate prompt","section":"Inputs","kind":"text","help":"Describe a still image."},
          {"key":"image","label":"Image","section":"Inputs","kind":"image","help":"Source image."},
          {"key":"audio","label":"Replacement audio","section":"Inputs","kind":"audio","help":"Source audio."},
          {"key":"video","label":"Control video","section":"Inputs","kind":"video","help":"Source video."},
          {"key":"lora","label":"LoRA","section":"Inputs","kind":"loras","help":"Selected LoRAs."}
        ]}
        """
        let station = try JSONDecoder().decode(H3CockpitStation.self, from: Data(catalog.utf8))
        let values: [String: JSONValue] = [
            "steps": .int(8),
            "guidance": .double(1.25),
            "enhance": .bool(true),
            "preset": .string("preview"),
            "unregistered": .string("private-option"),
            "prompt": .string("private scene"),
            "plate": .string("private plate description"),
            "image": .string("/private/example.jpg"),
            "audio": .string("/private/example.wav"),
            "video": .string("/private/example.mp4"),
            "lora": .array([.string("private-adapter")]),
        ]
        let context = CockpitHelpContext(station: station, field: station.fields.first, value: { values[$0.id] })
        return (station, context)
    }
}
