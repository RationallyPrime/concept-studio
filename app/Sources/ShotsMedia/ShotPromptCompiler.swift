import ConceptCore
import Foundation
import PrevisCore

/// The facts a shot's H3 prompt is written from: only what the shot itself states.
public struct PromptFacts: Codable, Sendable, Equatable {
    public struct CameraLeg: Codable, Sendable, Equatable {
        public var fromFrame: Int
        public var toFrame: Int
        public var move: CameraMove
        public var speed: MoveSpeed
        public var amplitude: MoveAmplitude
        public var also: [CameraMove] // a zoom or a roll that rides on the move
        public var focalLength: [Double] // millimetres at the start and the end

        public init(
            fromFrame: Int,
            toFrame: Int,
            move: CameraMove,
            speed: MoveSpeed,
            amplitude: MoveAmplitude,
            also: [CameraMove] = [],
            focalLength: [Double]
        ) {
            self.fromFrame = fromFrame
            self.toFrame = toFrame
            self.move = move
            self.speed = speed
            self.amplitude = amplitude
            self.also = also
            self.focalLength = focalLength
        }
    }

    /// Where the camera's focus is at one frame. Between two points it moves steadily from one to the next.
    public struct Focus: Codable, Sendable, Equatable {
        public var frame: Int
        public var distance: Double? // metres from the camera; nil when everything is sharp
        public var entityID: EntityID? // the subject standing at that distance, when there is one

        public init(frame: Int, distance: Double?, entityID: EntityID? = nil) {
            self.frame = frame
            self.distance = distance
            self.entityID = entityID
        }
    }

    /// Named by its catalog noun only: entity names and labels are editor text and stay out of prompts.
    public struct Subject: Codable, Sendable, Equatable {
        public var entityID: EntityID
        public var noun: String
        public var appearance: String?
        public var marks: [Mark]

        public init(entityID: EntityID, noun: String, appearance: String? = nil, marks: [Mark] = []) {
            self.entityID = entityID
            self.noun = noun
            self.appearance = appearance
            self.marks = marks
        }
    }

    /// From `frame` on, the subject moves in `gait`.
    public struct Mark: Codable, Sendable, Equatable {
        public var frame: Int
        public var gait: Gait

        public init(frame: Int, gait: Gait) {
            self.frame = frame
            self.gait = gait
        }
    }

    /// One deduplicated post-merge RefPack group bound to this shot.
    public struct Reference: Codable, Sendable, Equatable {
        public var slug: String
        public var name: String
        public var role: ReferenceAssetRole
        public var roleID: Int
        public var subjectID: Int?
        public var subjectTag: String?
        public var tags: [String]
        public var description: String
        public var entityIDs: [EntityID]
        public var videos: [ShotVideoReference]?

        public init(
            slug: String,
            name: String,
            role: ReferenceAssetRole,
            roleID: Int,
            subjectID: Int? = nil,
            subjectTag: String? = nil,
            tags: [String] = [],
            description: String = "",
            entityIDs: [EntityID] = [],
            videos: [ShotVideoReference]? = nil
        ) {
            self.slug = slug
            self.name = name
            self.role = role
            self.roleID = roleID
            self.subjectID = subjectID
            self.subjectTag = subjectTag
            self.tags = tags
            self.description = description
            self.entityIDs = entityIDs
            self.videos = videos
        }
    }

    /// Which keyframe endpoints anchor an LTX-2.5 shot (`nil` for H3 shots).
    public enum KeyframeMode: String, Codable, Sendable, Equatable {
        case none
        case first
        case firstAndLast
    }

    /// One named cast, outfit, item, or location participant for plain-prose models (no H3 tags).
    public struct CastReference: Codable, Sendable, Equatable {
        public var slug: String
        public var name: String
        public var role: ReferenceAssetRole
        public var description: String
        public var entityIDs: [EntityID]
        public var wornBy: String?
        public var trigger: String?

        public init(
            slug: String,
            name: String,
            role: ReferenceAssetRole,
            description: String = "",
            entityIDs: [EntityID] = [],
            wornBy: String? = nil,
            trigger: String? = nil
        ) {
            self.slug = slug
            self.name = name
            self.role = role
            self.description = description
            self.entityIDs = entityIDs
            self.wornBy = wornBy
            self.trigger = trigger
        }
    }

