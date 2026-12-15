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
struct WrittenLTXPrompt: Decodable, Sendable {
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

    var prompt: String

    func problems(requiredDialogue: [PromptFacts.Dialogue] = []) -> [String] {
        ShotPromptCompiler.ltxProblems(in: prompt, requiredDialogue: requiredDialogue)
    }
}
