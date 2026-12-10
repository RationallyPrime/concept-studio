import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("RefPack captioner text authoring")
struct RefPackCaptionerTests {
    @Test func captionerWritesRefPackTextFromScratchOrRewritesUserNotes() async throws {
        let dir = temporaryTestDirectory("refpack-captioner-text")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sample = dir.appendingPathComponent("violet.png")
        try MediaEditor.png(MediaFixtures.image()).write(to: sample)

        final class CapturingClient: ModelClient, @unchecked Sendable {
            let requestedModel = "test-captioner"
            var seenInstructions: [String] = []
            var seenPrompts: [String] = []
            let reply: String

            init(reply: String) {
                self.reply = reply
            }

            func request(
                instructions: String,
                messages: [ChatMessage],
                output _: OutputRequest,
                settings _: RequestSettings,
                onPartialText _: (@Sendable (String) async -> Void)?
            ) async throws -> ModelReply {
                seenInstructions.append(instructions)
                let text = messages.flatMap(\.content).compactMap { part -> String? in
                    if case let .text(str) = part { return str }
                    return nil
                }.joined(separator: "\n")
                seenPrompts.append(text)
                let body = JSONValue.object(["description": .string(reply)]).pythonDumps()
                return ModelReply(text: body, servedModel: requestedModel)
            }
        }

        let fromScratchClient = CapturingClient(reply: "Slight young woman with dark braid tipping silver.")
        let scratchAssistant = StudioAssistant(endpoint: ResolvedEndpoint(client: fromScratchClient), demo: false)
        let written = try await scratchAssistant.writeRefPackDescription(
            name: "Violet", role: .character, userNotes: "", sampleURLs: [sample]
        )
        #expect(written == "Slight young woman with dark braid tipping silver.")
        #expect(fromScratchClient.seenInstructions.first?.contains("from scratch") == true)
        #expect(fromScratchClient.seenPrompts.first?.contains("User notes: none") == true)

        let rewriteClient = CapturingClient(reply: "Black leather rider vest with silver clasps and tall boots.")
        let rewriteAssistant = StudioAssistant(endpoint: ResolvedEndpoint(client: rewriteClient), demo: false)
        let rewritten = try await rewriteAssistant.writeRefPackDescription(
            name: "Flight Leathers",
            role: .outfit,
            userNotes: "black leather vest, silver buckles",
            sampleURLs: [sample]
        )
        #expect(rewritten == "Black leather rider vest with silver clasps and tall boots.")
        #expect(rewriteClient.seenInstructions.first?.contains("Rewrite the user's notes") == true)
        #expect(rewriteClient.seenPrompts.first?.contains("black leather vest, silver buckles") == true)
    }
}