    public var sceneRevision: Int
    public var frameCount: Int
    public var canvas: ShotCanvas
    public var duration: Double // seconds from the first frame to the last
    public var pictureTimes: [Double] // Picture 1 and Picture 2, in seconds
    public var keys: KeyframeMode?
    public var middleGuides: [Int]
    public var sensor: Sensor
    public var cameraRig: Rig?
    public var cameraLegs: [CameraLeg]
    public var cameraCuts: [Double]? // seconds where the picture cuts to another camera position, angle or lens
    public var focus: [Focus]?
    public var cameraSubjects: [EntityID] // what the camera aims at or rides with; empty for a free camera
    public var shake: CameraShake?
    public var subjects: [Subject]
    public var props: [String]
    public var lighting: String // Blockout's words for the scene's lighting preset
    public var style: String?
    public var setting: String
    public var sound: String
    public var music: String
    public var references: [Reference]
    public var cast: [CastReference]?
    public var dialogue: [Dialogue]?
    public var renderModel: ShotRenderModel

    public init(
        sceneRevision: Int,
        frameCount: Int,
        canvas: ShotCanvas,
        duration: Double,
        pictureTimes: [Double],
        keys: KeyframeMode? = nil,
        middleGuides: [Int] = [],
        sensor: Sensor,
        cameraRig: Rig? = nil,
        cameraLegs: [CameraLeg] = [],
        cameraCuts: [Double] = [],
        focus: [Focus] = [],
        cameraSubjects: [EntityID] = [],
        shake: CameraShake? = nil,
        subjects: [Subject] = [],
        props: [String] = [],
        lighting: String,
        style: String? = nil,
        setting: String = "",
        sound: String = "",
        music: String = "",
        references: [Reference] = [],
        cast: [CastReference] = [],
        dialogue: [Dialogue] = [],
        renderModel: ShotRenderModel = .h3
    ) {
        self.sceneRevision = sceneRevision
        self.frameCount = frameCount
        self.canvas = canvas
        self.duration = duration
        self.pictureTimes = pictureTimes
        self.keys = keys
        self.middleGuides = middleGuides
        self.sensor = sensor
        self.cameraRig = cameraRig
        self.cameraLegs = cameraLegs
        self.cameraCuts = cameraCuts.isEmpty ? nil : cameraCuts
        self.focus = focus.isEmpty ? nil : focus
        self.cameraSubjects = cameraSubjects
        self.shake = shake
        self.subjects = subjects
        self.props = props
        self.lighting = lighting
        let trimmedStyle = style?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.style = trimmedStyle.isEmpty ? nil : trimmedStyle
        self.setting = setting
        self.sound = sound
        self.music = music
        self.references = references
        self.cast = cast.isEmpty ? nil : cast
        self.dialogue = dialogue.isEmpty ? nil : dialogue
        self.renderModel = renderModel
    }

