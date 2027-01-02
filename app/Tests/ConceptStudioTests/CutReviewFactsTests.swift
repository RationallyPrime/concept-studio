import AVFoundation
import ConceptCore
@testable import ConceptStudio
import CoreMedia
import Foundation
import ImageIO
import PrevisCore
import ShotsMedia
import Testing

/// What the assistant is given about a cut, and which moments its notes may point at.
@MainActor @Suite("Cut review facts", .serialized)
struct CutReviewFactsTests {
    private nonisolated static func reply(placement: Int, _ start: Int? = nil, _ end: Int? = nil) -> String {
        func number(_ value: Int?) -> String {
            value.map(String.init) ?? "null"
        }
        return """
        {"summary": "One thing.", "notes": [{
          "placementIndex": \(placement), "title": "Join", "body": "Look at the join.",
          "startOffsetFrames": \(number(start)), "endOffsetFrames": \(number(end)), "alternatives": []
        }]}
        """
    }

    /// Two shots with sound. The first plays frames 0–2 and the second 6–8 of nine.
    private func film(at root: URL) async throws -> (film: DirectorNoteTests.Fixture, second: ShotID) {
        let f = try await DirectorNoteTests().fixture(root)
        let shot = f.scene.shots[1].id
        let lost = try await ProductionMovieFixture.deliver(
            in: f.project, sceneID: f.scene.id, shotID: shot, frames: 9, dialogue: true
        )
        try f.project.saveTake(lost, sceneID: f.scene.id)
        try f.project.addVerdict(.rejected, reason: "He smiles too soon.", sceneID: f.scene.id, take: lost)
        try f.project.addScreenplay(from: ScreenplayTests.fixture)
        let original = try #require(try f.project.screenplay())
        var linked = original
        let line = try #require(original.script.passages.firstIndex { $0.text.contains("That was you.") })
        linked.link(line, to: [.init(sceneID: f.scene.id, shotID: shot)])
        try f.project.saveScreenplay(linked, replacing: original)
        return (f, shot)
    }

