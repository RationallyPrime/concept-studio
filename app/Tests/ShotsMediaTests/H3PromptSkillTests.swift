import ConceptCore
import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

@Suite("H3 prompt skill and model-specific prompt writing")
struct H3PromptSkillTests {
    @Test func pluginBundledCockpitSkillMatchesCanonicalSourceWithNoCheckedInDuplicate() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let canonicalRoot = repo.appendingPathComponent(
            "pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/skills/h3-prompt-writing",
            isDirectory: true
        )
        let forbiddenDuplicate = repo.appendingPathComponent(
            "app/Sources/ShotsMedia/Resources/Skills/h3-prompt-writing",
            isDirectory: true
        )
        #expect(!FileManager.default.fileExists(atPath: forbiddenDuplicate.path))
        for relative in [
            "SKILL.md", "references/base-en.txt", "references/ref-en.txt", "references/pipe-timeline-en.txt",
        ] {
            let canonical = try Data(contentsOf: canonicalRoot.appendingPathComponent(relative))
            let bundled = try H3PromptSkill.resourceURL(for: relative)
            let kind = try bundled.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            #expect(kind.isSymbolicLink != true && kind.isRegularFile == true)
            #expect(try Data(contentsOf: bundled) == canonical, "mismatch for \(relative)")
        }
    }

    @Test(arguments: [
        (false, false),
        (true, false),
        (false, true),
        (true, true),
    ])
    func skillInstructionsSelectOnlyRequiredGuides(hasReferences: Bool, isLongTake: Bool) throws {
        let text = try H3PromptSkill.instructions(hasReferences: hasReferences, isLongTake: isLongTake)
        #expect(text.contains(#"<skill_file path="SKILL.md">"#))
        #expect(text.contains(#"<skill_file path="references/base-en.txt">"#))
        #expect(text.contains(#"<skill_file path="references/ref-en.txt">"#) == hasReferences)
        #expect(text.contains(#"<skill_file path="references/pipe-timeline-en.txt, section 6a">"#) == isLongTake)
        let handoff = try H3PromptSkill.handoffSection()
        #expect(handoff.hasPrefix("## 6a. ") && !handoff.contains("## 7. "))
        if isLongTake {
            #expect(text.contains("## 6a. Hand-offs in a long take"))
            #expect(!text.contains("## 7. Soundscape and music"))
        } else {
            #expect(!text.contains("## 6a. Hand-offs in a long take"))
        }
    }

    @Test func h3FL2VAWriteInjectsBaseSkillAndStructuredFactsWithoutRefOrLongTakeGuides() async throws {
        let scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled()
        )
        #expect(facts.renderModel == .h3)
        let capture = CapturingPromptClient(replies: [Self.validH3Reply])
        let prompt = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        let instructions = try #require(await capture.instructions.first)
        let userMessage = try #require(await capture.messages.first)
        #expect(instructions.contains(#"<skill_file path="SKILL.md">"#))
        #expect(instructions.contains(#"<skill_file path="references/base-en.txt">"#))
        #expect(!instructions.contains(#"<skill_file path="references/ref-en.txt">"#))
        #expect(!instructions.contains(#"<skill_file path="references/pipe-timeline-en.txt, section 6a">"#))
        #expect(instructions.contains("integrated_multimodal_description"))
        #expect(instructions.contains("`sensor`") && instructions.contains("`cameraRig`"))
        #expect(instructions.contains("`fromFrame`") && instructions.contains("`toFrame`"))
        #expect(userMessage.contains(#""cameraLegs""#) && userMessage.contains(#""subjects""#))
        #expect(userMessage.contains(#""renderModel" : "minimax-h3""#))
        #expect(prompt.sections.map(\.key) == [
            "integrated_multimodal_description", "overall_soundscape", "non_diegetic_music",
        ])
    }

    @Test func h3RefPackWriteInjectsRefGuideWithoutLongTakeGuide() async throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let violet = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "violet", name: "Violet", role: .character,
            description: "Dark hair silver-tipped at the ends.", visualEntries: [.image],
            visualTokensRefPack: 289
        )
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].referenceAssetSlug = "violet"
        let map = ReferenceAssetCatalog.resolve(scene: scene, shot: scene.shots[0], catalog: [violet])
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(), referenceMap: map
        )
        let capture = CapturingPromptClient(replies: [
            """
            {"subject_definitions":"<Subject 1> is the person shown in <Picture 1>.",
             "summary":"<Subject 1> crosses the room.",
             "retention_analysis":"<Subject 1>: preserve facial features and hair.",
             "detailed_description":"<Subject 1> walks steadily forward while the camera pushes in.",
             "overall_soundscape":"Steady footsteps on wood.",
             "non_diegetic_music":"N/A"}
            """,
        ])
        _ = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        let instructions = try #require(await capture.instructions.first)
        #expect(instructions.contains(#"<skill_file path="SKILL.md">"#))
        #expect(instructions.contains(#"<skill_file path="references/base-en.txt">"#))
        #expect(instructions.contains(#"<skill_file path="references/ref-en.txt">"#))
        #expect(!instructions.contains(#"<skill_file path="references/pipe-timeline-en.txt, section 6a">"#))
    }

    @Test func bundledLTXPromptSkillLoadsWithPlainL02ExamplesAndRecipeBoundaries() throws {
        let skillURL = try LTXPromptSkill.resourceURL()
        let skill = try Skills.load(skillURL)
        #expect(skill.name == "ltx-shot-prompt")
        let instructions = try LTXPromptSkill.instructions()
        #expect(instructions.contains("LTX-2.5"))
        #expect(instructions.contains("a5cobalt cube"))
        #expect(instructions.contains("Reference sheet"))
        #expect(instructions.contains("multi-shot"))
        #expect(instructions.contains("verbatim"))
        #expect(!instructions.contains(#"<skill_file path="SKILL.md">"#))
    }

    @Test func ltx25UsesBundledSkillStructuredFactsVerbatimDialogueAndDefaultsLegacyFactsToH3() async throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].setRenderModel(.ltx25)
        let actor = try #require(scene.entities.first { $0.assetID == "person.man" })
        let line = "Keep the bridge steady."
        scene.shots[0].dialogue = [DialogueLine(id: "d1", speakerID: actor.id, startFrame: 12, text: line)]
        scene.shots[0].notes.music = "Low cello drone."
        let cast = [
            PromptFacts.CastReference(
                slug: "marcus", name: "Marcus", role: .character,
                description: "Tall man in a dark linen shirt.", entityIDs: [actor.id]
            ),
            PromptFacts.CastReference(
                slug: "cloak", name: "Storm Cloak", role: .outfit,
                description: "Heavy oiled canvas cloak.", wornBy: "Marcus"
            ),
        ]
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(),
            referenceMap: nil, cast: cast, keys: .firstAndLast
        )
        #expect(facts.renderModel == .ltx25)
        #expect(facts.keys == .firstAndLast)
        #expect(facts.pictureTimes == [0, scene.shots[0].duration])
        #expect(facts.cast == cast)
        #expect(facts.references.isEmpty)
        #expect(facts.dialogue?.first?.speaker == "Marcus")
        #expect(facts.dialogue?.first?.text == line)
        #expect(!ShotPromptCompiler.requiresRawPrompt(
            ShotPrompt(sections: [], text: "Plain.", sceneRevision: 0, writtenBy: "m"),
            facts: facts
        ))

        // Legacy PromptFacts JSON without `renderModel`, `cameraRig`, `keys`, or `cast` still decodes cleanly.
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(facts)) as? [String: Any])
        object.removeValue(forKey: "renderModel")
        object.removeValue(forKey: "cameraRig")
        object.removeValue(forKey: "keys")
        object.removeValue(forKey: "cast")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decodedLegacy = try JSONDecoder().decode(PromptFacts.self, from: legacyData)
        #expect(decodedLegacy.renderModel == .h3 && decodedLegacy.cameraRig == nil)
        #expect(decodedLegacy.keys == nil && decodedLegacy.cast == nil)

        let expectedBody = "In soft daylight, Marcus, wearing a heavy oiled canvas cloak, walks across the hall "
            + "and says, \"\(line)\" Low cello drone underscores quiet footsteps."
        let recordedReply = try String(bytes: JSONEncoder().encode(["prompt": expectedBody]), encoding: .utf8) ?? "{}"
        let capture = CapturingPromptClient(replies: [recordedReply])
        let prompt = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        let instructions = try #require(await capture.instructions.first)
        let userMessage = try #require(await capture.messages.first)
        #expect(try instructions == (LTXPromptSkill.instructions()))
        #expect(!instructions.contains(#"<skill_file path="SKILL.md">"#))
        #expect(await capture.imagePartCount == 0)
        #expect(userMessage.contains(line))
        #expect(userMessage.contains(#""renderModel" : "ltx-2.5""#))
        #expect(userMessage.contains(#""keys" : "firstAndLast""#))
        #expect(userMessage.contains(#""wornBy" : "Marcus""#))
        #expect(userMessage.contains(#""music" : "Low cello drone.""#))
        #expect(prompt.sections.isEmpty)
        #expect(prompt.text == expectedBody)
        #expect(!prompt.text.contains("[Shot 1]"))
        #expect(!prompt.text.contains("integrated_multimodal_description:"))
        #expect(ShotPromptCompiler.nativeTags(in: prompt.text).isEmpty)
        #expect(ShotPromptCompiler.aliasTags(in: prompt.text).isEmpty)
    }

    @Test(arguments: [
        "",
        "<Subject 1> walks across the hall.",
        "The scene matches <Picture 1> in soft daylight.",
        "Movement matches <Video 1> as wind rises.",
        "Voices match <Audio 1> in the corridor.",
        "<Character 1> crosses the room.",
        "[Shot 1] A man walks toward a woman.",
        "integrated_multimodal_description: A man walks toward a woman.",
        "summary: A man walks toward a woman.",
        "A man says: <d>[English] Keep the bridge steady.</d>",
    ])
    func ltx25RejectsEmptyOrH3TaggedReplies(badPrompt: String) async throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].setRenderModel(.ltx25)
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled()
        )
        let encoded = try String(bytes: JSONEncoder().encode(["prompt": badPrompt]), encoding: .utf8) ?? "{}"
        let capture = CapturingPromptClient(replies: [encoded, encoded])
        await #expect(throws: StageFailure.self) {
            _ = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        }
    }

    @Test func ltx25RejectsReplyThatDropsOrAltersExplicitDirectorDialogue() async throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].setRenderModel(.ltx25)
        let actor = try #require(scene.entities.first { $0.assetID == "person.man" })
        scene.shots[0].dialogue = [DialogueLine(id: "d1", speakerID: actor.id, startFrame: 24, text: "Bíddu aðeins.")]
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled()
        )
        let alteredPrompt = "In soft daylight, a man crosses the hall and says, \"Wait a moment.\""
        let altered = try String(bytes: JSONEncoder().encode(["prompt": alteredPrompt]), encoding: .utf8) ?? "{}"
        let capture = CapturingPromptClient(replies: [altered, altered])
        await #expect(throws: StageFailure.self) {
            _ = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        }
    }

    @Test func ltx25EnforcesExactQuotedDialogueCountsIncludingShortLinesAndQuoteStyles() async throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].setRenderModel(.ltx25)
        let man = try #require(scene.entities.first { $0.assetID == "person.man" })
        let woman = try #require(scene.entities.first { $0.assetID == "person.woman" })
        scene.shots[0].dialogue = [
            DialogueLine(id: "d1", speakerID: man.id, startFrame: 12, text: "Yes."),
            DialogueLine(id: "d2", speakerID: woman.id, startFrame: 36, text: "Yes."),
        ]
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled()
        )
        let required = try #require(facts.dialogue)
        let once = #"In soft daylight, the man nods and says, "Yes.""#
        let twice = #"In soft daylight, the man says, "Yes." The woman answers, "Yes.""#
        let thrice = #"The man says, "Yes." The woman answers, "Yes." Then he echoes, "Yes.""#

        #expect(!ShotPromptCompiler.ltxProblems(in: once, requiredDialogue: required).isEmpty)
        #expect(ShotPromptCompiler.ltxProblems(in: twice, requiredDialogue: required).isEmpty)
        #expect(!ShotPromptCompiler.ltxProblems(in: thrice, requiredDialogue: required).isEmpty)

        // Short line "No" must not match "No" inside "Nora"; accepts straight, curly, and Icelandic quotes.
        let shortLine = [PromptFacts.Dialogue(startFrame: 12, speaker: "Nora", text: "No")]
        #expect(ShotPromptCompiler.ltxProblems(in: #"Nora whispers "No"."#, requiredDialogue: shortLine).isEmpty)
        #expect(ShotPromptCompiler.ltxProblems(in: "Nora whispers \u{201C}No\u{201D}", requiredDialogue: shortLine)
            .isEmpty)
        #expect(ShotPromptCompiler.ltxProblems(in: "Nora whispers \u{201E}No\u{201C}", requiredDialogue: shortLine)
            .isEmpty)
        #expect(!ShotPromptCompiler.ltxProblems(in: "Nora whispers silently.", requiredDialogue: shortLine).isEmpty)
        #expect(!ShotPromptCompiler.ltxProblems(
            in: "Nora whispers \u{201C}No\u{201D} and again \u{201C}No\u{201D}.",
            requiredDialogue: shortLine
        ).isEmpty)

        // Single line duplicated twice is rejected.
        let single = [PromptFacts.Dialogue(startFrame: 12, speaker: "Elena", text: "Stay right there.")]
        let duplicatedSingle = #"Elena says, "Stay right there." Then repeats, "Stay right there.""#
        #expect(!ShotPromptCompiler.ltxProblems(in: duplicatedSingle, requiredDialogue: single).isEmpty)

        // End-to-end writer rejects dropped repeat and accepts exact count.
        let onceReply = try String(bytes: JSONEncoder().encode(["prompt": once]), encoding: .utf8) ?? "{}"
        let twiceReply = try String(bytes: JSONEncoder().encode(["prompt": twice]), encoding: .utf8) ?? "{}"
        let capture = CapturingPromptClient(replies: [onceReply, twiceReply])
        let written = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        #expect(written.text == twice)
        #expect(await capture.messages.count == 2)
    }

    @Test func ltx25CarriesProductionDirectionAndDecodesLegacyPromptFactsWithoutStyle() throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].notes.sound = "Soft footsteps."
        scene.shots[0].notes.music = "Low cello."
        let h3Facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(),
            referenceMap: nil, style: "Photorealistic", sound: "Rain on glass.", music: "Strings."
        )
        #expect(h3Facts.style == nil)
        #expect(h3Facts.sound == "Soft footsteps.")
        #expect(h3Facts.music == "Low cello.")

        scene.shots[0].setRenderModel(.ltx25)
        let ltxFacts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(),
            referenceMap: nil, style: "Photorealistic", sound: "Rain on glass.", music: "Low cello."
        )
        #expect(ltxFacts.style == "Photorealistic")
        #expect(ltxFacts.sound == "Soft footsteps.\nRain on glass.")
        #expect(ltxFacts.music == "Low cello.")

        let legacyData = try JSONEncoder().encode(h3Facts)
        let decoded = try JSONDecoder().decode(PromptFacts.self, from: legacyData)
        #expect(decoded.style == nil && decoded == h3Facts)
    }

    // MARK: - K1 Camera Loss Regression Examples (Examples 2, 6, 8, 9)

    @Test func k1Example2DistinctMoveTimingsReachModelInStructuredFacts() async throws {
        let early = cameraScene(marks: [
            mark(0, at: Vec3(0, 1.6, 6)), mark(0.5, at: Vec3(0, 1.6, 6)),
            mark(1.5, at: Vec3(0, 1.6, 5)), mark(3.0, at: Vec3(0, 1.6, 5)),
        ])
        let late = cameraScene(marks: [
            mark(0, at: Vec3(0, 1.6, 6)), mark(1.5, at: Vec3(0, 1.6, 6)),
            mark(2.5, at: Vec3(0, 1.6, 5)), mark(3.0, at: Vec3(0, 1.6, 5)),
        ])
        let capture = CapturingPromptClient(replies: [Self.validH3Reply, Self.validH3Reply])
        let earlyFacts = try ShotPromptCompiler.facts(
            scene: early, shotID: early.shots[0].id, catalog: ContentCatalog.bundled()
        )
        let lateFacts = try ShotPromptCompiler.facts(
            scene: late, shotID: late.shots[0].id, catalog: ContentCatalog.bundled()
        )
        _ = try await ShotPromptCompiler.write(earlyFacts, endpoint: ResolvedEndpoint(client: capture))
        _ = try await ShotPromptCompiler.write(lateFacts, endpoint: ResolvedEndpoint(client: capture))
        let sent = try await capture.decodedFacts()
        #expect(sent.count == 2)
        #expect(sent[0].cameraLegs.map(\.move) == [.static, .push, .static])
        #expect(sent[1].cameraLegs.map(\.move) == [.static, .push, .static])
        #expect(sent[0].cameraLegs.map { [$0.fromFrame, $0.toFrame] } == [[0, 12], [12, 36], [36, 72]])
        #expect(sent[1].cameraLegs.map { [$0.fromFrame, $0.toFrame] } == [[0, 36], [36, 60], [60, 72]])
    }

    @Test func k1Example6SubtleAndLargeLensChangesReachModelInStructuredFacts() async throws {
        let subtle = cameraScene(marks: [
            mark(0, at: Vec3(0, 1.6, 6), focalLength: 35),
            mark(3, at: Vec3(0, 1.6, 6), focalLength: 36.75),
        ])
        let larger = cameraScene(marks: [
            mark(0, at: Vec3(0, 1.6, 6), focalLength: 35),
            mark(3, at: Vec3(0, 1.6, 6), focalLength: 40.25),
        ])
        let capture = CapturingPromptClient(replies: [Self.validH3Reply, Self.validH3Reply])
        for scene in [subtle, larger] {
            let facts = try ShotPromptCompiler.facts(
                scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled()
            )
            _ = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        }
        let sent = try await capture.decodedFacts()
        #expect(sent[0].cameraLegs.map(\.move) == [.static])
        #expect(sent[0].cameraLegs.first?.focalLength == [35, 36.75])
        #expect(sent[1].cameraLegs.map(\.move) == [.zoomIn])
        #expect(sent[1].cameraLegs.first?.focalLength == [35, 40.25])
    }

    @Test func k1Example8SameCameraMoveUsesModelSpecificInstructionsForH3AndLTX25() async throws {
        let marks = [mark(0, at: Vec3(0, 1.6, 6)), mark(3, at: Vec3(0, 1.6, 4))]
        let h3Scene = cameraScene(marks: marks, model: .h3)
        let ltxScene = cameraScene(marks: marks, model: .ltx25)
        let capture = CapturingPromptClient(replies: [Self.validH3Reply, Self.validLTXReply])

        let h3Prompt = try await ShotPromptCompiler.write(
            ShotPromptCompiler.facts(scene: h3Scene, shotID: h3Scene.shots[0].id, catalog: ContentCatalog.bundled()),
            endpoint: ResolvedEndpoint(client: capture)
        )
        let ltxPrompt = try await ShotPromptCompiler.write(
            ShotPromptCompiler.facts(scene: ltxScene, shotID: ltxScene.shots[0].id, catalog: ContentCatalog.bundled()),
            endpoint: ResolvedEndpoint(client: capture)
        )
        let instructions = await capture.instructions
        let sent = try await capture.decodedFacts()
        #expect(sent.map(\.renderModel) == [.h3, .ltx25])
        #expect(sent[0].cameraLegs.map(\.move) == [.push] && sent[1].cameraLegs.map(\.move) == [.push])
        #expect(instructions[0].contains(#"<skill_file path="SKILL.md">"#))
        #expect(!instructions[1].contains(#"<skill_file path="SKILL.md">"#))
        #expect(instructions[1].contains("LTX-2.5"))
        #expect(h3Prompt.sections.map(\.key) == [
            "integrated_multimodal_description", "overall_soundscape", "non_diegetic_music",
        ])
        #expect(ltxPrompt.sections.isEmpty && !ltxPrompt.text.contains("integrated_multimodal_description:"))
    }

    @Test func k1Example9RigTypeAndShakeAreCarriedWithoutAlteringCameraLegs() async throws {
        let marks = [mark(0, at: Vec3(0, 1.6, 6)), mark(3, at: Vec3(0, 1.6, 4))]
        let configs: [(Rig, Double)] = [(.sticks, 0), (.handheld, 1), (.steadicam, 1), (.crane, 0.5)]
        let capture = CapturingPromptClient(replies: Array(repeating: Self.validH3Reply, count: configs.count))
        for (rig, intensity) in configs {
            let scene = cameraScene(marks: marks, rig: rig, rigIntensity: intensity)
            let facts = try ShotPromptCompiler.facts(
                scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled()
            )
            _ = try await ShotPromptCompiler.write(facts, endpoint: ResolvedEndpoint(client: capture))
        }
        let sent = try await capture.decodedFacts()
        #expect(sent.map(\.cameraRig) == [.sticks, .handheld, .steadicam, .crane])
        #expect(sent.allSatisfy { $0.cameraLegs.map(\.move) == [.push] })
        #expect(sent[0].shake == nil)
        #expect(sent[1].shake == .strong)
        #expect(sent[2].shake != .strong)
        #expect(sent[3].shake == nil)
    }

    private static let validH3Reply = """
    {"integrated_multimodal_description":"[Shot 1] The camera pushes in across the hall.",
     "overall_soundscape":"Quiet room tone.","non_diegetic_music":"N/A"}
    """
    private static let validLTXReply = """
    {"prompt":"In soft daylight, the camera pushes in smoothly across the hall as footsteps echo softly."}
    """

    private func cameraScene(
        marks: [CameraMark],
        rig: Rig = .sticks,
        rigIntensity: Double = 0,
        model: ShotRenderModel = .h3
    ) -> PrevisScene {
        var shot = Shot.make(id: "shot_k1", name: "K1", takeID: "take_k1", cameraMarkID: "cam_init")
        shot.frameCount = 73
        shot.setRenderModel(model)
        shot.camera.rig = rig
        shot.camera.rigIntensity = rigIntensity
        shot.camera.marks = marks
        return PrevisScene(
            id: "scene_k1", name: "K1", revision: 0, lighting: .day, entities: [],
            blocking: [BlockingTake(id: "take_k1", name: "Main", tracks: [])], shots: [shot]
        )
    }
}

private actor CapturingPromptClient: ModelClient {
    nonisolated let requestedModel = "capture-model"
    private var replies: [String]
    private(set) var instructions: [String] = []
    private(set) var messages: [String] = []
    private(set) var imagePartCount = 0

    init(replies: [String]) {
        self.replies = replies
    }

    func decodedFacts() throws -> [PromptFacts] {
        try messages.map { text in
            let start = try #require(text.range(of: "Its facts:\n\n")?.upperBound)
            return try JSONDecoder().decode(PromptFacts.self, from: Data(text[start...].utf8))
        }
    }

    func request(
        instructions: String,
        messages: [ChatMessage],
        output: OutputRequest,
        settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        self.instructions.append(instructions)
        for part in messages.flatMap(\.content) {
            if case .image = part { imagePartCount += 1 }
        }
        let joined = messages.flatMap(\.content).compactMap { part -> String? in
            if case let .text(text) = part { return text }
            return nil
        }.joined(separator: "\n")
        self.messages.append(joined)
        let reply = replies.isEmpty ? "{}" : replies.removeFirst()
        return ModelReply(text: reply, servedModel: requestedModel)
    }
}