    private enum CodingKeys: String, CodingKey {
        case sceneRevision, frameCount, canvas, duration, pictureTimes, keys, middleGuides, sensor, cameraRig
        case cameraLegs, cameraCuts, focus, cameraSubjects, shake, subjects, props, lighting, style, setting, sound,
             music
        case references, cast, dialogue, renderModel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sceneRevision = try c.decode(Int.self, forKey: .sceneRevision)
        frameCount = try c.decode(Int.self, forKey: .frameCount)
        canvas = try c.decode(ShotCanvas.self, forKey: .canvas)
        duration = try c.decode(Double.self, forKey: .duration)
        pictureTimes = try c.decode([Double].self, forKey: .pictureTimes)
        keys = try c.decodeIfPresent(KeyframeMode.self, forKey: .keys)
        middleGuides = try c.decodeIfPresent([Int].self, forKey: .middleGuides) ?? []
        sensor = try c.decode(Sensor.self, forKey: .sensor)
        cameraRig = try c.decodeIfPresent(Rig.self, forKey: .cameraRig)
        cameraLegs = try c.decodeIfPresent([CameraLeg].self, forKey: .cameraLegs) ?? []
        cameraCuts = try c.decodeIfPresent([Double].self, forKey: .cameraCuts)
        focus = try c.decodeIfPresent([Focus].self, forKey: .focus)
        cameraSubjects = try c.decodeIfPresent([EntityID].self, forKey: .cameraSubjects) ?? []
        shake = try c.decodeIfPresent(CameraShake.self, forKey: .shake)
        subjects = try c.decodeIfPresent([Subject].self, forKey: .subjects) ?? []
        props = try c.decodeIfPresent([String].self, forKey: .props) ?? []
        lighting = try c.decode(String.self, forKey: .lighting)
        style = try c.decodeIfPresent(String.self, forKey: .style)
        setting = try c.decodeIfPresent(String.self, forKey: .setting) ?? ""
        sound = try c.decodeIfPresent(String.self, forKey: .sound) ?? ""
        music = try c.decodeIfPresent(String.self, forKey: .music) ?? ""
        dialogue = try c.decodeIfPresent([Dialogue].self, forKey: .dialogue)
        references = try c.decodeIfPresent([Reference].self, forKey: .references) ?? []
        cast = try c.decodeIfPresent([CastReference].self, forKey: .cast)
        renderModel = try c.decodeIfPresent(ShotRenderModel.self, forKey: .renderModel) ?? .h3
    }
}

/// Turns a shot into an H3 prompt: FL2VA 3-section format by default, or structured 6-section raw H3 prompt
/// when RefPack references are attached (`allowRawPrompt = true` preserves dialogue and music).
public enum ShotPromptCompiler {
    static let sectionKeys = ["integrated_multimodal_description", "overall_soundscape", "non_diegetic_music"]
    static let referenceSectionKeys = [
        "subject_definitions", "summary", "retention_analysis",
        "detailed_description", "overall_soundscape", "non_diegetic_music",
    ]
    private static let rawOnlySectionKeys: Set<String> = [
        "subject_definitions", "summary", "retention_analysis", "detailed_description",
    ]

    /// About 512 Qwen3 text tokens of English at 3.5 characters a token, erring short. ai-toolkit trains H3 with
    /// captions capped at 512 text tokens; ComfyUI's H3 encoder sets no limit of its own.
    static let maximumCharacters = 1800

    /// Blockout's notable subjects (`src/engine/prompt.ts`): whatever moves or carries a label, and every person,
    /// vehicle and animal. One step past Blockout, whatever the camera aims at or rides with is a subject too, so the
    /// prompt can name it. Everything else is a prop.
    static let subjectCategories: Set = ["people", "vehicles", "animals"]

    public static func facts(scene: PrevisScene, shotID: ShotID, catalog: ContentCatalog) throws -> PromptFacts {
        try facts(scene: scene, shotID: shotID, catalog: catalog, referenceMap: nil)
    }

