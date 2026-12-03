import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

struct H3CockpitGraphTests {
    @Test func readsDefaultsAndPatchesExactlyFourInputs() throws {
        let original = graphFixture()
        let graph = try H3CockpitGraph(data: JSONValue.object(original).pythonDumpsData())
        #expect(graph.defaults == .init(scene: "An empty platform.", seconds: 10, shotCount: 2, seed: 42))
        #expect(try graph.prompt(for: graph.defaults) == original)

        let inputs = H3CockpitGraph.Inputs(
            scene: "A train arrives.\nThe clock strikes.", seconds: 12.5, shotCount: 3, seed: .max
        )
        let edited = try graph.prompt(for: inputs)
        var expected = original
        setInput("scene", on: "127", to: .string(inputs.scene), in: &expected)
        setInput("seconds", on: "18", to: .double(12.5), in: &expected)
        setInput("shot_count", on: "27", to: .int(3), in: &expected)
        setInput("value", on: "29", to: .int(.max), in: &expected)
        #expect(edited == expected)
        #expect(edited.keys == original.keys)
        #expect(try JSONValue(parsing: JSONValue.object(edited).pythonDumpsData()) == .object(expected))
        #expect(try graph.prompt(for: graph.defaults) == original)
    }

    @Test func rejectsInvalidFormValues() throws {
        let graph = try H3CockpitGraph(data: JSONValue.object(graphFixture()).pythonDumpsData())
        let invalidInputs: [H3CockpitGraph.Inputs] = [
            .init(scene: " \n\t", seconds: 10, shotCount: 2, seed: 42),
            .init(scene: "Platform", seconds: .nan, shotCount: 2, seed: 42),
            .init(scene: "Platform", seconds: .infinity, shotCount: 2, seed: 42),
            .init(scene: "Platform", seconds: 1.9, shotCount: 2, seed: 42),
            .init(scene: "Platform", seconds: 33.1, shotCount: 2, seed: 42),
            .init(scene: "Platform", seconds: 10, shotCount: 0, seed: 42),
            .init(scene: "Platform", seconds: 10, shotCount: 4, seed: 42),
            .init(scene: "Platform", seconds: 10, shotCount: 2, seed: -1),
        ]
        for inputs in invalidInputs {
            #expect(throws: StudioError.self) { try graph.prompt(for: inputs) }
        }
    }

    @Test func rejectsWrongNodeClassesAndDisconnectedFormInputs() throws {
        var wrongClass = graphFixture()
        wrongClass["217"] = .object(["inputs": .object([:]), "class_type": .string("PreviewAny")])
        #expect(throws: StudioError.self) {
            try H3CockpitGraph(data: JSONValue.object(wrongClass).pythonDumpsData())
        }

