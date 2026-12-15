import AVFoundation
import ConceptCore
import PrevisCore
@testable import ShotsMedia
import Testing

@MainActor
struct DialoguePackageTests {
    @Test func dialogueOnlyPackageWithoutSavedPromptOmitsPromptFilesAndPreservesDialogue() async throws {
        let directory = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let first = "  Wait—don’t move.  "
        let last = "Understood.\nI’ll stay."
        scene.shots[0].prompt = nil
        scene.shots[0].dialogue = [
            DialogueLine(id: "last", startFrame: 6, text: last),
            DialogueLine(id: "first", startFrame: 1, text: first),
            DialogueLine(id: "tied", startFrame: 1, text: "Now."),
        ]
        let package = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: scene, shotID: scene.shots[0].id, options: .init(passes: [], audioDirectory: directory),
            to: FolderDestination(parent: directory), progress: { _ in }
        )
        #expect(!FileManager.default.fileExists(atPath: package.url.appendingPathComponent("prompt.txt").path))
        #expect(!FileManager.default.fileExists(atPath: package.url.appendingPathComponent("prompt.json").path))
        #expect(!package.manifest.files.contains { $0.role == .prompt || $0.role == .promptSections })
        #expect(!package.manifest.files.contains { $0.role == .scratchAudio })
        let shotData = try Data(contentsOf: package.url.appendingPathComponent("shot.json"))
        let exported = try JSONDecoder().decode(ExportedShotScene.self, from: shotData)
        let exportedShot = try #require(exported.scene.shots.first { $0.id == scene.shots[0].id })
        #expect(exportedShot.dialogue.map(\.text) == [last, first, "Now."])
        #expect(await PackageValidator.problems(at: package.url) == [])
    }

    @Test func packageWithSavedPromptWritesPromptFilesWithVerbatimDialogueFacts() async throws {
        let directory = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let first = "  Wait—don’t move.  "
        let last = "Understood.\nI’ll stay."
        scene.shots[0].dialogue = [
            DialogueLine(id: "last", startFrame: 6, text: last),
            DialogueLine(id: "first", startFrame: 1, text: first),
            DialogueLine(id: "tied", startFrame: 1, text: "Now."),
        ]
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled()
        )
        scene.shots[0].prompt = ShotPromptCompiler.assemble(
            facts,
            sections: ["[Shot 1] The man walks toward the woman.", "Footsteps.", "N/A"],
            writtenBy: "test-model"
        )
        let package = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: scene, shotID: scene.shots[0].id, options: .init(passes: [], audioDirectory: directory),
            to: FolderDestination(parent: directory), progress: { _ in }
        )
        let prompt = try String(contentsOf: package.url.appendingPathComponent("prompt.txt"), encoding: .utf8)
        let promptFile = try JSONDecoder().decode(
            PromptFile.self, from: Data(contentsOf: package.url.appendingPathComponent("prompt.json"))
        )
        #expect(promptFile.text == prompt)
        #expect(promptFile.facts.dialogue?.map(\.text) == [first, "Now.", last])
        #expect(promptFile.sections.first?.text.hasSuffix("""
        At 00:00.042, an off-screen voice says: “\(first)”
        At 00:00.042, an off-screen voice says: “Now.”
        At 00:00.250, an off-screen voice says: “\(last)”
        """) == true)
        #expect(await PackageValidator.problems(at: package.url) == [])
    }

    @Test(.enabled(if: scratchAACAvailable))
    func recordingExportsAsReadableScratchMix() async throws {
        let directory = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let source = try await ScratchAudioTests.tone(in: directory, frames: 2)
        scene.shots[0].dialogue = [DialogueLine(id: "one", startFrame: 1, text: "Speak.", recording: source)]
        let package = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: scene, shotID: scene.shots[0].id, options: .init(passes: [], audioDirectory: directory),
            to: FolderDestination(parent: directory), progress: { _ in }
        )
        let file = try #require(package.manifest.files.first { $0.role == .scratchAudio })
        #expect(file.path == "audio/scratch.m4a" && package.manifest.formatVersion == 3)
        #expect(await PackageValidator.problems(at: package.url) == [])
        let url = package.url.appendingPathComponent(file.path)
        let audio = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first)
        #expect(try await audio.load(.timeRange).end.seconds >= 0.12)
    }

    @Test func validatorRejectsAListedScratchFileWithoutAudio() async throws {
        let directory = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = PackageManifest(
            format: PackageManifest.formatName, formatVersion: 3, createdBy: "test",
            shot: ShotRef(id: "s", name: "Shot", sceneID: "scene", sceneRevision: 0),
            frameRate: 24, frameCount: 22, canvas: .portrait, files: [.init(role: .scratchAudio, path: "scratch.m4a")]
        )
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"))
        try Data("not audio".utf8).write(to: directory.appendingPathComponent("scratch.m4a"))
        #expect(await PackageValidator.problems(at: directory) == ["scratch.m4a has no readable audio track."])
    }

    @Test func exportRejectsOnlyTheSelectedShotsInvalidDialogue() async throws {
        let directory = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let exporter = try ShotExporter(catalog: ContentCatalog.bundled())
        let good = scene.shots[0]
        var bad = good
        bad.id = "broken"
        bad.dialogue = [DialogueLine(
            id: "line", speakerID: "missing", startFrame: -1, text: "Why?",
            recording: .init(fileName: "../bad.wav", duration: 1)
        )]
        scene.shots.append(bad)
        let destination = FolderDestination(parent: directory)
        do {
            _ = try await exporter.export(
                scene: scene, shotID: bad.id, options: .init(passes: []), to: destination, progress: { _ in }
            )
            Issue.record("Invalid dialogue was exported.")
        } catch let ShotsError.invalid(problems) {
            #expect(problems.count == 3 && problems.allSatisfy { $0.shotID == bad.id })
            #expect(problems.contains { $0.message.contains("start frame") })
            #expect(problems.contains { $0.message.contains("speaker") })
            #expect(problems.contains { $0.message.contains("invalid scratch recording") })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let package = try await exporter.export(
            scene: scene, shotID: good.id, options: .init(passes: []), to: destination, progress: { _ in }
        )
        #expect(await PackageValidator.problems(at: package.url) == [])
    }

    @Test(arguments: [false, true])
    func modelPromptAttributesAuthoredLinesInBothPromptFormats(useReferences: Bool) async throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let actor = try #require(scene.entities.first { $0.assetID == "person.man" })
        let words = "Never paraphrase this."
        scene.shots[0].notes.music = ""
        scene.shots[0].dialogue = [DialogueLine(id: "one", speakerID: actor.id, startFrame: 12, text: words)]
        let map: ShotReferenceMap? = useReferences ? ShotReferenceMap(
            groups: [.init(
                slug: "actor", name: "Actor", role: .character, roleID: 1,
                subjectID: 1, subjectTag: "<Subject 1>", tags: ["<Picture 1>"], entityIDs: [actor.id]
            )],
            pictureCount: 1, allowRawPromptRequired: true
        ) : nil
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(), referenceMap: map
        )
        let written = try await ShotPromptCompiler.write(
            facts, endpoint: ResolvedEndpoint(client: DialogueSections(refs: useReferences, words: words))
        )
        let sectionKey = useReferences ? "overall_soundscape" : "integrated_multimodal_description"
        let section = try #require(written.sections.first { $0.key == sectionKey })
        let speaker = useReferences ? "<Subject 1>" : "a man"
        #expect(section.text.contains("At 00:00.500, \(speaker) says: “\(words)”"))
        #expect(written.text.components(separatedBy: words).count == 2)
        #expect(written.sections.last?.text == "N/A")
        #expect(ShotPromptCompiler.requiresRawPrompt(written, facts: facts) == useReferences)
        #expect(ShotPromptCompiler.referenceTagProblems(written, referenceMap: map).isEmpty)
    }
}

private struct ExportedShotScene: Decodable {
    let scene: PrevisScene
}

private struct DialogueSections: ModelClient {
    let requestedModel = "test"
    let refs: Bool
    let words: String

    func request(
        instructions: String, messages: [ChatMessage], output: OutputRequest, settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        let keys = refs ? ShotPromptCompiler.referenceSectionKeys : ShotPromptCompiler.sectionKeys
        for part in messages.flatMap(\.content) {
            if case let .text(text) = part { #expect(!text.contains(words)) }
        }
        let data = try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: keys.map { ($0, "Model prose.") }))
        return try ModelReply(text: #require(String(bytes: data, encoding: .utf8)), servedModel: nil)
    }
}