    public static func facts(
        scene: PrevisScene,
        shotID: ShotID,
        catalog: ContentCatalog,
        referenceMap: ShotReferenceMap?,
        cast: [PromptFacts.CastReference] = [],
        keys: PromptFacts.KeyframeMode? = nil,
        style: String? = nil,
        sound: String? = nil,
        music: String? = nil
    ) throws -> PromptFacts {
        guard let shot = scene.shots.first(where: { $0.id == shotID }) else {
            throw ShotsMediaError("Scene \"\(scene.name)\" has no shot \(shotID).")
        }
        let camera = try CameraLegs.read(scene: scene, shotID: shotID, catalog: catalog)
        let take = scene.blocking.first { $0.id == shot.blockingTakeID }
        let marks = Dictionary(
            take?.tracks.map { ($0.entityID, $0.marks) } ?? [],
            uniquingKeysWith: { first, _ in first }
        )
        var subjects: [PromptFacts.Subject] = [], props: [String] = []
        // Reading the camera evaluated the scene, which refuses unknown assets, so every entity has one.
        for entity in scene.entities {
            guard let asset = catalog.asset(entity.assetID) else { continue }
            let entityMarks = marks[entity.id] ?? []
            guard !entityMarks.isEmpty || entity.label != nil || subjectCategories.contains(asset.category)
                || camera.subjects.contains(entity.id) || camera.focus
                .contains(where: { $0.entityID == entity.id }) || entity.referenceAssetSlug != nil
                || shot.dialogue.contains(where: { $0.speakerID == entity.id })
            else {
                // Blockout lists each noun once.
                if !props.contains(asset.promptNoun) { props.append(asset.promptNoun) }
                continue
            }
            subjects.append(PromptFacts.Subject(
                entityID: entity.id,
                noun: asset.promptNoun,
                appearance: shot.notes.characters.first { $0.entityID == entity.id }?.appearance,
                marks: entityMarks.filter { $0.time <= shot.duration }.map {
                    PromptFacts.Mark(frame: FrameGrid.frame(atTime: $0.time), gait: $0.gait)
                }
            ))
        }
        let references = promptReferences(for: shot.model, referenceMap: referenceMap)
        let resolvedCast = ltxCast(for: shot.model, referenceMap: referenceMap, cast: cast)
        let resolvedKeys: PromptFacts.KeyframeMode? = shot.model == .ltx25 ? keys : nil
        let pictureTimes: [Double] = switch resolvedKeys {
        case .some(.none): []
        case .first: [0]
        case .firstAndLast, nil: [0, shot.duration]
        }
        return PromptFacts(
            sceneRevision: scene.revision,
            frameCount: shot.frameCount,
            canvas: shot.canvas,
            duration: shot.duration,
            pictureTimes: pictureTimes,
            keys: resolvedKeys,
            middleGuides: shot.guideFrames,
            sensor: shot.camera.sensor,
            cameraRig: shot.camera.rig,
            cameraLegs: camera.legs,
            cameraCuts: camera.cuts.map { (FrameGrid.time(ofFrame: $0) * 1000).rounded() / 1000 },
            focus: camera.focus,
            cameraSubjects: camera.subjects,
            shake: camera.shake,
            subjects: subjects,
            props: props,
            lighting: words(for: scene.lighting),
            style: shot.model == .ltx25 ? style : nil,
            setting: shot.notes.description,
            sound: shot.model == .ltx25 ? mergeDirection(shot.notes.sound, sound) : shot.notes.sound,
            music: shot.model == .ltx25 ? mergeDirection(shot.notes.music, music) : shot.notes.music,
            references: references,
            cast: resolvedCast,
            dialogue: PromptFacts.Dialogue.lines(
                in: shot, subjects: subjects, references: references, cast: resolvedCast
            ),
            renderModel: shot.model
        )
    }

    private static func promptReferences(
        for model: ShotRenderModel,
        referenceMap: ShotReferenceMap?
    ) -> [PromptFacts.Reference] {
        guard model != .ltx25 else { return [] }
        return (referenceMap?.orderedForPrompt ?? []).map { group in
            PromptFacts.Reference(
                slug: group.slug,
                name: group.name,
                role: group.role,
                roleID: group.roleID,
                subjectID: group.subjectID,
                subjectTag: group.subjectTag,
                tags: group.tags,
                description: group.description,
                entityIDs: group.entityIDs,
                videos: group.videos
            )
        }
    }

    private static func ltxCast(
        for model: ShotRenderModel,
        referenceMap: ShotReferenceMap?,
        cast: [PromptFacts.CastReference]
    ) -> [PromptFacts.CastReference] {
        guard model == .ltx25 else { return [] }
        if !cast.isEmpty { return cast }
        return (referenceMap?.orderedForPrompt ?? []).map { group in
            PromptFacts.CastReference(
                slug: group.slug,
                name: group.name,
                role: group.role,
                description: group.description,
                entityIDs: group.entityIDs
            )
        }
    }

    /// Blockout's words for each lighting preset (`LIGHTING_WORDS` in `src/engine/prompt.ts`).
    static func words(for lighting: LightingPreset) -> String {
        switch lighting {
        case .day: "soft daylight"
        case .goldenHour: "warm golden-hour light"
        case .night: "night, cool moonlit ambience"
        case .interiorWarm: "warm interior lighting"
        case .interiorCool: "cool interior lighting"
        }
    }

