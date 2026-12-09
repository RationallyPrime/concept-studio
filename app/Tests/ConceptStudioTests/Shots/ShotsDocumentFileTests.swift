@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@Suite("Shots file preservation")
struct ShotsDocumentFileTests {
    @Test func newerVersionStaysInPlaceAndOpensReadOnly() throws {
        let directory = temporaryTestDirectory("Shots-newer")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = ShotsDocumentFile.url(in: directory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("{\"version\":\(ShotsDocument.currentVersion + 1),\"future\":true}".utf8)
        try original.write(to: url)

        let loaded = try ShotsDocumentFile.load(from: url)

        #expect(loaded.readOnly)
        #expect(loaded.notice != nil)
        #expect(try Data(contentsOf: url) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            == ["shots.json"])
    }

    @Test func corruptBytesArePreservedBeforeReturningAnEmptyDocument() throws {
        let directory = temporaryTestDirectory("Shots-corrupt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = ShotsDocumentFile.url(in: directory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("unfinished blocking {".utf8)
        try original.write(to: url)

        let loaded = try ShotsDocumentFile.load(from: url)

        #expect(!loaded.readOnly)
        #expect(loaded.notice != nil)
        #expect(loaded.document.scenes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let files = try FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil
        )
        let backup = try #require(files.first { $0.lastPathComponent.hasPrefix("shots.json.unreadable-") })
        #expect(try Data(contentsOf: backup) == original)
    }

    @Test(arguments: [1, 2])
    func preAnimaticDocumentsUseEveryFrameAndKeepTheirFieldsWhenTrimmed(version: Int) throws {
        let directory = temporaryTestDirectory("Shots-trim")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("shots.json")
        let json = """
        {"version": \(version), "scenes": [{"id":"scene","blocking":[{"id":"take"}],
        "shots":[{"id":"shot","blockingTakeID":"take","frameCount":39,"guideFrames":[12],
        "keyCanvas":{"width":640,"height":640},"referenceAssetSlugs":["courtyard"]}]}]}
        """
        try Data(json.utf8).write(to: url)
        let loaded = try ShotsDocumentFile.load(from: url)
        #expect(!loaded.readOnly && loaded.notice == nil)
        var document = loaded.document
        let shot = try #require(document.scenes.first?.shots.first)
        #expect(document.version == version)
        #expect(shot.editFrameCount == nil && shot.editFrames == 39)
        #expect(shot.guideFrames == [12] && shot.referenceAssetSlugs == ["courtyard"])
        #expect(shot.keyCanvas == ShotCanvas(width: 640, height: 640))
        document.scenes[0].shots[0].editFrameCount = 7
        try ShotsDocumentFile.save(document, to: url)
        #expect(try ShotsDocumentFile.load(from: url).document == document)
    }

    @Test func savingAndReopeningPreservesTheSampleDocument() throws {
        let directory = temporaryTestDirectory("Shots-roundtrip")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = ShotsDocumentFile.url(in: directory)
        let sample = ShotsSamples.twoPersonWalk()

        try ShotsDocumentFile.save(sample, to: url)
        let loaded = try ShotsDocumentFile.load(from: url)

        #expect(!loaded.readOnly)
        #expect(loaded.notice == nil)
        #expect(loaded.document == sample)
    }
}
