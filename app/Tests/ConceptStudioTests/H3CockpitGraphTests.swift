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

    func graphFixture() -> JSONObject {
        var graph = JSONObject(H3CockpitGraph.nodeClasses.sorted { $0.key < $1.key }.map { id, classType in
            (id, .object([
                "class_type": .string(classType),
                "inputs": .object(["unrelated": .array([.bool(true), .double(0.5)])]),
                "_meta": .object(["title": .string("Fixture \(id)")]),
            ]))
        })
        for (input, source, socket) in H3CockpitGraph.formLinks {
            setInput(input.key, on: input.nodeID, to: .array([.string(source), .int(socket)]), in: &graph)
        }
        setInput("scene", on: "127", to: .string("An empty platform."), in: &graph)
        setInput("seconds", on: "18", to: .int(10), in: &graph)
        setInput("shot_count", on: "27", to: .int(2), in: &graph)
        setInput("value", on: "29", to: .int(42), in: &graph)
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
}
