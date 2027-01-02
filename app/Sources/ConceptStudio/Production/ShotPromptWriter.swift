import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

enum ShotPromptWriter {
    typealias Write = @MainActor (Input) async throws -> Written

    struct Written: Sendable, Equatable, ExpressibleByArrayLiteral {
        var prompts: [String]
        /// The reference sections the input asked for, by key.
        var sections: [String: String] = [:]

        init(prompts: [String], sections: [String: String] = [:]) {
            self.prompts = prompts
            self.sections = sections
        }

        init(arrayLiteral prompts: String...) {
            self.prompts = prompts
        }
    }

    static let timeout: Duration = .seconds(60)
    static let longTakeFailure = "Long takes need a model to write them. "
        + "Under Models in Settings, choose one that works for Write shot prompts."

    static let clipFailure = "Editing or continuing a clip needs a model to say how. Under Models in Settings, "
        + "choose one that works and turn on Rewrite short shot prompts, or write all six H3 sections yourself."

    enum Continuity: String, Sendable, Equatable {
        case clip
        case oneTake = "one take"
    }

    struct Reference: Codable, Sendable, Equatable {
        var role: ReferenceAssetRole
        var name: String
        var tags: [String]
        var description: String = ""
        var videos: [ShotVideoReference]?
    }

    struct Input: Sendable {
        let scene: String
        let beatFrames: [Int]
        let windowSeconds: Double
        var handOverSeconds = ShotPlan.windowOverlap
        var continuity: Continuity?
        var style = ""
        var soundscape = ""
        var music = ""
        var referenceGlossary: [String] = []
        var references: [Reference] = []
        var facts: PromptFacts?
        /// Reference sections to write, because the shot edits or continues a clip and the director left them out.
        var sections: [String] = []

        var hasReferences: Bool {
            !references.isEmpty || !referenceGlossary.isEmpty
        }

        var isLongTake: Bool {
            (continuity ?? (beatFrames.count > 1 ? .oneTake : .clip)) == .oneTake || beatFrames.count > 1
        }

        var message: String {
            let lengths = beatFrames.enumerated().map { index, frames in
                let beatSeconds = Double(frames) / Double(FrameGrid.fps)
                return "- Window \(index + 1): \(windowSeconds) seconds, action beat \(beatSeconds) seconds."
            }
            var lines = ["Window count: \(beatFrames.count)"] + lengths
            if let continuity {
                lines.append("Continuity: \(continuity.rawValue)")
            }
            // Under the lead hand-off the earlier window owns this much sound at the start of each later beat.
            if beatFrames.count > 1 {
                lines.append(
                    "Hand-over: the first \(handOverSeconds) seconds of every beat after the first still sound as "
                        + "the beat before."
                )
            }
            let trimmedStyle = style.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedStyle.isEmpty { lines.append("Style: \(trimmedStyle)") }
            let trimmedSoundscape = soundscape.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSoundscape.isEmpty { lines.append("Soundscape: \(trimmedSoundscape)") }
            let trimmedMusic = music.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedMusic.isEmpty { lines.append("Music: \(trimmedMusic)") }
            if !references.isEmpty {
                lines.append("RefPack labels:")
                for ref in references {
                    let tags = ref.tags.joined(separator: " ")
                    let detail = ref.description.trimmingCharacters(in: .whitespacesAndNewlines)
                    let tail = detail.isEmpty ? "" : " — \(detail)"
                    lines.append("\(ref.name): \(tags) [role: \(ref.role.rawValue)]\(tail)")
                    if let videos = ref.videos, let json = Self.encoded(videos) {
                        lines.append("Clip use (JSON): \(json)")
                    }
                }
            } else if !referenceGlossary.isEmpty {
                lines.append("RefPack labels:")
                lines += referenceGlossary
            }
            if !sections.isEmpty {
                lines.append("Reference sections to write: \(sections.joined(separator: ", "))")
            }
            if let facts, let json = Self.encoded(facts, pretty: true) {
                lines.append("Shot facts (JSON):\n\(json)")
            }
            return lines.joined(separator: "\n") + "\n\nScene:\n" + scene
        }