    /// True when the prompt uses structured H3 RefPack sections or attaches RefPack references, requiring
    /// `allowRawPrompt = true` so `ComfyUI-MiniMax-H3-RefPacks` never appends `No dialogue.` / `No music is
    /// requested.`.
    public static func requiresRawPrompt(_ prompt: ShotPrompt, facts: PromptFacts? = nil) -> Bool {
        if let facts, !facts.references.isEmpty { return true }
        return prompt.sections.contains { rawOnlySectionKeys.contains($0.key) }
    }

    /// Unique `<Subject n>`, `<Picture n>`, `<Video n>` and `<Audio n>` tags in order of appearance.
    public static func nativeTags(in text: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for match in text.matches(of: /<(Subject|Picture|Video|Audio) (\d+)>/) {
            let tag = String(match.output.0)
            if seen.insert(tag).inserted { result.append(tag) }
        }
        return result
    }

    /// Unique RefPack role alias tags (`<Character n>`, `<Item n>`, `<Outfit n>`, `<Location n>`, `<Motion n>`,
    /// `<Style n>`, `<Picture N>`) that `ComfyUI-MiniMax-H3-RefPacks` does NOT expand under `Allow Raw Prompt`.
    public static func aliasTags(in text: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for match in text.matches(of: /<(?:(Character|Item|Outfit|Location|Motion|Style) (\d+)|Picture N)>/) {
            let tag = String(match.output.0)
            if seen.insert(tag).inserted { result.append(tag) }
        }
        return result
    }

    /// Missing native reference tags and unexpanded alias tags (when `Allow Raw Prompt` applies).
    public static func referenceTagProblems(_ prompt: ShotPrompt, referenceMap: ShotReferenceMap?) -> [String] {
        var problems: [String] = []
        let validTags = referenceMap?.allValidNativeTags ?? []
        for tag in nativeTags(in: prompt.text) where !validTags.contains(tag) {
            problems.append(
                "The prompt refers to \(tag), which is not in this shot's reference map; write the prompt again."
            )
        }
        if requiresRawPrompt(prompt) || referenceMap?.allowRawPromptRequired == true {
            for alias in aliasTags(in: prompt.text) {
                problems.append(
                    "The prompt uses \(alias), which isn't expanded under Allow Raw Prompt; "
                        + "use native <Subject n>, <Picture n>, <Video n>, or <Audio n> tags instead."
                )
            }
        }
        return problems
    }

    /// What stands between a stored prompt and a package, as sentences for the user: stale revision, length,
    /// and any missing native reference tag or unexpanded raw-mode alias tag.
    public static func problems(
        _ prompt: ShotPrompt,
        scene: PrevisScene,
        referenceMap: ShotReferenceMap? = nil
    ) -> [String] {
        var problems: [String] = []
        if prompt.sceneRevision < scene.revision {
            problems.append(
                "The prompt was written from revision \(prompt.sceneRevision) of the scene, which is now at "
                    + "revision \(scene.revision), so it may not match the blocking; write it again."
            )
        }
        if prompt.text.count > maximumCharacters {
            problems.append(
                "The prompt is \(prompt.text.count) characters, over the \(maximumCharacters) that keep it within "
                    + "the 512 text tokens H3 adapters are trained on; shorten it."
            )
        }
        problems += referenceTagProblems(prompt, referenceMap: referenceMap)
        return problems
    }

