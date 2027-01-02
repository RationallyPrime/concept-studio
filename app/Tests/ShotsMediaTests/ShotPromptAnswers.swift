import ConceptCore
import PrevisCore
@testable import ShotsMedia
import Testing

extension ShotPromptCompiler {
    /// Asks a stand-in model for a shot's prompt the way the app does, with only the skill as instructions.
    static func write(_ facts: PromptFacts, endpoint: ResolvedEndpoint) async throws -> ShotPrompt {
        let request = try request(for: facts)
        var brief = try #require(ModelList.bundled.brief(for: .writeShotPrompt))
        brief.instructions = request.instructions
        let run = try await brief.ask([.text(request.message)], for: request.form, from: endpoint)
        return request.prompt(from: run, model: endpoint.requested)
    }
}
