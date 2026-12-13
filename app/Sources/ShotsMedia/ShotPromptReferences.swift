import ConceptCore
import Foundation
import PrevisCore

/// The model's reply for standard 3-section FL2VA prompts.
struct WrittenSections: Decodable, Sendable {
    static let schemaName = "ShotPromptSections"
    static let jsonSchema: JSONValue = .object([
        "type": .string("object"),
        "title": .string(schemaName),
        "properties": .object([
            "integrated_multimodal_description": .object([
                "type": .string("string"),
                "description": .string(
                    "Begins with [Shot 1]: the path from Picture 1 to Picture 2, with the camera move."
                ),
            ]),
            "overall_soundscape": .object([
                "type": .string("string"),
                "description": .string("Ambient sound, action sounds and non-verbal human sounds across the clip."),
            ]),
            "non_diegetic_music": .object([
                "type": .string("string"),
                "description": .string("Music only the audience hears, or N/A."),
            ]),
        ]),
        "required": .array([
            .string("integrated_multimodal_description"), .string("overall_soundscape"), .string("non_diegetic_music"),
        ]),
        "additionalProperties": .bool(false),
    ])

    var integratedMultimodalDescription: String
    var overallSoundscape: String
    var nonDiegeticMusic: String

    private enum CodingKeys: String, CodingKey {
        case integratedMultimodalDescription = "integrated_multimodal_description"
        case overallSoundscape = "overall_soundscape"
        case nonDiegeticMusic = "non_diegetic_music"
    }

    var texts: [String] {
        [integratedMultimodalDescription, overallSoundscape, nonDiegeticMusic].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Empty sections, and sections that repeat their own key, go back to the model once.
    var problems: [String] {
        zip(ShotPromptCompiler.sectionKeys, texts).compactMap { key, text in
            if text.isEmpty { return "\(key) is empty." }
            return text.hasPrefix("\(key):") ? "Write \(key) without repeating its key." : nil
        }
    }
}

/// The model's reply for structured 6-section H3 RefPack prompts (`allowRawPrompt = true`).
struct WrittenReferenceSections: Decodable, Sendable {
    static let schemaName = "ShotReferencePromptSections"
    static let jsonSchema: JSONValue = .object([
        "type": .string("object"),
        "title": .string(schemaName),
        "properties": .object([
            "subject_definitions": .object([
                "type": .string("string"),
                "description": .string(
                    "One line per reference binding each <Subject n>, <Picture n>, <Video n> and <Audio n>."
                ),
            ]),
            "summary": .object([
                "type": .string("string"),
                "description": .string("One or two sentences summarizing the shot using the native tags."),
            ]),
            "retention_analysis": .object([
                "type": .string("string"),
                "description": .string(
                    "What identity, object, outfit, location or audio details must stay consistent."
                ),
            ]),
            "detailed_description": .object([
                "type": .string("string"),
                "description": .string("Continuous description of the shot action, staging, lighting and camera move."),
            ]),
            "overall_soundscape": .object([
                "type": .string("string"),
                "description": .string("Dialogue, ambient sound, action sounds and referenced <Audio n> cues."),
            ]),
            "non_diegetic_music": .object([
                "type": .string("string"),
                "description": .string("Score or music only the audience hears, or N/A."),
            ]),
        ]),
        "required": .array([
            .string("subject_definitions"), .string("summary"), .string("retention_analysis"),
            .string("detailed_description"), .string("overall_soundscape"), .string("non_diegetic_music"),
        ]),
        "additionalProperties": .bool(false),
    ])

    var subjectDefinitions: String
    var summary: String
    var retentionAnalysis: String
    var detailedDescription: String
    var overallSoundscape: String
    var nonDiegeticMusic: String

    private enum CodingKeys: String, CodingKey {
        case subjectDefinitions = "subject_definitions"
        case summary
        case retentionAnalysis = "retention_analysis"
        case detailedDescription = "detailed_description"
        case overallSoundscape = "overall_soundscape"
        case nonDiegeticMusic = "non_diegetic_music"
    }

