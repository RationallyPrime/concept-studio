import ConceptCore
import Foundation

/// Loads the bundled `ltx-shot-prompt` skill shared by the Blockout inspector and Production.
public enum LTXPromptSkill {
    public static let name = "ltx-shot-prompt"

    public static func resourceURL() throws -> URL {
        guard let url = Bundle.module.url(
            forResource: name, withExtension: nil, subdirectory: "Resources/Skills"
        ) else {
            throw ShotsMediaError("The bundled \(name) skill is missing from this build.")
        }
        return url
    }

    public static func instructions() throws -> String {
        try Skills.load(resourceURL()).instructions()
    }
}

/// The model's reply for single-paragraph LTX-2.5 prompts.
enum WrittenLTXPrompt {
    static let schemaName = "LTXShotPrompt"
    static let jsonSchema: JSONValue = .object([
        "type": .string("object"),
        "title": .string(schemaName),
        "properties": .object([
            "prompt": .object([
                "type": .string("string"),
                "description": .string(
                    "One continuous LTX-2.5 audiovisual description with no H3 markers, field labels or reference tags."
                ),
            ]),
        ]),
        "required": .array([.string("prompt")]),
        "additionalProperties": .bool(false),
    ])

    static func form(requiredDialogue: [PromptFacts.Dialogue]) -> AnswerForm<[String: String]> {
        AnswerForm(name: schemaName, schema: jsonSchema) {
            ShotPromptCompiler.ltxProblems(in: text($0), requiredDialogue: requiredDialogue)
        }
    }

    static func text(_ written: [String: String]) -> String {
        (written["prompt"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public extension ShotPromptCompiler {
    /// Shared validation for LTX-2.5 prompts used by both model generation and freeze.
    static func ltxProblems(
        in text: String,
        requiredDialogue: [PromptFacts.Dialogue] = []
    ) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ["prompt is empty."] }
        var issues: [String] = []
        if trimmed.range(
            of: #"<(Subject|Picture|Video|Audio)\s+\d+>"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            issues.append("Remove H3 reference tags (<Subject n>, <Picture n>, <Video n>, <Audio n>) for LTX-2.5.")
        }
        for alias in aliasTags(in: trimmed) {
            issues.append("Remove H3 reference alias \(alias); LTX-2.5 uses plain descriptions instead of tags.")
        }
        if trimmed.range(of: #"\[Shot\s+\d+\]"#, options: [.regularExpression, .caseInsensitive]) != nil {
            issues.append("Remove H3 [Shot N] markers; write one continuous LTX-2.5 description.")
        }
        let h3Fields = #"(?m)^\s*(integrated_multimodal_description|overall_soundscape|non_diegetic_music|"#
            + #"subject_definitions|summary|retention_analysis|detailed_description)\s*:"#
        if trimmed.range(of: h3Fields, options: .regularExpression) != nil {
            issues.append("Remove H3 field labels; write one continuous LTX-2.5 description.")
        }
        if trimmed.hasPrefix("How the reference pictures align") {
            issues.append("Remove the H3 picture alignment header for LTX-2.5.")
        }
        if trimmed.range(of: #"</?d>"#, options: [.regularExpression, .caseInsensitive]) != nil {
            issues.append("Remove H3 <d> dialogue tags; write spoken lines in plain quotes for LTX-2.5.")
        }
        issues += ltxDialogueCountProblems(in: trimmed, requiredDialogue: requiredDialogue)
        return issues
    }

    internal static func mergeDirection(_ base: String, _ addition: String?) -> String {
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAddition = addition?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedAddition.isEmpty { return base }
        if trimmedBase.isEmpty { return trimmedAddition }
        if trimmedBase.localizedCaseInsensitiveContains(trimmedAddition) { return trimmedBase }
        if trimmedAddition.localizedCaseInsensitiveContains(trimmedBase) { return trimmedAddition }
        return trimmedBase + "\n" + trimmedAddition
    }

    private static func ltxDialogueCountProblems(
        in text: String,
        requiredDialogue: [PromptFacts.Dialogue]
    ) -> [String] {
        var orderedLines: [String] = []
        var expectedCounts: [String: Int] = [:]
        for line in requiredDialogue where !line.text.isEmpty {
            if expectedCounts[line.text] == nil { orderedLines.append(line.text) }
            expectedCounts[line.text, default: 0] += 1
        }
        let utterances = quotedUtterances(in: text)
        var issues: [String] = []
        for lineText in orderedLines {
            let expected = expectedCounts[lineText] ?? 0
            let actual = utterances.count { $0 == lineText }
            if actual == 0 {
                issues.append("Keep the requested spoken line verbatim in quotes: “\(lineText)”.")
            } else if actual < expected {
                issues.append(
                    "Keep every occurrence of the requested spoken line verbatim in quotes "
                        + "(expected \(expected), found \(actual)): “\(lineText)”."
                )
            } else if actual > expected {
                issues.append(
                    "Do not duplicate the requested spoken line "
                        + "(expected \(expected), found \(actual)): “\(lineText)”."
                )
            }
        }
        return issues
    }

    private enum QuoteStyle {
        case straight
        case curly
        case icelandic

        func closes(with character: Character) -> Bool {
            switch self {
            case .straight: character == "\""
            case .curly: character == "\u{201D}"
            case .icelandic: character == "\u{201C}" || character == "\u{201D}"
            }
        }
    }

    /// Extracts quoted utterances from straight (`"..."`), curly (`“...”`), and Icelandic (`„...“` / `„...”`) quotes.
    private static func quotedUtterances(in text: String) -> [String] {
        var utterances: [String] = []
        var active: QuoteStyle?
        var buffer = ""
        for character in text {
            if let style = active {
                if style.closes(with: character) {
                    utterances.append(buffer)
                    buffer = ""
                    active = nil
                } else {
                    buffer.append(character)
                }
            } else {
                switch character {
                case "\"": active = .straight
                case "\u{201C}": active = .curly
                case "\u{201E}": active = .icelandic
                default: continue
                }
            }
        }
        return utterances
    }
}
