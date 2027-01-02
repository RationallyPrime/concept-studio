import ConceptCore
@testable import ConceptStudio
import Foundation
import MCP
import Testing

/// What an AI app gets when it asks for a lot, or for one moment.
@MainActor struct AgentReadingTests {
    @Test func aReplyThatIsTooLargeNamesWhatItLeftOut() throws {
        var room = ReplyRoom(characters: 20)
        let kept = try room.keep(["first", "second", "third", "fourth"], address: { $0 })
        #expect(kept == ["first", "second"])
        #expect(room.leftOut == ["third", "fourth"])
    }

    @Test func theWholeReplyFitsWithTheAddressesItLeftOut() throws {
        struct Listing: Encodable { let title: String, items, leftOut: [String] }
        let items = (0 ..< 200).map { "captions/\($0).png " + String(repeating: "x", count: 100) }
        let address: (String) -> String = { String($0.prefix { $0 != " " }) }
        let reply = try ReplyRoom.reply(within: 12000) { room in
            let kept = try room.keep(items, address: address)
            return Listing(title: String(repeating: "t", count: 700), items: kept, leftOut: room.leftOut)
        }
        #expect(reply.utf8.count <= 12000)
        #expect(reply.contains(items[0]) && !reply.contains(items[199]) && reply.contains(address(items[199])))
    }

    @Test func theFramesAskedForInATrainingClipAreTheOnesShown() async throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try StudioProject.create(at: folder)
        try ProductionMovieFixture.copyNumbered(
            first: 0, frames: 9, to: project.imagesDirectory.appendingPathComponent("clip.mov")
        )
        let set = try await TrainingSet.open(folder)
        var frames: [Int] = []
        for case let .image(data, _, _, _) in try await set.look(at: "captions/clip.mov", show: [5, 2]) {
            try frames.append(StudioConnectorTests.frameNumber(data))
        }
        #expect(frames == [5, 2])
        await #expect(throws: StudioError.self) { try await set.look(at: "captions/clip.mov", show: [99]) }
    }
}
