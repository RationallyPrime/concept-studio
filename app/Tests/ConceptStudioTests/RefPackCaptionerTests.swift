import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("RefPack captioner text authoring")
struct RefPackCaptionerTests {
    final class CapturingClient: ModelClient, @unchecked Sendable {
        let requestedModel = "test-captioner"
        var seenInstructions: [String] = []
        var seenPrompts: [String] = []
        var seenContents: [[UserContent]] = []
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
            let parts = messages.flatMap(\.content)
            seenContents.append(parts)
            let text = parts.compactMap { part -> String? in
                if case let .text(str) = part { return str }
                return nil
            }.joined(separator: "\n")
            seenPrompts.append(text)
            let body = JSONValue.object(["description": .string(reply)]).pythonDumps()
            return ModelReply(text: body, servedModel: requestedModel)
        }
    }

    @Test func captionerWritesRefPackTextFromScratchOrRewritesUserNotesPreservingFacts() async throws {
        let dir = temporaryTestDirectory("refpack-captioner-text")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sample = dir.appendingPathComponent("violet.png")
        try MediaEditor.png(MediaFixtures.image()).write(to: sample)

        let fromScratchClient = CapturingClient(reply: "Preserve the appearance of the person in the photograph.")
        let scratchAssistant = StudioAssistant(endpoint: ResolvedEndpoint(client: fromScratchClient), demo: false)
        let written = try await scratchAssistant.writeRefPackDescription(
            name: "Violet", role: .character, userNotes: "", sampleURLs: [sample]
        )
        #expect(written == "Preserve the appearance of the person in the photograph.")
        #expect(fromScratchClient.seenInstructions.first?.contains("from scratch") == true)
        #expect(fromScratchClient.seenInstructions.first?.contains("Do not infer or list physical traits") == true)
        #expect(fromScratchClient.seenPrompts.first?.contains("User notes: none") == true)
        #expect(fromScratchClient.seenContents.first?.contains(where: {
            if case .image = $0 { return true }; return false
        }) == true)

        let notes = "Keep the silver tips of her braid."
        let castClient = CapturingClient(reply: notes)
        let cast = StudioAssistant(endpoint: ResolvedEndpoint(client: castClient), demo: false)
        let direction = try await cast.writeRefPackDescription(
            name: "Violet", role: .character, userNotes: notes, sampleURLs: [sample]
        )
        #expect(direction == notes)
        #expect(castClient.seenPrompts.first?.contains(notes) == true)
        #expect(castClient.seenInstructions.first?.contains("Keep every explicit factual detail") == true)

        let rewriteClient = CapturingClient(reply: "Massive 15 m tall black dragon with ridged horns.")
        let rewriteAssistant = StudioAssistant(endpoint: ResolvedEndpoint(client: rewriteClient), demo: false)
        let rewritten = try await rewriteAssistant.writeRefPackDescription(
            name: "Tairn", role: .subject, userNotes: "15 m tall, black scales", sampleURLs: [sample]
        )
        #expect(rewritten == "Massive 15 m tall black dragon with ridged horns.")
        #expect(rewriteClient.seenInstructions.first?.contains("Keep every explicit factual detail") == true)
        #expect(rewriteClient.seenPrompts.first?.contains("15 m tall, black scales") == true)
    }

    @Test(arguments: [
        (RefPackRole.character, "portraits for facial identity", "full-length views for physique"),
        (.outfit, "Transfer only the clothing and accessories", "wearer's own identity and body proportions"),
        (.location, "architecture, spatial relationships, furnishings", "wide views for layout"),
        (.item, "shape, construction, proportions", "detail views for surface finish"),
    ])
    func directsOnlyTheViewsProvided(role: RefPackRole, scope: String, guidance: String) async throws {
        let dir = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sample = dir.appendingPathComponent("detail.png")
        try MediaEditor.png(MediaFixtures.image()).write(to: sample)
        let client = CapturingClient(reply: "Keep the tiny silver star.")
        let assistant = StudioAssistant(endpoint: ResolvedEndpoint(client: client), demo: false)
        _ = try await assistant.writeRefPackDescription(
            name: "Star", role: role, userNotes: "Make the star silver.",
            sampleURLs: [sample], traitsHint: ["Tiny star"]
        )
        let instructions = try #require(client.seenInstructions.first)
        #expect(instructions.contains(scope))
        #expect(instructions.contains(guidance))
        #expect(instructions.contains("Never assume a missing view"))
        #expect(instructions.contains("Express deliberate changes as directions"))
        let prompt = try #require(client.seenPrompts.first)
        #expect(prompt.contains("Make the star silver."))
        #expect(prompt.contains("Key traits: Tiny star"))
    }

    @Test func captionerAttachesVideoAndAudioAndRefusesToFabricateWithoutMedia() async throws {
        let dir = temporaryTestDirectory("refpack-video-audio-captioner")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let videoURL = dir.appendingPathComponent("flight.mp4")
        let audioURL = dir.appendingPathComponent("voice.wav")
        try Data("fake-mp4".utf8).write(to: videoURL)
        try Data("fake-wav".utf8).write(to: audioURL)

        let videoClient = CapturingClient(reply: "Steady forward gliding motion.")
        let videoAssistant = StudioAssistant(endpoint: ResolvedEndpoint(client: videoClient), demo: false)
        _ = try await videoAssistant.writeRefPackDescription(
            name: "Glide", role: .motion, sampleURLs: [videoURL]
        )
        #expect(videoClient.seenContents.first?.contains(.video(data: Data("fake-mp4".utf8), mediaType: "video/mp4"))
            == true)

        let audioClient = CapturingClient(reply: "Low, crisp alto voice with measured cadence.")
        let audioAssistant = StudioAssistant(endpoint: ResolvedEndpoint(client: audioClient), demo: false)
        _ = try await audioAssistant.writeRefPackDescription(
            name: "Violet Voice", role: .audio, sampleURLs: [], audioURL: audioURL
        )
        #expect(audioClient.seenContents.first?.contains(.audio(data: Data("fake-wav".utf8), mediaType: "audio/wav"))
            == true)

        let emptyClient = CapturingClient(reply: "Should never be returned.")
        let emptyAssistant = StudioAssistant(endpoint: ResolvedEndpoint(client: emptyClient), demo: false)
        await #expect(throws: Error.self) {
            _ = try await emptyAssistant.writeRefPackDescription(
                name: "Nothing", role: .character, userNotes: "", sampleURLs: [], audioURL: nil
            )
        }
        await #expect(throws: Error.self) {
            _ = try await emptyAssistant.writeRefPackDescription(
                name: "Violet", role: .character,
                sampleURLs: [dir.appendingPathComponent("missing.png")], audioURL: audioURL
            )
        }
        #expect(emptyClient.seenInstructions.isEmpty)
    }
}
