import ConceptCore
import Foundation
import PrevisCore

enum ShotPromptWriter {
    typealias Write = @MainActor (Input) async throws -> [String]

    static let timeout: Duration = .seconds(60)
    static let longTakeFailure = "Long takes need the prompt model. "
        + "Choose a working model under Prompt model in Settings."

    struct Input: Sendable {
        let scene: String
        let beatFrames: [Int]
        let windowSeconds: Double
        var handOverSeconds = ShotPlan.windowOverlap
        var referenceGlossary: [String] = []

        var message: String {
            let lengths = beatFrames.enumerated().map { index, frames in
                let beatSeconds = Double(frames) / Double(FrameGrid.fps)
                return "- Window \(index + 1): \(windowSeconds) seconds, action beat \(beatSeconds) seconds."
            }
            // Under the lead hand-off the earlier window owns this much sound at the start of each later beat.
            let overlap = beatFrames.count > 1
                ? [
                    "Hand-over: the first \(handOverSeconds) seconds of every beat after the first still sound as "
                        + "the beat before.",
                ] : []
            let references = referenceGlossary.isEmpty ? [] : ["RefPack labels:"] + referenceGlossary
            return (["Window count: \(beatFrames.count)"] + lengths + overlap + references).joined(separator: "\n")
                + "\n\nScene:\n" + scene
        }
    }

    static func write(
        _ input: Input,
        using endpoint: @escaping @MainActor () async throws -> ResolvedEndpoint,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        }
    ) async throws -> [String] {
        let deadline = ContinuousClock.now + timeout
        let (results, result) = AsyncStream<[String]?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let request = Task {
            await result.yield(try? generate(input, endpoint: endpoint()))
        }
        let timer = Task {
            try await waitForDeadline(deadline)
            result.yield(nil)
        }
        defer {
            result.finish()
            request.cancel()
            timer.cancel()
        }
        var iterator = results.makeAsyncIterator()
        let prompts = await iterator.next() ?? nil
        try Task.checkCancellation()
        guard let prompts else { throw Failure.unavailable }
        return prompts
    }

    enum Failure: Error { case unavailable }

    private static func generate(_ input: Input, endpoint: ResolvedEndpoint) async throws -> [String] {
        try Task.checkCancellation()
        guard let url = Bundle.module.url(forResource: "ShotPromptWriter", withExtension: "md") else {
            throw Failure.unavailable
        }
        let stage = StructuredStage<Reply>(
            name: "Shot prompt", endpoint: endpoint, schemaName: "ShotPrompts", schema: Reply.schema, retries: 0
        )
        let count = input.beatFrames.count
        let reply = try await stage.run(
            instructions: String(contentsOf: url, encoding: .utf8), messages: [.user(input.message)]
        ) { reply in
            guard reply.prompts.count == count, reply.prompts.allSatisfy({ !$0.isBlank }) else {
                return ["Return one nonempty prompt per window."]
            }
            func audioField(in prompt: String) -> Range<String.Index>? {
                prompt.range(
                    of: #"(?m)^\s*(overall_soundscape|non_diegetic_music)\s*:"#,
                    options: .regularExpression
                )
            }
            if count == 1 {
                let prompt = reply.prompts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let label = "integrated_multimodal_description:"
                let end = audioField(in: prompt)?.lowerBound ?? prompt.endIndex
                if !prompt.hasPrefix(label) || prompt[..<end].dropFirst(label.count).allSatisfy(\.isWhitespace) {
                    return ["Write a nonempty integrated_multimodal_description field."]
                }
            } else if reply.opening.isBlank {
                return ["Write the opening every window shares."]
            } else if (reply.prompts + [reply.opening]).contains(where: { audioField(in: $0) != nil }) {
                return ["Return action beats with shared audio left to the take."]
            }
            return []
        }
        let prompts = reply.output.prompts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard count > 1 else { return prompts }
        // Every window opens with the same tokens because the opening is written once and pasted, not repeated.
        let opening = reply.output.opening.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompts.map { opening + " " + $0 }
    }

    private struct Reply: Decodable {
        let opening: String
        let prompts: [String]

        static let schema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "opening": .object(["type": .string("string")]),
                "prompts": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
            ]),
            "required": .array([.string("opening"), .string("prompts")]),
            "additionalProperties": .bool(false),
        ])
    }
}
