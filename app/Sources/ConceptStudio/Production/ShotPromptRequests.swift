import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// How every shot prompt is asked for. The render model's own skill says how to write one. The job's facts say what
/// the film around the shot already holds.
@MainActor extension StudioSession {
    /// Whether a model writes the prompt before a take is rendered.
    func rewritesPrompts(for recipe: ShotRecipe) -> Bool {
        rewriteShortShotPrompts || recipe == .longTake
    }

    /// The rewrite before a take. Nil when the person's own words are rendered.
    func shotPromptWriter(
        for recipe: ShotRecipe, about place: FactPlace, in film: FilmFacts,
        waitForDeadline: (@Sendable (ContinuousClock.Instant) async throws -> Void)? = nil,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) -> ShotPromptWriter.Write? {
        guard rewritesPrompts(for: recipe) else { return nil }
        return { input in
            let previous = self.message
            self.message = "Writing shot prompts…"
            defer { self.message = previous }
            let facts = try await self.shotPromptFacts(about: place, in: film)
            var written = try await self.writeShotPrompts(
                input, knowing: facts, film: film.project, waitForDeadline: waitForDeadline, transport: transport
            )
            written.leftOut = facts.leftOut.map(\.sentence)
            return written
        }
    }

    func shotPromptFacts(about place: FactPlace, in film: FilmFacts) async throws -> ModelFacts {
        try await gatherFacts(for: .writeShotPrompt) { try await film.read($0, about: place) }
    }

    /// One prompt for each window of a take, for H3.
    func writeShotPrompts(
        _ input: ShotPromptWriter.Input, knowing facts: ModelFacts = ModelFacts(), film: ProductionProject? = nil,
        waitForDeadline: (@Sendable (ContinuousClock.Instant) async throws -> Void)? = nil,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> ShotPromptWriter.Written {
        let instructions = try ShotPromptWriter.instructions(for: input)
        return try await ShotPromptWriter.withDeadline(waitForDeadline ?? untilPromptDeadline) {
            try await ShotPromptWriter.written(self.ask(
                .writeShotPrompt, about: [.text(input.message)], knowing: facts, adding: instructions,
                for: ShotPromptWriter.form(for: input), film: film, transport: transport
            ).output)
        }
    }

    /// The prompt for a staged shot, for H3 or LTX-2.5, which the person then reads and edits.
    func writeShotPrompt(
        _ shot: PromptFacts, knowing facts: ModelFacts = ModelFacts(), film: ProductionProject? = nil,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> ShotPrompt {
        let request = try ShotPromptCompiler.request(for: shot)
        let run = try await ask(
            .writeShotPrompt, about: [.text(request.message)], knowing: facts, adding: request.instructions,
            for: request.form, film: film, transport: transport
        )
        if !facts.leftOut.isEmpty {
            message = "The prompt was written without " + facts.leftOut.map(\.sentence).joined(separator: " ")
        }
        return request.prompt(from: run, model: model(for: .writeShotPrompt).model)
    }

    /// Time the person spends on a question from Studio isn't the model's.
    var untilPromptDeadline: @Sendable (ContinuousClock.Instant) async throws -> Void {
        { [filmSharing] in try await filmSharing.wait(until: $0) }
    }
}
