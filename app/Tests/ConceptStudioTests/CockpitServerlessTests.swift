import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor struct CockpitServerlessTests {
    private func prompt(
        _ stage: H3CockpitGraph.Stage, validating: Bool = false, reroll: Bool = false
    ) throws -> JSONObject {
        let graph = try H3CockpitGraph.bundled()
        return try graph.prompt(
            for: .init(scene: "", seconds: 2, shotCount: 1, seed: 42), stage: stage,
            branches: [.manualPrompts, .sparseAttention, .notifications],
            overrides: [
                .init(node: "18", input: "aspect_ratio.megapixels"): .double(0.2),
                .init(node: "15", input: "validate_only"): .bool(validating),
                .init(node: "71", input: "action"): .string(reroll ? "reroll last" : "generate"),
                .init(node: "35", input: "shots_json"): .string(
                    #"[{"text":"A red wooden ball rolls across a blue table. A soft knock.","seconds":0,"seed_offset":0}]"#
                ),
            ]
        )
    }

    @Test(arguments: [false, true])
    func cockpitQueueFixture(validating: Bool) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try CockpitServerlessRequest(
            graph: prompt(.generateOnly, validating: validating), stage: .generateOnly, project: root
        )
        #expect(request.route == .cockpit(.fl2va))
        #expect(request.graph["87"] == nil && request.notify && request.chime)
        #expect(request.graph["127"] == nil && request.graph["71"] != nil)
        let client = RunPodServerless(key: "offline", transport: RefPackTestHub(), render: request.route)
        let body = try JSONValue.object(client.submission(request.payload())).pythonDumpsData()
        let file = root.appendingPathComponent("cockpit.json")
        try body.write(to: file)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        process.arguments = ["python3", "-B", "-c", """
        import json, sys
        from pathlib import Path
        import cockpit_serverless as worker
        graph = Path('../../app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json')
        worker.validate(json.loads(Path(sys.argv[1]).read_bytes())['input'], json.loads(graph.read_bytes()))
        """, file.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        if let path = ProcessInfo.processInfo.environment["CONCEPT_STUDIO_COCKPIT_FIXTURES"], !path.isEmpty {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = validating ? "cockpit-validate.json" : "cockpit-generate.json"
            try body.write(to: folder.appendingPathComponent(name), options: .atomic)
        }
    }

    @Test func cockpitContinuationRequiresOriginalRun() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = try prompt(.generateOnly)
        let first = try CockpitServerlessRequest(graph: raw, stage: .generateOnly, project: root)
        for stage in [H3CockpitGraph.Stage.enhanceOnly, .assembleOnly, .enhanceAndAssemble] {
            #expect(throws: StudioError.self) {
                try CockpitServerlessRequest(graph: prompt(stage), stage: stage, project: root)
            }
        }
        let saved = try CockpitServerlessRequest.stateURL(in: root, key: first.stateKey)
        try AtomicFile.write(Data("saved state fixture".utf8), to: saved)
        let next = try CockpitServerlessRequest(graph: raw, stage: .generateOnly, project: root)
        #expect(next.stateKey != first.stateKey && next.files.isEmpty)
        for stage in H3CockpitGraph.Stage.allCases where stage != .gptImageOnly {
            let graph = try prompt(stage, reroll: stage.generates)
            let request = try CockpitServerlessRequest(graph: graph, stage: stage, project: root)
            #expect(request.stateKey == first.stateKey && request.files.first?.name == "run")
            #expect(try request.payload()["run"]?.objectValue?["data"] != nil)
        }
    }
}