    @Test func theAssistantSeesEveryJoinReadsTheScriptAndHearsTheCutWhenItCan() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await film(at: root).film
        for (account, hears) in [(ModelAccount.google, true), (.anthropic, false)] {
            let session = StudioSession.withLab(account, film: f.project)
            let lab = StandInLab { _ in Self.reply(placement: 1, 0, 3) }
            let review = try await EditorialReviewAssistant.reviewCut(
                project: f.project, scene: f.scene, edit: f.edit, cut: f.cut, using: session, transport: lab
            )
            let asked = try #require(await lab.asked.first)
            #expect(asked.words.contains("BRYNJA: That was you."))
            #expect(asked.words.contains("He smiles too soon."))
            let pictures = asked.media.filter { $0.type == "image/jpeg" }.map(\.data)
            var expected: [Data] = []
            // Both first frames, both last ones, then the middles, each from its own trim.
            for (placement, frame) in [(0, 0), (1, 6), (0, 2), (1, 8), (0, 1), (1, 7)] {
                let item = f.cut.placements[placement], url = try #require(item.url)
                let image = try await MediaEditor.frame(url: url, at: item.frameTimes[frame], pixels: 512).image
                try expected.append(TakeStills.jpeg(image))
            }
            #expect(pictures == expected)
            let sound = asked.media.filter { $0.type == "audio/wav" }
            #expect(sound.count == (hears ? 1 : 0))
            #expect(review.leftOut.map(\.name) == (hears ? [] : ["Sound of the cut"]))
            #expect(session.mediaNotes(for: .reviewCut).isEmpty == hears)
            if let wave = sound.first {
                #expect(wave.data.count == 44 + Int(f.cut.duration.seconds * 16000) * 2)
            }
            #expect(review.session.notes.first?.timelineRange == 3 ..< 6)
        }
    }

    @Test func aCroppedPlacementIsShownAsTheCutPlaysIt() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (f, second) = try await film(at: root)
        var placements = f.cut.placements
        placements[1].crop = SceneCrop(x: 0, y: 0, width: 0.4, height: 0.4)
        let cut = SceneCut(
            name: f.cut.name, size: f.cut.size, frameDuration: f.cut.frameDuration, placements: placements
        )
        let facts = CutFacts(
            film: FilmFacts(project: f.project, openScene: f.scene), scene: f.scene.id, cut: cut,
            shots: [f.scene.shots[0].id, second]
        )
        let sent = try #require(try await facts.read(.takeFrames).first { $0.name == "Placement 1, first frame" })
        guard case let .image(data, _) = sent.content else { throw StudioError.message("No picture was sent.") }
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let picture = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

        let item = try await SceneMovie.playerItem(cut)
        let player = AVAssetImageGenerator(asset: item.asset)
        player.videoComposition = item.videoComposition
        player.requestedTimeToleranceBefore = .zero
        player.requestedTimeToleranceAfter = .zero
        let played = try await player.image(at: cut.placements[1].offset).image
        let url = try #require(placements[1].url)
        let whole = try await MediaEditor.frame(url: url, at: placements[1].range.start, pixels: 512).image

        // The movie is 64 pixels wide, so the crop is a few pixels and lands a part of one off.
        #expect(try difference(picture, played) * 5 < difference(whole, played))
    }

    /// How far apart two pictures are on average, in steps of 255, at the same small size.
    private func difference(_ one: CGImage, _ other: CGImage) throws -> Double {
        func gray(_ image: CGImage) throws -> [UInt8] {
            let side = 32
            let context = try #require(CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return try Array(UnsafeRawBufferPointer(start: #require(context.data), count: side * side))
        }
        let pairs = try zip(gray(one), gray(other)).map { abs(Double($0) - Double($1)) }
        return pairs.reduce(0, +) / Double(pairs.count)
    }

    @Test func theSoundIsTheMixTheCutPlays() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await film(at: root).film
        func peak(_ cut: SceneCut, _ half: KeyPath<Data, Data.SubSequence>) async throws -> Int {
            let pcm = try #require(try await SceneSoundtrack.mono(cut))
            return Data(pcm[keyPath: half]).withUnsafeBytes { bytes in
                bytes.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0
            }
        }
        var placements = f.cut.placements
        placements[1].gainDB = -20
        let quiet = SceneCut(
            name: f.cut.name, size: f.cut.size, frameDuration: f.cut.frameDuration, placements: placements
        )
        // Only the second placement is turned down. Reading at another rate can lose 0.7 ms, which moves a peak.
        let before = try await peak(f.cut, \.firstHalf), after = try await peak(quiet, \.firstHalf)
        #expect(before > 100 && abs(Double(after) / Double(before) - 1) < 0.05)
        let loud = try await peak(f.cut, \.secondHalf), low = try await peak(quiet, \.secondHalf)
        #expect(loud > 100 && abs(Double(low) / Double(loud) - 0.1) < 0.02)
    }

    @Test(arguments: [(2, nil, nil), (1, 1, 4), (1, 2, 2), (0, -1, 2)] as [(Int, Int?, Int?)])
    func aNoteOutsideTheCutIsSentBackAndNeverMoved(placement: Int, start: Int?, end: Int?) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await film(at: root).film
        let session = StudioSession.withLab(film: f.project)
        func review(_ lab: StandInLab) async throws -> EditorialReviewSession {
            try await EditorialReviewAssistant.reviewCut(
                project: f.project, scene: f.scene, edit: f.edit, cut: f.cut, using: session, transport: lab
            ).session
        }
        let wrong = Self.reply(placement: placement, start, end), right = Self.reply(placement: 1, 1, 3)
        let learns = StandInLab { $0.contains("There is no placement") || $0.contains("outside them") ? right : wrong }
        #expect(try await review(learns).notes.map(\.timelineRange) == [4 ..< 6])
        let stubborn = StandInLab { _ in wrong }
        await #expect(throws: (any Error).self) { try await review(stubborn) }
        #expect(await stubborn.requests.count == 2)
    }
}

private extension Data {
    var firstHalf: SubSequence {
        prefix(count / 4 * 2)
    }

    var secondHalf: SubSequence {
        suffix(count / 4 * 2)
    }
}