        var disconnected = graphFixture()
        setInput("base_seed", on: "71", to: .array([.string("31"), .int(0)]), in: &disconnected)
        #expect(throws: StudioError.self) {
            try H3CockpitGraph(data: JSONValue.object(disconnected).pythonDumpsData())
        }
    }

    @Test func installsOriginalBytesAndKeepsLastValidGraphWhenReplacementIsRejected() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "fixture.json")
        let destination = directory.appending(path: "support/cockpit.json")
        let original = JSONValue.object(graphFixture()).pythonDumpsData(indent: 2)
        try original.write(to: source)
        let graph = try H3CockpitGraph.install(from: source, to: destination)
        #expect(try Data(contentsOf: destination) == original)
        #expect(try H3CockpitGraph.load(from: destination).defaults == graph.defaults)

        try Data(#"{"nodes":[],"links":[]}"#.utf8).write(to: source)
        #expect(throws: StudioError.self) {
            try H3CockpitGraph.install(from: source, to: destination)
        }
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test func executesExactlyTheSelectedMovieStages() throws {
        let graph = try H3CockpitGraph.bundled()
        let expected: [(H3CockpitGraph.Stage, Set<String>, [String: String])] = [
            (.generateOnly, ["71"], ["71": "15"]),
            (.enhanceOnly, ["81"], ["81": "15"]),
            (.assembleOnly, ["86"], ["86": "15"]),
            (.generateAndEnhance, ["71", "81"], ["71": "15", "81": "71"]),
            (.generateAndAssemble, ["71", "86"], ["71": "15", "86": "71"]),
            (.enhanceAndAssemble, ["81", "86"], ["81": "15", "86": "81"]),
            (.all, ["71", "81", "86"], ["71": "15", "81": "71", "86": "81"]),
        ]
        let stages: Set = ["71", "81", "86"]
        for (stage, included, links) in expected {
            let prompt = try graph.prompt(for: graph.defaults, stage: stage)
            #expect(Set(prompt.keys).intersection(stages) == included)
            for (node, previous) in links {
                #expect(input("run", on: node, in: prompt) == link(previous))
            }
            #expect(input("trigger", on: "87", in: prompt) == link(stage.outputNodeID))
            #expect((prompt["127"] != nil) == stage.generates)
            if stage == .assembleOnly {
                #expect(input("options", on: "86", in: prompt) == link("15", 1))
                #expect(prompt["41:117"] == nil)
                #expect(prompt["27"] == nil)
            }
        }
    }

    @Test func enablesTheAuthoredBranchesAndPrunesUnusedNodes() throws {
        let graph = try H3CockpitGraph.bundled()
        let branches: Set<H3CockpitGraph.Branch> = [
            .sageAttention, .sparseAttention, .flexAttention, .feta, .nag, .refMods, .int8Backend,
            .startFrame, .endFrame, .reference1, .controlVideo, .externalAudio,
        ]
        let overrides: H3CockpitGraph.Overrides = [
            .init(node: "88", input: "image"): .string("start.png"),
            .init(node: "90", input: "image"): .string("end.png"),
            .init(node: "92", input: "image"): .string("set.png"),
            .init(node: "100", input: "video"): .string("control.mp4"),
            .init(node: "106", input: "audio"): .string("audio.wav"),
            .init(node: "201", input: "mod_1"): .string("fixture.safetensors"),
        ]
        let prompt = try graph.prompt(for: graph.defaults, branches: branches, overrides: overrides)
        let expectedModelProviders = [
            "206": "155", "192": "206", "49": "192", "50": "49", "215:205": "50",
            "216:51": "215:205", "52": "216:51", "218": "52", "217": "218",
            "102": "217", "71": "102", "81": "217",
        ]
        for (node, provider) in expectedModelProviders {
            #expect(input("model", on: node, in: prompt) == link(provider))
        }
        #expect(input("negative", on: "218", in: prompt) == nil)
        #expect(input("mods", on: "192", in: prompt) == link("201"))
        #expect(input("first_frame", on: "71", in: prompt) == link("88"))
        #expect(input("last_frame_1", on: "71", in: prompt) == link("90"))
        #expect(input("reference_1", on: "127", in: prompt) == link("92"))
        #expect(input("reference_1", on: "27", in: prompt) == link("92"))
        #expect(input("external_audio", on: "86", in: prompt) == link("106"))
        #expect(prompt["87"] == nil)
        #expect(prompt["190"] == nil)
        #expect(prompt["191"] == nil)
        #expect(prompt["111"] == nil)
    }

    @Test func isolatesManualPromptsFromWriterAndKeepsPlateOutputSeparate() throws {
        let graph = try H3CockpitGraph.bundled()
        var form = graph.defaults
        form.scene = ""
        let manual = try graph.prompt(for: form, stage: .generateOnly, branches: [.manualPrompts])
        #expect(manual["127"] == nil)
        #expect(manual["236"] == nil)
        #expect(input("any_02", on: "162", in: manual) == link("35"))

        let editor: H3CockpitGraph.Overrides = [.init(node: "111", input: "prompt"): .string("A platform.")]
        let plate = try graph.prompt(for: form, stage: .gptImageOnly, overrides: editor)
        #expect(Set(plate.keys) == ["111", "112"])
        #expect(input("images", on: "112", in: plate) == link("111"))
        let combined = try graph.prompt(for: graph.defaults, branches: [.gptImage], overrides: editor)
        #expect(combined["111"] != nil)
        #expect(combined["86"] != nil)
        #expect(input("first_frame", on: "71", in: combined) == nil)
    }

    @Test func switchesDynamicSelectorsAndSynchronizesLoRAEdits() throws {
        let graph = try H3CockpitGraph.bundled()
        let rows: [JSONValue] = [.object([
            "name": .string("sample"), "active": .bool(true), "strength": .double(0.75), "clipStrength": .double(0.5),
        ])]
        let overrides: H3CockpitGraph.Overrides = [
            .init(node: "155", input: "loras"): .array(rows),
            .init(node: "49", input: "preset"): .string("Turbo 4-step"),
            .init(node: "216:51", input: "selection"): .string("vsa"),
            .init(node: "140", input: "hdr"): .string("PQ"),
            .init(node: "140", input: "latent_upscale"): .string("off"),
            .init(node: "140", input: "latent_upscale.scale"): .double(2.0),
        ]
        let prompt = try graph.prompt(for: graph.defaults, overrides: overrides)
        #expect(input("text", on: "155", in: prompt) == .string("<lora:sample:0.75:0.5>"))
        #expect(input("loras", on: "155", in: prompt) == .object(["__value__": .array(rows)]))
        #expect(input("preset.steps", on: "49", in: prompt) == .int(4))
        #expect(input("selection.keep_percent", on: "216:51", in: prompt) == .double(10.0))
        #expect(input("selection.tau", on: "216:51", in: prompt) == nil)
        #expect(input("hdr.luminance", on: "140", in: prompt) == .int(650))
        #expect(input("latent_upscale.scale", on: "140", in: prompt) == nil)

        let pasted = try graph.prompt(for: graph.defaults, overrides: [
            .init(node: "155", input: "text"): .string("<lora:sample:0.75:0.5>"),
        ])
        #expect(input("loras", on: "155", in: pasted) == .object(["__value__": .array(rows)]))
    }

    @Test func disallowsWiringEditsAndRequiresSelectedMedia() throws {
        let graph = try H3CockpitGraph.bundled()
        #expect(throws: StudioError.self) {
            try graph.prompt(for: graph.defaults, overrides: [.init(node: "71", input: "base_seed"): .int(21)])
        }
        #expect(throws: StudioError.self) {
            try graph.prompt(for: graph.defaults, stage: .generateOnly, branches: [.startFrame])
        }
        #expect(throws: StudioError.self) {
            try graph.prompt(for: graph.defaults, stage: .generateOnly, branches: [.reference2])
        }
    }

    @Test func requiresAllValuesForAnUnbundledSpeedPreset() throws {
        let graph = try H3CockpitGraph.bundled()
        let preset = H3CockpitFieldAddress(node: "49", input: "preset")
        #expect(throws: StudioError.self) {
            try graph.prompt(for: graph.defaults, overrides: [preset: .string("Server preset")])
        }
        let custom = try graph.prompt(for: graph.defaults, overrides: [preset: .string("Custom")])
        let values = try #require(custom["49"]?.objectValue?["inputs"]?.objectValue)
        var saved: H3CockpitGraph.Overrides = [preset: .string("Server preset")]
        for (key, value) in values.pairs where key.hasPrefix("preset.") {
            saved[.init(node: "49", input: key)] = value
        }
        saved[.init(node: "49", input: "preset.steps")] = .int(18)
        let prompt = try graph.prompt(for: graph.defaults, overrides: saved)
        #expect(input("preset", on: "49", in: prompt) == .string("Server preset"))
        #expect(input("preset.steps", on: "49", in: prompt) == .int(18))
    }

    @Test func couplesLoRAStructuredAndTextEditsWithoutHidingInvalidDrafts() throws {
        let graph = try H3CockpitGraph.bundled()
        let rows = H3CockpitFieldAddress(node: "155", input: "loras")
        let tags = H3CockpitFieldAddress(node: "155", input: "text")
        let authored: JSONObject = [
            "name": .string("sample"), "active": .bool(true), "strength": .double(1), "locked": .bool(true),
        ]
        let prior = try graph.coupledLoRAValues(at: rows, value: .array([.object(authored)]), overrides: [:])
        #expect(prior[tags] == .string("<lora:sample:1.0>"))
        let text = JSONValue.string("<lora:sample:0.6:0.8>")
        let next = try graph.coupledLoRAValues(at: tags, value: text, overrides: prior)
        #expect(next[tags] == text)
        let values = try #require(next[rows]?.objectValue?["__value__"]?.arrayValue?.first?.objectValue)
        #expect(values["strength"] == .double(0.6))
        #expect(values["clipStrength"] == .double(0.8))
        #expect(values["locked"] == .bool(true))
        let request = try graph.prompt(for: graph.defaults, overrides: next)
        #expect(input("text", on: "155", in: request) == text)
        #expect(input("loras", on: "155", in: request) == next[rows])

        let cleared = try graph.coupledLoRAValues(at: tags, value: .string(""), overrides: next)
        let disabled = cleared[rows]?.objectValue?["__value__"]?.arrayValue?.first?.objectValue
        #expect(disabled?["active"] == .bool(false))
        let invalid = JSONValue.string("<lora:sample:0.6> <lora:unfinished")
        #expect(throws: StudioError.self) { try graph.coupledLoRAValues(at: tags, value: invalid, overrides: next) }
        #expect(throws: StudioError.self) { try graph.prompt(for: graph.defaults, overrides: [tags: invalid]) }
    }

    @Test func skippedNodesDoNotValidateTheirOtherDrafts() throws {
        let graph = try H3CockpitGraph.bundled()
        var edits: H3CockpitGraph.Overrides = [
            .init(node: "155", input: "text"): .string("<lora:unfinished"),
            .init(node: "49", input: "preset"): .string("Disconnected pod preset"),
            .init(node: "88", input: "image"): .string(""),
            .init(node: "111", input: "prompt"): .string("A clock above a platform."),
        ]
        let stages: [H3CockpitGraph.Stage] = [.assembleOnly, .gptImageOnly]
        for stage in stages {
            let prompt = try graph.prompt(for: graph.defaults, stage: stage, branches: [.startFrame], overrides: edits)
            #expect(prompt[stage.outputNodeID] != nil)
            #expect(prompt["155"] == nil && prompt["49"] == nil && prompt["88"] == nil)
        }
        #expect(throws: StudioError.self) {
            try graph.prompt(for: graph.defaults, stage: .enhanceOnly, overrides: edits)
        }
        edits[.init(node: "155", input: "text")] = nil
        edits[.init(node: "49", input: "preset")] = nil
        #expect(throws: StudioError.self) {
            try graph.prompt(for: graph.defaults, stage: .generateOnly, branches: [.startFrame], overrides: edits)
        }
    }

    func graphFixture() -> JSONObject {
        let template: H3CockpitGraph
        var graph: JSONObject
        do {
            template = try H3CockpitGraph.bundled()
            graph = try template.prompt(for: template.defaults)
        } catch {
            Issue.record(error)
            return [:]
        }
        setInput("scene", on: "127", to: .string("An empty platform."), in: &graph)
        setInput("value", on: "31", to: .int(16), in: &graph)
        return graph
    }

    private func setInput(_ key: String, on id: String, to value: JSONValue, in graph: inout JSONObject) {
        guard var node = graph[id]?.objectValue, var inputs = node["inputs"]?.objectValue else {
            Issue.record("Fixture is missing inputs for node \(id).")
            return
        }
        inputs[key] = value
        node["inputs"] = .object(inputs)
        graph[id] = .object(node)
    }

    private func input(_ key: String, on id: String, in graph: JSONObject) -> JSONValue? {
        graph[id]?.objectValue?["inputs"]?.objectValue?[key]
    }

    private func link(_ node: String, _ output: Int = 0) -> JSONValue {
        .array([.string(node), .int(output)])
    }
}