    var texts: [String] {
        [
            subjectDefinitions, summary, retentionAnalysis,
            detailedDescription, overallSoundscape, nonDiegeticMusic,
        ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func problems(validTags: Set<String>) -> [String] {
        var issues = zip(ShotPromptCompiler.referenceSectionKeys, texts).compactMap { key, text -> String? in
            if text.isEmpty { return "\(key) is empty." }
            return text.hasPrefix("\(key):") ? "Write \(key) without repeating its key." : nil
        }
        let combined = texts.joined(separator: "\n")
        for tag in ShotPromptCompiler.nativeTags(in: combined) where !validTags.contains(tag) {
            issues.append("Do not use \(tag); it is not in this shot's reference map.")
        }
        for alias in ShotPromptCompiler.aliasTags(in: combined) {
            issues.append("Replace \(alias) with its native <Subject n>, <Picture n>, <Video n>, or <Audio n> tag.")
        }
        return issues
    }
}

/// Compiles structured 6-section H3 RefPack prompts (`allowRawPrompt = true`) offline or via an LLM endpoint.
enum ReferencePromptTemplate {
    static func compile(_ facts: PromptFacts) -> ShotPrompt {
        ShotPromptCompiler.assembleReference(
            facts,
            sections: [
                subjectDefinitions(facts.references),
                summary(facts),
                retentionAnalysis(facts.references),
                detailedDescription(facts),
                soundscape(facts),
                PromptTemplate.music(facts),
            ],
            writtenBy: "template"
        )
    }

    static func write(_ facts: PromptFacts, endpoint: ResolvedEndpoint) async throws -> ShotPrompt {
        let factsJSON = try facts.modelFactsJSON()
        let validTags = validNativeTags(in: facts.references)
        let stage = StructuredStage<WrittenReferenceSections>(
            name: "shot reference prompt",
            endpoint: endpoint,
            schemaName: WrittenReferenceSections.schemaName,
            schema: WrittenReferenceSections.jsonSchema
        )
        let overhead = ShotPromptCompiler.referenceSectionKeys.map { $0.count + 4 }.reduce(0, +)
        let budget = max(1, ShotPromptCompiler.maximumCharacters - overhead - facts.dialogueText.count)
        let instructions = """
        Write a structured 6-section MiniMax H3 raw reference prompt (`subject_definitions`, `summary`, \
        `retention_analysis`, `detailed_description`, `overall_soundscape`, `non_diegetic_music`).
        Bind every native tag in `facts.references` (`<Subject n>`, `<Picture n>`, `<Video n>`, `<Audio n>`) \
        to its asset description in `subject_definitions`. Never invent tags outside `facts.references`. \
        Let the references establish appearance. Keep explicit directions and changes from the shot facts. \
        Never invent visual details from an asset name or repeat the definitions in the action. \
        For `character` roles preserve face/hair/body; for `subject` roles (creatures/non-human) preserve \
        defining visual features without assuming human traits; for `item` roles preserve object shape and materials. \
        Preserve dialogue and sound in `overall_soundscape` and soundtrack in `non_diegetic_music` (or `N/A`).
        """
        let run = try await stage.run(
            instructions: instructions,
            messages: [.user(
                "Write the six sections for this shot, under \(budget) characters together. "
                    + facts.dialogueInstruction + "Its facts:\n\n" + factsJSON
            )],
            validate: { $0.problems(validTags: validTags) }
        )
        return ShotPromptCompiler.assembleReference(facts, sections: run.output.texts, writtenBy: endpoint.requested)
    }

    static func sharedSections(for references: [PromptFacts.Reference], setting: String = "") -> [String] {
        guard !references.isEmpty else { return [] }
        return [
            "subject_definitions: \(subjectDefinitions(references))",
            "summary: \(summary(for: references, setting: setting))",
            "retention_analysis: \(retentionAnalysis(references))",
        ]
    }

    static func subjectDefinitions(_ references: [PromptFacts.Reference]) -> String {
        let visuals = references.filter { $0.role != .audio }
        return references.map { ref in
            let tags = joinTags(ref.tags)
            let supplies = ref.tags.count == 1 ? "supplies" : "supply"
            let defines = ref.tags.count == 1 ? "defines" : "define"
            let detail = PromptTemplate.sentence(ref.description)
            let subjectTag = ref.subjectTag ?? "<Subject \(ref.roleID)>"
            switch ref.role {
            case .character:
                let tail = detail.map { " \($0)" } ?? ""
                return "\(subjectTag) is the person shown in \(tags).\(tail)"
            case .subject:
                let tail = detail.map { " \($0)" } ?? " Preserve its defining visual features."
                return "\(subjectTag) is one subject shown in \(tags).\(tail)"
            case .item:
                let tail = detail.map { " \($0)" } ?? " Preserve its shape, proportions, colors and materials."
                return "\(subjectTag) is one object shown in \(tags).\(tail)"
            case .outfit:
                return detail.map { "\(tags) \(supplies) the outfit reference: \($0)" }
                    ?? "\(tags) \(supplies) the outfit only."
            case .location:
                return detail.map { "\(tags) \(defines) the location, environment and architecture: \($0)" }
                    ?? "\(tags) \(defines) the location, environment and architecture."
            case .style:
                return detail.map { "\(tags) \(supplies) the visual style reference: \($0)" }
                    ?? "\(tags) \(supplies) the visual style reference without defining an additional subject."
            case .motion:
                return detail.map { "\(tags) \(supplies) the requested motion, poses and movement: \($0)" }
                    ?? "\(tags) \(supplies) the requested motion, poses and movement."
            case .video:
                return detail.map { "\(tags) \(supplies) the source performance and movement: \($0)" }
                    ?? "\(tags) \(supplies) the source performance and movement."
            case .audio:
                // A companion voice shares its asset's text. Bind it to the performer without repeating it.
                let visual = visuals.first { $0.slug == ref.slug }
                let target = visual?.subjectTag.map { " for \($0)" } ?? ""
                let tail = visual?.description == ref.description ? nil : detail
                return "\(tags) \(supplies) an audio reference\(target)" + (tail.map { ": \($0)" } ?? ".")
            case .reference:
                return detail.map { "\(tags) \(supplies) a visual reference: \($0)" }
                    ?? "\(tags) \(supplies) a visual reference."
            }
        }.joined(separator: "\n")
    }

    static func retentionAnalysis(_ references: [PromptFacts.Reference]) -> String {
        var lines: [String] = []
        for ref in references {
            let tags = joinTags(ref.tags)
            switch ref.role {
            case .character:
                if let tag = ref.subjectTag {
                    lines.append("\(tag): preserve identity, face, hair and body proportions.")
                }
            case .subject:
                if let tag = ref.subjectTag {
                    lines.append("\(tag): preserve defining visual features, silhouette and proportions.")
                }
            case .item:
                if let tag = ref.subjectTag {
                    lines.append("\(tag): preserve object identity, shape, proportions, colors and materials.")
                }
            case .location:
                lines.append("\(tags): maintain the referenced location architecture and environment.")
            case .outfit:
                lines.append("\(tags): keep the referenced outfit garments and details consistent.")
            case .style:
                lines.append("\(tags): preserve the referenced aesthetic, palette and lighting mood.")
            case .motion, .video:
                lines.append("\(tags): follow the referenced movement and temporal structure.")
            case .audio:
                lines.append("\(tags): retain the referenced vocal timbre or audio texture.")
            case .reference:
                lines.append("\(tags): preserve the referenced visual details.")
            }
        }
        return lines.isEmpty ? "Preserve the explicitly referenced visual content." : lines.joined(separator: "\n")
    }

    private static func summary(for references: [PromptFacts.Reference], setting: String) -> String {
        if let line = PromptTemplate.sentence(setting) { return line }
        let subjects = references.compactMap(\.subjectTag)
        let locations = references.filter { $0.role == .location }.flatMap(\.tags)
        let cast = subjects.isEmpty ? "" : " of \(PromptTemplate.list(subjects))"
        let place = locations.isEmpty ? "" : " in the location shown in \(joinTags(locations))"
        let fallback = cast.isEmpty && place.isEmpty ? " matching the attached references" : ""
        return "[reference generation] One continuous shot\(cast)\(place)\(fallback)."
    }

    private static func summary(_ facts: PromptFacts) -> String {
        let scene = summary(for: facts.references, setting: facts.setting)
        return scene + " " + PromptTemplate.camera(facts.cameraLegs, around: cameraTarget(facts))
    }

    private static func detailedDescription(_ facts: PromptFacts) -> String {
        let subjectTagsByEntity = entitySubjectTags(in: facts.references)
        let fallbackNames = PromptTemplate.references(facts.subjects)
        var sentences: [String] = []
        if let light = PromptTemplate.sentence(facts.lighting) {
            sentences.append(light.prefix(1).uppercased() + light.dropFirst())
        }
        if let setting = PromptTemplate.sentence(facts.setting) {
            sentences.append(setting)
        }
        for ref in facts.references where ref.role == .location {
            sentences.append("The action takes place in the location shown in \(joinTags(ref.tags)).")
        }
        for ref in facts.references where ref.role == .outfit {
            sentences.append(ShotPromptCompiler.outfitReference(tags: ref.tags))
        }
        for ref in facts.references where ref.role == .style {
            sentences.append("Visual rendering matches the style of \(joinTags(ref.tags)).")
        }
        for ref in facts.references where ref.role == .motion || ref.role == .video {
            sentences.append("Movement follows \(joinTags(ref.tags)).")
        }
        var mentionedSubjects: Set<String> = []
        for (subject, fallback) in zip(facts.subjects, fallbackNames) {
            let who = subjectTagsByEntity[subject.entityID] ?? fallback
            if let tag = subjectTagsByEntity[subject.entityID] { mentionedSubjects.insert(tag) }
            sentences.append("\(who) \(PromptTemplate.actions(subject.marks)).")
        }
        for ref in facts.references {
            if let tag = ref.subjectTag, !mentionedSubjects.contains(tag) {
                sentences.append("\(tag) is present in the frame.")
            }
        }
        if !facts.props.isEmpty {
            sentences
                .append("The scene also holds \(PromptTemplate.list(facts.props.map { PromptTemplate.article($0) })).")
        }
        sentences.append(PromptTemplate.camera(facts.cameraLegs, around: cameraTarget(facts)))
        if let shake = facts.shake {
            sentences.append("The camera shakes \(shake == .strong ? "strongly" : "slightly").")
        }
        return sentences.joined(separator: " ")
    }

    private static func soundscape(_ facts: PromptFacts) -> String {
        let audioTags = facts.references.filter { $0.role == .audio }.flatMap(\.tags)
        if let sound = PromptTemplate.sentence(facts.sound) {
            guard !audioTags.isEmpty, !audioTags.contains(where: { sound.contains($0) }) else { return sound }
            return "\(sound) Match the audio reference in \(joinTags(audioTags))."
        }
        if !audioTags.isEmpty {
            return "Follow the audio reference in \(joinTags(audioTags)) over quiet room tone."
        }
        return PromptTemplate.soundscape(facts)
    }

    static func entitySubjectTags(in references: [PromptFacts.Reference]) -> [EntityID: String] {
        var result: [EntityID: String] = [:]
        for ref in references {
            guard let tag = ref.subjectTag else { continue }
            for id in ref.entityIDs where result[id] == nil {
                result[id] = tag
            }
        }
        return result
    }

    private static func cameraTarget(_ facts: PromptFacts) -> (name: String, plural: Bool) {
        let tagsByEntity = entitySubjectTags(in: facts.references)
        let fallback = zip(facts.subjects, PromptTemplate.references(facts.subjects).map { "the" + $0.dropFirst(3) })
        let aimed = facts.cameraSubjects.compactMap { id -> String? in
            if let tag = tagsByEntity[id] { return tag }
            return fallback.first { $0.0.entityID == id }?.1
        }
        if !aimed.isEmpty { return (PromptTemplate.list(aimed), aimed.count > 1) }
        return PromptTemplate.target(facts)
    }

    private static func validNativeTags(in references: [PromptFacts.Reference]) -> Set<String> {
        var tags: Set<String> = []
        for ref in references {
            if let subjectTag = ref.subjectTag { tags.insert(subjectTag) }
            tags.formUnion(ref.tags)
        }
        return tags
    }

    private static func joinTags(_ tags: [String]) -> String {
        tags.joined(separator: " and ")
    }
}

public extension ShotPromptCompiler {
    /// Shared H3 Ref2VA reference sections (`subject_definitions`, `summary`, `retention_analysis`) built directly
    /// from the shot's resolved RefPack map and each RefPack's stored text.
    static func sharedReferenceSections(
        for referenceMap: ShotReferenceMap,
        setting: String = ""
    ) -> [String] {
        let references = referenceMap.orderedForPrompt.map { group in
            PromptFacts.Reference(
                slug: group.slug,
                name: group.name,
                role: group.role,
                roleID: group.roleID,
                subjectID: group.subjectID,
                subjectTag: group.subjectTag,
                tags: group.tags,
                description: group.description,
                entityIDs: group.entityIDs
            )
        }
        return ReferencePromptTemplate.sharedSections(for: references, setting: setting)
    }

    package static func outfitReference(tags: [String], wearer: String? = nil) -> String {
        let subject = wearer.map { "\($0) wears" } ?? "Wardrobe follows"
        return "\(subject) the outfit in \(tags.joined(separator: " and "))."
    }

    /// Recover the native fields from editable Ref2VA text so the graph can route each section.
    static func referenceSections(in text: String) -> [PromptSection] {
        let headings = text.matches(of: /(?m)^([a-z_]+):/).filter {
            referenceSectionKeys.contains(String($0.output.1))
        }
        guard let first = headings.first,
              text[..<first.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              headings.contains(where: { $0.output.1 == "detailed_description" }) else { return [] }
        return zip(headings, headings.dropFirst().map(\.range.lowerBound) + [text.endIndex]).map { heading, end in
            PromptSection(
                key: String(heading.output.1),
                text: text[heading.range.upperBound ..< end].trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }
}
