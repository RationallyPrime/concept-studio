import ConceptCore
import Foundation

enum PicturePrompt {
    static func improve(
        _ recipe: PictureRecipe,
        count: Int,
        marked: Bool,
        endpoint: ResolvedEndpoint
    ) async throws -> String {
        let guide = recipe.model == .banana ? "NanoBanana" : "Sunburst"
        guard let file = Bundle.module.url(forResource: guide, withExtension: "md") else {
            throw StudioError.message("The picture prompting guide is missing.")
        }
        let rules = try String(contentsOf: file, encoding: .utf8)
        let output = OutputRequest(name: "PicturePrompt", schema: .object([
            "type": .string("object"), "properties": .object(["prompt": .object(["type": .string("string")])]),
            "required": .array([.string("prompt")]), "additionalProperties": .bool(false),
        ]), mode: endpoint.outputMode)
        let instructions = """
        Write one concise image prompt for \(recipe.model.title) using the guide below.
        Keep the user's intent, quoted text and all preservation constraints. Do not invent details.
        The user has \(count) ordered pictures. You cannot see them. Return only the prompt in the prompt field.
        Frame \(recipe.shape.rawValue). Red markup on the first picture is \(marked ? "present" : "absent").
        \(rules)
        """
        let result = try await endpoint.client.request(
            instructions: instructions,
            messages: [ChatMessage(
                role: .user,
                content: [.text(recipe.prompt)]
            )],
            output: output,
            settings: endpoint.settings,
            onPartialText: nil
        )
        struct Response: Decodable { let prompt: String }
        let prompt = try JSONDecoder().decode(Response.self, from: Data(result.text.utf8)).prompt
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioError.message("The prompt model returned no text.")
        }
        return prompt
    }
}