        private static func encoded(_ value: some Encodable, pretty: Bool = false) -> String? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : .sortedKeys
            guard let data = try? encoder.encode(value) else { return nil }
            return String(bytes: data, encoding: .utf8)
        }
    }

    enum Failure: Error, LocalizedError, Equatable, Sendable {
        case demoMode
        case podCaptionerUnsupported
        case unconfigured(String)
        case missingResource(String)
        case timedOut
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .demoMode:
                "Demo projects do not have a connected model. "
                    + "Open a regular project and choose one under Models in Settings."
            case .podCaptionerUnsupported:
                "The captioning server on your cloud GPU cannot write shot prompts. "
                    + "Choose another account under Models in Settings."
            case let .unconfigured(reason):
                ShotPromptWriter.redact(reason)
            case let .missingResource(reason):
                ShotPromptWriter.redact(reason)
            case .timedOut:
                "The shot prompt model timed out after \(Int(ShotPromptWriter.timeout.components.seconds)) seconds. "
                    + "Check your connection or choose another model under Models in Settings."
            case let .failed(reason):
                ShotPromptWriter.redact(reason)
            }
        }
    }

    private static let extraSecretPatterns = [
        #"vck_[A-Za-z0-9_\-]{8,}"#,
        #"gh[pousr]_[A-Za-z0-9]{16,}"#,
        #"(?i)bearer\s+[^\s,;"'\}]+"#,
        #"(?i)["']?(authorization|x-goog-api-key|x-api-key|api[-_]?key|token|secret|password)["']?"#
            + #"\s*[:=]\s*["']?[^\s,;"'\}]+["']?"#,
    ]

    static func redact(_ text: String) -> String {
        String(withoutSecrets(text).prefix(DevTrace.textLimit))
    }

    /// Keys and tokens taken out, and nothing else shortened.
    static func withoutSecrets(_ text: String) -> String {
        var clean = text
        for pattern in extraSecretPatterns {
            clean = clean.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
        }
        return DevTrace.withoutSecrets(clean)
    }

    static func describe(_ error: any Error) -> String {
        let raw = if let studio = error as? StudioError {
            studio.localizedDescription
        } else {
            error.localizedDescription
        }
        return redact(raw)
    }

    static func write(
        _ input: Input,
        using endpoint: @escaping @MainActor () async throws -> ResolvedEndpoint,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        }
    ) async throws -> Written {
        try await runWithDeadline(using: endpoint, waitForDeadline: waitForDeadline) { resolved in
            try await generate(input, endpoint: resolved)
        }
    }

    static func writeLTX(
        _ facts: PromptFacts,
        using endpoint: @escaping @MainActor () async throws -> ResolvedEndpoint,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        }
    ) async throws -> ShotPrompt {
        guard facts.renderModel == .ltx25 else {
            throw Failure.failed("Use the H3 prompt writer for MiniMax H3 shots.")
        }
        return try await runWithDeadline(using: endpoint, waitForDeadline: waitForDeadline) { resolved in
            try await ShotPromptCompiler.write(facts, endpoint: resolved)
        }
    }

    private static func runWithDeadline<Value: Sendable>(
        using endpoint: @escaping @MainActor () async throws -> ResolvedEndpoint,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void,
        work: @escaping @Sendable (ResolvedEndpoint) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + timeout
        let (results, result) = AsyncStream<Result<Value, any Error>>.makeStream(
            bufferingPolicy: .bufferingOldest(1)
        )
        let request = Task {
            do {
                let resolved = try await endpoint()
                let value = try await work(resolved)
                result.yield(.success(value))
            } catch is CancellationError {
                result.yield(.failure(CancellationError()))
            } catch {
                if Task.isCancelled {
                    result.yield(.failure(CancellationError()))
                } else {
                    result.yield(.failure(error))
                }
            }
        }
        let timer = Task {
            do {
                try await waitForDeadline(deadline)
                result.yield(.failure(Failure.timedOut))
            } catch {
                // Timer cancellation when the request finishes first is expected.
            }
        }
        defer {
            result.finish()
            request.cancel()
            timer.cancel()
        }
        let outcome = await withTaskCancellationHandler {
            var iterator = results.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            request.cancel()
            timer.cancel()
            result.finish()
        }
        try Task.checkCancellation()
        switch outcome {
        case let .success(value):
            return value
        case let .failure(error):
            if error is CancellationError { throw CancellationError() }
            if let failure = error as? Failure { throw failure }
            throw Failure.failed(describe(error))
        case nil:
            throw CancellationError()
        }
    }

    static func instructions(for input: Input) throws -> String {
        let skill = try H3PromptSkill.instructions(
            hasReferences: input.hasReferences,
            isLongTake: input.isLongTake
        )
        guard let url = Bundle.module.url(forResource: "ShotPromptWriter", withExtension: "md") else {
            throw Failure.missingResource("The bundled ShotPromptWriter instructions are missing from this build.")
        }
        let task = try String(contentsOf: url, encoding: .utf8)
        return skill + "\n\n" + task
    }

    private static func generate(_ input: Input, endpoint: ResolvedEndpoint) async throws -> Written {
        try Task.checkCancellation()
        let stage = StructuredStage<Reply>(
            name: "Shot prompt", endpoint: endpoint, schemaName: "ShotPrompts",
            schema: Reply.schema(sections: input.sections),
            retries: input.sections.isEmpty ? 0 : 1
        )
        let count = input.beatFrames.count
        let promptInstructions = try instructions(for: input)
        let reply = try await stage.run(
            instructions: promptInstructions, messages: [.user(input.message)]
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
            return sectionProblems(reply.sections ?? [:], input: input)
        }
        let prompts = reply.output.prompts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let sections = (reply.output.sections ?? [:]).mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard count > 1 else { return Written(prompts: prompts, sections: sections) }
        // Every window opens with the same tokens because the opening is written once and pasted, not repeated.
        let opening = reply.output.opening.trimmingCharacters(in: .whitespacesAndNewlines)
        return Written(prompts: prompts.map { opening + " " + $0 }, sections: sections)
    }

    private static func sectionProblems(_ sections: [String: String], input: Input) -> [String] {
        let texts = input.sections.map { ($0, sections[$0] ?? "") }
        var problems = texts.compactMap { key, text -> String? in
            if text.isBlank { return "\(key) is empty." }
            return text.hasPrefix("\(key):") ? "Write \(key) without repeating its key." : nil
        }
        let combined = texts.map(\.1).joined(separator: "\n")
        let known = Set(input.references.flatMap(\.tags))
        for tag in ShotPromptCompiler.nativeTags(in: combined) where !known.contains(tag) {
            problems.append("Do not use \(tag); it is not in this shot's RefPack labels.")
        }
        for alias in ShotPromptCompiler.aliasTags(in: combined) {
            problems.append("Replace \(alias) with its native label.")
        }
        if input.sections.contains("summary") {
            problems += ShotPromptCompiler.clipSummaryProblems(
                sections["summary"] ?? "", clips: input.references.flatMap { $0.videos ?? [] }
            )
        }
        return problems
    }

    private struct Reply: Decodable {
        let opening: String
        let prompts: [String]
        let sections: [String: String]?

        static func schema(sections: [String]) -> JSONValue {
            var properties: JSONObject = [
                "opening": .object(["type": .string("string")]),
                "prompts": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
            ]
            if !sections.isEmpty {
                properties["sections"] = .object([
                    "type": .string("object"),
                    "properties": .object(JSONObject(sections.map { ($0, .object(["type": .string("string")])) })),
                    "required": .array(sections.map(JSONValue.string)),
                    "additionalProperties": .bool(false),
                ])
            }
            return .object([
                "type": .string("object"), "properties": .object(properties),
                "required": .array(properties.keys.map(JSONValue.string)), "additionalProperties": .bool(false),
            ])
        }
    }
}
