import Foundation

/// A button that asks a model, described: what the model is told to do, the facts it gets and how much of them.
/// `ModelList.json` holds the facts and the limit beside the job's model, and `JobInstructions` holds the words.
/// The form of the answer is Swift, next to the type it is read into, so the two can't drift apart.
public struct ModelBrief: Sendable {
    public let job: ModelJob
    /// A button can add what only it knows, such as the rules of the render model it writes for.
    public var instructions: String
    /// The most important first.
    public let facts: [ModelFact.Kind]
    /// How much text the facts may add up to, in characters.
    public let limit: Int

    /// Reads the facts in order and keeps each one that still fits. One that doesn't fit is left out whole, so a
    /// model never quotes from half a text. A fact the film doesn't have is normal and isn't mentioned.
    ///
    /// `takes` is what the chosen model can take in. Nil when nobody knows. A clip is never left out for that,
    /// because a model that can't watch one is sent still frames of it. Sound goes only to a model known to hear,
    /// because a lab refuses the whole request otherwise.
    public func gather(
        takes: Set<ModelMedia>? = nil,
        isolation _: isolated (any Actor)? = #isolation,
        read: (ModelFact.Kind) async throws -> [ModelFact]
    ) async throws -> ModelFacts {
        var result = ModelFacts()
        var room = limit
        for kind in facts {
            try Task.checkCancellation()
            let found: [ModelFact]
            do { found = try await read(kind) } catch is CancellationError { throw CancellationError() } catch {
                result.leftOut.append(.init(name: kind.title, reason: .unreadable(error.localizedDescription)))
                continue
            }
            for fact in found {
                if let media = fact.media, !Self.fits(media, takes) {
                    result.leftOut.append(.init(name: fact.name, reason: .cannotTake(media)))
                } else if fact.size > room {
                    result.leftOut.append(.init(name: fact.name, reason: .noRoom))
                } else {
                    room -= fact.size
                    result.sent.append(fact)
                }
            }
        }
        return result
    }

    private static func fits(_ media: ModelMedia, _ takes: Set<ModelMedia>?) -> Bool {
        switch media {
        case .clips: true
        case .pictures: takes?.contains(media) ?? true
        case .sound: takes?.contains(media) ?? false
        }
    }

    /// Asks once, and once more when the answer doesn't fit the form. After that it throws, and nothing was changed.
    ///
    /// `subject` is what the job is about. It is always sent whole.
    public func ask<Reply>(
        _ subject: [UserContent], knowing facts: ModelFacts = ModelFacts(), for form: AnswerForm<Reply>,
        from endpoint: ResolvedEndpoint
    ) async throws -> StageRun<Reply> {
        let stage = StructuredStage<Reply>(
            name: job.rawValue, endpoint: endpoint, schemaName: form.name, schema: form.schema
        )
        return try await stage.run(
            instructions: instructions, messages: [.user(subject + facts.sent.flatMap(\.message))],
            validate: form.problems
        )
    }
}

/// The form a model's answer has to have.
public struct AnswerForm<Reply: Decodable & Sendable>: Sendable {
    let name: String
    let schema: JSONValue
    /// What is wrong with an answer, in words the model can act on. Empty when it can be used.
    let problems: @Sendable (Reply) -> [String]

    public init(
        name: String, schema: JSONValue, problems: @escaping @Sendable (Reply) -> [String] = { _ in [] }
    ) {
        self.name = name
        self.schema = schema
        self.problems = problems
    }
}

/// An answer that is only text.
public struct PlainAnswer: Decodable, Sendable {
    public let text: String
}

public extension AnswerForm where Reply == PlainAnswer {
    /// Text that isn't empty.
    static func text(problems: @escaping @Sendable (String) -> [String] = { _ in [] }) -> Self {
        Self(name: "Answer", schema: .strictObject([("text", .object(["type": .string("string")]))])) { answer in
            answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? ["Put the answer in text. It was empty."] : problems(answer.text)
        }
    }
}
