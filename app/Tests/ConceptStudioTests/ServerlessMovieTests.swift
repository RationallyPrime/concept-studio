import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import Testing

@Suite("RunPod movie pages")
struct ServerlessMovieTests {
    private let data = Data("original movie bytes".utf8)

    private func chunk(_ index: Int) -> JSONValue {
        let part = index == 0 ? data.prefix(7) : data.dropFirst(7)
        return .object([
            "chunk": .int(index), "chunks": .int(2), "data": .string(part.base64EncodedString()),
            "path": .string("child.mov"),
        ])
    }

    private func inventory(corrupt: Bool = false) -> JSONValue {
        let bytes = corrupt ? Data("wrong".utf8) : data
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return .object(["files": .array([.object([
            "path": .string("child.mov"), "size": .int(data.count), "sha256": .string(digest),
        ])])])
    }

    @Test func resumeWithOutOfOrderPagesAndReopenAfterDrain() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var first = try ServerlessMovie(output: root)
        try first.save([.object(["phase": .string("staging")])])
        #expect(first.stage == "staging")
        try first.save([chunk(1)])
        #expect(first.collecting)
        var next = try ServerlessMovie(output: root)
        #expect(!next.drained)
        try next.save([chunk(0), inventory()])
        try next.finish()
        let saved = try ServerlessMovie(output: root)
        #expect(saved.drained)
        let target = root.appendingPathComponent("new.mov")
        let listed = try saved.assemble(to: target)
        #expect(listed.path == "child.mov")
        #expect(try Data(contentsOf: target) == data)
    }

    @Test(arguments: [["not a digest"], [String(repeating: "a", count: 64), String(repeating: "a", count: 64)]])
    func aListWithoutADigestOrWithOneNameTwiceIsRefused(digests: [String]) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var pages = try ServerlessMovie(output: root)
        try pages.save([.object(["files": .array(digests.map {
            .object(["path": .string("child.mov"), "size": .int(data.count), "sha256": .string($0)])
        })])])
        #expect(throws: StudioError.self) { try pages.indexedFiles { _ in true } }
    }

    @Test func rejectCorruptMissingRepeatedAndWrongMovie() throws {
        for items in [
            [chunk(0), chunk(1), inventory(corrupt: true)],
            [chunk(1), inventory()],
            [chunk(0), chunk(1), chunk(1), inventory()],
            [chunk(0), chunk(1), inventory(), inventory()],
        ] {
            let root = temporaryTestDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            var pages = try ServerlessMovie(output: root)
            try pages.save(items)
            try pages.finish()
            #expect(throws: StudioError.self) { try pages.assemble(to: root.appendingPathComponent("new.mov")) }
            #expect(throws: StudioError.self) { try pages.assemble(to: root.appendingPathComponent("other.mp4")) }
        }
    }
}
