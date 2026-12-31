import ConceptCore
import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

@Suite("H3 prompts")
struct PromptTests {
    @Test func aModelWrittenPromptKeepsTheExactFormat() async throws {
        let facts = try sampleFacts(small: true)
        let reply = """
        {"integrated_multimodal_description": "[Shot 1] The man walks toward the woman.",
         "overall_soundscape": "Footsteps on a wooden floor.", "non_diegetic_music": "None."}
        """
        let prompt = try await ShotPromptCompiler.write(
            facts,
            endpoint: ResolvedEndpoint(client: FixedSections(reply: reply))
        )
        // 22 frames: Picture 2 is the last frame, 21/24 s in.
        #expect(prompt.text == """
        How the reference pictures align with the target video — Picture 1 (from Shot 1) aligns with the 0.00-second \
        mark of the target video; Picture 2 (from Shot 1) aligns with the 0.88-second mark of the target video.

        integrated_multimodal_description: [Shot 1] The man walks toward the woman.

        overall_soundscape: Footsteps on a wooden floor.

        non_diegetic_music: None.
        """)
        #expect(prompt.writtenBy == "fake-model" && prompt.sceneRevision == facts.sceneRevision)
        let saved = try JSONDecoder().decode(ShotPrompt.self, from: JSONEncoder().encode(prompt))
        #expect(saved.servedModel == "fake-model-0042")
    }

    @Test func theSampleMovesAsAPushIn() throws {
        let full = try sampleFacts(small: false), small = try sampleFacts(small: true)
        #expect(full.cameraLegs.map(\.move) == [.push] && small.cameraLegs.map(\.move) == [.push])
        // The same 1.5 m push takes 5.1 s in the full sample and under a second in the small one.
        #expect(full.cameraLegs.first?.speed == .slow && small.cameraLegs.first?.speed == .fast)
    }

    @Test func aShotWithoutNotesProducesStructuredFactsAndAssemblesThreeSections() async throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].notes = ShotNotes(description: "", sound: "", music: "")
        let facts = try ShotPromptCompiler.facts(
            scene: scene,
            shotID: scene.shots[0].id,
            catalog: ContentCatalog.bundled()
        )
        #expect(facts.renderModel == .h3)
        #expect(facts.setting.isEmpty && facts.sound.isEmpty && facts.music.isEmpty)
        #expect(facts.subjects.map(\.noun) == ["a man", "a woman"])
        #expect(facts.subjects.first?.marks.map(\.gait) == [.walk, .walk, .stand])
        let reply = """
        {"integrated_multimodal_description": "[Shot 1] The man walks toward the woman and stops.",
         "overall_soundscape": "Footsteps on the floor over quiet room tone.", "non_diegetic_music": "N/A"}
        """
        let prompt = try await ShotPromptCompiler.write(
            facts,
            endpoint: ResolvedEndpoint(client: FixedSections(reply: reply))
        )
        #expect(prompt.sections.map(\.key) == [
            "integrated_multimodal_description",
            "overall_soundscape",
            "non_diegetic_music",
        ])
        #expect(prompt.sections.allSatisfy { !$0.text.isEmpty }, "\(prompt.sections)")
        #expect(prompt.sections.last?.text == "N/A")
        #expect(prompt.text.hasPrefix("How the reference pictures align with the target video — Picture 1"))
    }

    @Test func lightingIsDescribedInBlockoutsWords() throws {
        var scene = try sampleScene()
        scene.lighting = .night
        let facts = try facts(scene), words = ShotPromptCompiler.words(for: .night)
        #expect(facts.lighting == words)
        #expect(try facts.modelFactsJSON().contains(words))
    }

    /// Blockout's notable subjects: whatever moves or carries a label, and every person, vehicle and animal.
    @Test func aParkedCarIsASubjectAndPropsAreListedOnce() throws {
        var scene = try sampleScene()
        let chair = try #require(scene.entities.first { $0.assetID == "furniture.chair" })
        scene.entities += [
            PrevisEntity(id: "ent_car", assetID: "vehicle.sedan", name: "Car", placement: chair.placement),
            PrevisEntity(id: "ent_chair2", assetID: "furniture.chair", name: "Chair 2", placement: chair.placement),
        ]
        let facts = try facts(scene)
        #expect(facts.subjects.map(\.noun).contains("a sedan car") && facts.props == ["a chair", "a wall"])
        let json = try facts.modelFactsJSON()
        #expect(json.contains("a sedan car") && json.contains("a chair") && json.contains("a wall"))
    }

    @Test func subjectsThatShareANounAreDisambiguatedInDialogueAndFacts() throws {
        var scene = try sampleScene()
        let index = try #require(scene.entities.firstIndex { $0.assetID == "person.woman" })
        scene.entities[index].assetID = "person.man"
        scene.shots[0].dialogue = [
            DialogueLine(id: "d1", speakerID: scene.entities[0].id, startFrame: 1, text: "First."),
            DialogueLine(id: "d2", speakerID: scene.entities[index].id, startFrame: 6, text: "Second."),
        ]
        let facts = try facts(scene)
        #expect(facts.subjects.filter { $0.noun == "a man" }.count == 2)
        #expect(facts.dialogue?.map(\.speaker) == ["a man number 1", "a man number 2"])
    }

    /// Entity names and labels are editor text: neither reaches the facts the model reads.
    @Test func namesAndLabelsStayOutOfThePromptFacts() throws {
        var scene = try sampleScene()
        scene.entities[0].name = "Ilvex"
        scene.entities[0].label = EntityLabel(text: "Hero", color: RGB(r: 1, g: 0, b: 0))
        let facts = try facts(scene)
        let encoded = try #require(try String(bytes: JSONEncoder().encode(facts), encoding: .utf8))
        let modelJSON = try facts.modelFactsJSON()
        #expect(!encoded.contains("Ilvex") && !encoded.contains("Hero"))
        #expect(!modelJSON.contains("Ilvex") && !modelJSON.contains("Hero"))
    }

    @Test func aStalePromptAndAnOverlongOneAreFlagged() throws {
        var scene = try sampleScene()
        let prompt = try ShotPromptCompiler.assemble(
            facts(scene),
            sections: ["[Shot 1] The man walks toward the woman.", "Footsteps.", "N/A"],
            writtenBy: "test-model"
        )
        #expect(ShotPromptCompiler.problems(prompt, scene: scene) == [])
        scene.revision += 1
        #expect(ShotPromptCompiler.problems(prompt, scene: scene).map { $0.contains("revision 0") } == [true])
        var long = prompt
        long.text += String(repeating: "x", count: ShotPromptCompiler.maximumCharacters)
        long.sceneRevision = scene.revision
        #expect(ShotPromptCompiler.problems(long, scene: scene).map { $0.contains("characters") } == [true])
    }
}

extension PromptTests {
    /// Aimed at a park bench, which Blockout would list as a prop, the bench becomes a camera subject in the facts.
    @Test func anAimedPropBecomesACameraSubjectInFacts() throws {
        var scene = try sampleScene()
        scene.entities.append(PrevisEntity(
            id: "ent_bench", assetID: "prop.bench", name: "Bench",
            placement: Placement(position: Vec3(0, 0, -1), heading: 0, scale: 1)
        ))
        scene.shots[0].camera.trackIDs = ["ent_bench"]
        let facts = try facts(scene)
        #expect(facts.subjects.map(\.entityID).contains("ent_bench") && !facts.props.contains("a park bench"))
        #expect(facts.cameraSubjects == ["ent_bench"])
        #expect(try facts.modelFactsJSON().contains("a park bench"))
    }

    /// The camera's tracked subjects and appearance details are serialized in the facts sent to the model.
    @Test func theCameraTargetAndAppearanceAreCarriedInFacts() throws {
        var scene = try sampleScene()
        let man = scene.entities[0].id
        scene.shots[0].camera.trackIDs = [man]
        scene.shots[0].notes.characters = [CharacterNote(entityID: man, appearance: "in a grey coat")]
        let facts = try facts(scene)
        #expect(facts.cameraSubjects == [man])
        #expect(facts.subjects.first { $0.entityID == man }?.appearance == "in a grey coat")
        let json = try facts.modelFactsJSON()
        #expect(json.contains("in a grey coat") && json.contains(man))
    }
}

private func sampleScene() throws -> PrevisScene {
    try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
}

private func facts(_ scene: PrevisScene) throws -> PromptFacts {
    try ShotPromptCompiler.facts(scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled())
}

/// A model that always answers with the same JSON.
private struct FixedSections: ModelClient {
    let requestedModel = "fake-model"
    let reply: String

    func request(
        instructions: String,
        messages: [ChatMessage],
        output: OutputRequest,
        settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        ModelReply(text: reply, servedModel: "fake-model-0042")
    }
}

private func sampleFacts(small: Bool) throws -> PromptFacts {
    let scene = try #require(ShotsSamples.twoPersonWalk(small: small).scenes.first)
    let shot = try #require(scene.shots.first)
    return try ShotPromptCompiler.facts(scene: scene, shotID: shot.id, catalog: ContentCatalog.bundled())
}
