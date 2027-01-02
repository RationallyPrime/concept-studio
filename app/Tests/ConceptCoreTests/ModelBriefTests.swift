@testable import ConceptCore
import Foundation
import Testing

struct ModelBriefTests {
    private func brief(_ facts: [ModelFact.Kind], limit: Int) -> ModelBrief {
        ModelBrief(job: .checkWording, instructions: "Compare.", facts: facts, limit: limit)
    }

    private func fact(_ kind: ModelFact.Kind, _ name: String, characters: Int) -> ModelFact {
        ModelFact(kind, name: name, source: "", text: String(repeating: "a", count: characters))
    }

    @Test func importantFactsGoInWholeAndTheRestAreNamed() async throws {
        let picture = ModelFact(
            .worldPictures, name: "Hall", source: "", content: .image(data: Data([1]), mediaType: "image/png")
        )
        let facts = try await brief([.shotBefore, .script, .shotAfter, .wardrobe, .worldPictures], limit: 5000)
            .gather(takes: []) { kind in
                switch kind {
                case .shotBefore: [fact(kind, "Shot 1", characters: 4000)]
                case .script: [fact(kind, "Script", characters: 2000)]
                // The film has no next shot.
                case .shotAfter: []
                // Smaller than the script that didn't fit, so it still gets in.
                case .wardrobe: [fact(kind, "Wardrobe", characters: 500)]
                case .worldPictures: [picture]
                default: throw CancellationError()
                }
            }
        #expect(facts.sent.map(\.name) == ["Shot 1", "Wardrobe"])
        #expect(facts.sent.first?.text?.count == 4000)
        #expect(facts.leftOut == [
            .init(name: "Script", reason: .noRoom), .init(name: "Hall", reason: .cannotTake(.pictures)),
        ])
    }

    @Test func aFactThatCannotBeReadDoesNotStopTheOthers() async throws {
        let facts = try await brief([.script, .shotAfter], limit: 1000).gather { kind in
            guard kind == .shotAfter else { throw CocoaError(.fileReadCorruptFile) }
            return [fact(kind, "Shot 2", characters: 5)]
        }
        #expect(facts.sent.map(\.name) == ["Shot 2"])
        #expect(facts.leftOut.map(\.name) == ["Script"])
        await #expect(throws: CancellationError.self) {
            try await brief([.script], limit: 1000).gather { _ in throw CancellationError() }
        }
    }

    @Test func aTextAnswerWithAPictureIsAskedForOnceMoreWhenItIsEmpty() async throws {
        var facts = ModelFacts()
        facts.sent = [ModelFact(
            .takeFrames, name: "Frame 3", source: "Shot 1", content: .image(data: Data([1]), mediaType: "image/png")
        )]
        let fake = FakeModelClient(model: "stand-in") { request in
            .init(text: request.messages.count == 1 ? #"{"text":" "}"# : #"{"text":"The lamp is out."}"#)
        }
        let run = try await brief([.takeFrames], limit: 1).ask(
            [.text("What changed?")], knowing: facts, for: .text(), from: ResolvedEndpoint(client: fake)
        )
        #expect(run.output.text == "The lamp is out." && run.requests == 2)
        #expect(await fake.requests.first?.images.count == 1)
    }
}