    /// Asks the endpoint to write the prompt under model-specific instructions:
    /// - MiniMax H3: Cockpit `h3-prompt-writing` skill + 3-section FL2VA or 6-section RefPack schema.
    /// - LTX-2.5: continuous audiovisual prose with no H3 markers, field labels or reference tags.
    public static func write(_ facts: PromptFacts, endpoint: ResolvedEndpoint) async throws -> ShotPrompt {
        if facts.renderModel == .ltx25 {
            return try await writeLTX(facts, endpoint: endpoint)
        }
        guard facts.references.isEmpty else {
            return try await ReferencePromptTemplate.write(facts, endpoint: endpoint)
        }
        guard let directory = Bundle.module.url(
            forResource: "h3-shot-prompt", withExtension: nil, subdirectory: "Resources/Skills"
        ) else { throw ShotsMediaError("The bundled h3-shot-prompt skill is missing from this build.") }
        let skill = try H3PromptSkill.instructions(hasReferences: false, isLongTake: false)
        let task = try Skills.load(directory).instructions()
        let factsJSON = try facts.modelFactsJSON()
        let stage = StructuredStage<WrittenSections>(
            name: "shot prompt", endpoint: endpoint, schemaName: WrittenSections.schemaName,
            schema: WrittenSections.jsonSchema
        )
        // The header and the section keys share the budget with the sections.
        let budget = maximumCharacters - header(facts).count - sectionKeys.map { $0.count + 4 }.reduce(0, +)
        let dialogue = facts.dialogueText
        let run = try await stage.run(
            instructions: skill + "\n\n" + task,
            messages: [.user(
                "Write the three sections for this shot, under \(max(1, budget - dialogue.count)) characters together. "
                    + facts.dialogueInstruction + "Its facts:\n\n" + factsJSON
            )],
            validate: { $0.problems }
        )
        return assemble(
            facts, sections: run.output.texts, writtenBy: endpoint.requested, servedModel: run.servedModel
        )
    }

    private static func writeLTX(_ facts: PromptFacts, endpoint: ResolvedEndpoint) async throws -> ShotPrompt {
        let instructions = try LTXPromptSkill.instructions()
        let factsJSON = try facts.ltxFactsJSON()
        let requiredDialogue = facts.dialogue ?? []
        let stage = StructuredStage<WrittenLTXPrompt>(
            name: "LTX-2.5 shot prompt",
            endpoint: endpoint,
            schemaName: WrittenLTXPrompt.schemaName,
            schema: WrittenLTXPrompt.jsonSchema
        )
        let dialogueGuidance = requiredDialogue.isEmpty
            ? "Do not invent spoken dialogue. "
            : "Preserve every spoken line in `dialogue` verbatim in quotation marks with its speaker, "
            + "without omitting or duplicating any line. "
        let run = try await stage.run(
            instructions: instructions,
            messages: [.user(
                "Write one continuous LTX-2.5 audiovisual description for this shot, under \(maximumCharacters) "
                    + "characters. " + dialogueGuidance + "Its facts:\n\n" + factsJSON
            )],
            validate: { $0.problems(requiredDialogue: requiredDialogue) }
        )
        let body = run.output.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return ShotPrompt(
            sections: [],
            text: body,
            sceneRevision: facts.sceneRevision,
            writtenBy: endpoint.requested,
            servedModel: run.servedModel
        )
    }

    /// FL2VA's picture-alignment line, with Picture 2 at the last frame's time to two decimals.
    static func header(_ facts: PromptFacts) -> String {
        let lastShot = (facts.cameraCuts?.count ?? 0) + 1
        return "How the reference pictures align with the target video — Picture 1 (from Shot 1) aligns with the "
            + "0.00-second mark of the target video; Picture 2 (from Shot \(lastShot)) aligns with the "
            + "\(String(format: "%.2f", facts.duration))-second mark of the target video."
    }

    static func assemble(
        _ facts: PromptFacts, sections: [String], writtenBy: String, servedModel: String? = nil
    ) -> ShotPrompt {
        let keyed = facts.promptSections(
            keys: sectionKeys,
            texts: sections,
            dialogueKey: "integrated_multimodal_description"
        )
        let text = ([header(facts)] + keyed.map { "\($0.key): \($0.text)" }).joined(separator: "\n\n")
        return ShotPrompt(
            sections: keyed, text: text, sceneRevision: facts.sceneRevision, writtenBy: writtenBy,
            servedModel: servedModel
        )
    }

    static func assembleReference(
        _ facts: PromptFacts, sections: [String], writtenBy: String, servedModel: String? = nil
    ) -> ShotPrompt {
        let keyed = facts.promptSections(keys: referenceSectionKeys, texts: sections, dialogueKey: "overall_soundscape")
        let text = keyed.map { "\($0.key):\n\($0.text)" }.joined(separator: "\n\n")
        return ShotPrompt(
            sections: keyed, text: text, sceneRevision: facts.sceneRevision, writtenBy: writtenBy,
            servedModel: servedModel
        )
    }
}
