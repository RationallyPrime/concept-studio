import AVFoundation
@testable import ShotsMedia
import Testing

@Suite("Subtitles of a cut")
struct SceneSubtitlesTests {
    private typealias Line = SceneSubtitles.Line

    /// A placement of one 240-frame take whose movie starts at five seconds, as some containers do.
    private func placement(_ frames: Range<Int>, finished: Bool = false) -> SceneCut.Placement {
        let start = SceneMovieFixture.time(finished ? 0 : 120)
        let range = CMTimeRange(
            start: finished ? .zero : start + SceneMovieFixture.time(frames.lowerBound),
            duration: SceneMovieFixture.time(frames.count)
        )
        let source = SceneCut.Source(
            url: URL(fileURLWithPath: "/take.mov"), span: finished ? range : .init(
                start: start, duration: SceneMovieFixture.time(240)
            ), size: SceneMovieFixture.size, frameDuration: SceneMovieFixture.cadence, hasAudio: true
        )
        var placement = SceneCut.Placement(
            id: UUID(), name: "Take", source: source, range: range, frameCount: 240,
            inFrame: frames.lowerBound, outFrameExclusive: frames.upperBound
        )
        placement.frameTimes = (0 ... 240).map { SceneMovieFixture.time(120 + $0) }
        return placement
    }

    private func subtitles(_ placements: [SceneCut.Placement], _ lines: [Line]) -> SceneSubtitles {
        let cut = SceneCut(
            name: "Talk", size: SceneMovieFixture.size, frameDuration: SceneMovieFixture.cadence,
            placements: placements
        )
        return SceneSubtitles(cut, lines: Dictionary(uniqueKeysWithValues: placements.map { ($0.id, lines) }))
    }

    private func times(_ subtitles: SceneSubtitles) -> [[Double]] {
        subtitles.cues.map { [$0.start, $0.end].map { ($0 * 1000).rounded() / 1000 } }
    }

    @Test func aLineMovesWithItsTrimmedAndRepeatedPicture() {
        let line = Line("You came back.", start: 3, spoken: 1)
        // Frames 48–119 put second three of the take one second in. The repeat starts after those three seconds.
        let result = subtitles([placement(48 ..< 120), placement(60 ..< 120)], [line])
        #expect(times(result) == [[1, 2], [3.5, 4.5]])
        #expect(result.srt == """
        1
        00:00:01,000 --> 00:00:02,000
        You came back.

        2
        00:00:03,500 --> 00:00:04,500
        You came back.

        """)
    }

    @Test func aFinishedPlacementStillUsesTheOriginalTakesClock() {
        let line = Line("You came back.", start: 3, spoken: 1)
        #expect(times(subtitles([placement(48 ..< 120, finished: true)], [line])) == [[1, 2]])
    }

    @Test func aSplitKeepsOneCueAndATrimThatRemovesMostOfALineRemovesItsWords() {
        let line = Line("You came back.", start: 3, spoken: 1)
        #expect(times(subtitles([placement(48 ..< 84), placement(84 ..< 120)], [line])) == [[1, 2]])
        // Two frames are cut out of the line, so its parts no longer meet and only the longer one keeps it.
        #expect(subtitles([placement(48 ..< 78), placement(80 ..< 120)], [line]).cues.map(\.start) == [1.25])
        #expect(subtitles([placement(48 ..< 78)], [line]).cues.isEmpty)
        #expect(subtitles([placement(0 ..< 48)], [line]).cues.isEmpty)
    }

    @Test func aLineGivesWayToTheNextAndTwoVoicesAtOnceShareACue() {
        let interrupted = subtitles([placement(0 ..< 240)], [
            Line("I only wanted to say", start: 1, spoken: 4), Line("Don’t.", start: 3, spoken: 1),
        ])
        #expect(times(interrupted) == [[1, 3], [3, 4]])
        let together = subtitles([placement(0 ..< 240)], [
            Line("Wait!", start: 1, spoken: 1), Line("Now!", start: 1.25, spoken: 1.5),
        ])
        #expect(times(together) == [[1, 2.75]] && together.cues.map(\.text) == ["- Wait!\n- Now!"])
    }

    @Test func aLongSpeechIsShownInScreensOfTwoShortRows() {
        let speech = "She kept the window open all winter because the last thing he said was that he would find "
            + "his own way home, and nobody in this building has ever used the stairs."
        let cues = subtitles([placement(0 ..< 240)], [Line(speech, start: 0, spoken: 8)]).cues
        #expect(cues.count == 2 && cues.first?.start == 0 && cues.last?.end == 8)
        #expect(cues.first?.end == cues.last?.start)
        #expect(cues.allSatisfy { cue in
            let rows = cue.text.split(separator: "\n")
            return rows.count <= 2 && rows.allSatisfy { $0.count <= 42 }
        })
        #expect(cues.map(\.text).joined(separator: " ").replacingOccurrences(of: "\n", with: " ") == speech)
    }

    @Test func subtitlesTakeTheNameOfTheMovieTheyBelongTo() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await SceneMovieFixture.source(first: 0, count: 9, in: folder, audible: true)
        var spoken = SceneMovieFixture.placement("Hall", source: source, frames: 0 ..< 9)
        spoken.frameTimes = (0 ... 9).map(SceneMovieFixture.time)
        let cut = SceneCut(
            name: "Hall", size: SceneMovieFixture.size, frameDuration: SceneMovieFixture.cadence,
            placements: [spoken, SceneMovieFixture.placement("Quiet", source: source, frames: 0 ..< 2)]
        )
        let lines = [spoken.id: [Line("Hello?", start: 0, spoken: 0.25)]]
        func export(_ mode: SceneExportMode) async throws -> URL {
            try await SceneExport.write(
                cut, mode: mode, codec: .proRes, gainDB: 0, allowGaps: false, lines: lines, to: folder
            )
        }
        // Somebody else's subtitles already have the first name, so the pair moves on together.
        let taken = folder.appendingPathComponent("Hall.srt")
        try Data("mine".utf8).write(to: taken)
        let movie = try await export(.movie)
        #expect(movie.lastPathComponent == "Hall (2).mov")
        let written = try String(contentsOf: SceneSubtitles.url(beside: movie), encoding: .utf8)
        #expect(written == "1\n00:00:00,000 --> 00:00:00,250\nHello?\n")
        #expect(try Data(contentsOf: taken) == Data("mine".utf8))
        // And when only the movie's name is taken, no subtitles are left behind under it.
        try FileManager.default.removeItem(at: SceneSubtitles.url(beside: movie))
        #expect(try await export(.movie).lastPathComponent == "Hall (3).mov")
        #expect(!FileManager.default.fileExists(atPath: SceneSubtitles.url(beside: movie).path))

        let clips = try await FileManager.default.contentsOfDirectory(atPath: export(.clips).path).sorted()
        #expect(clips == ["01 - Hall.mov", "01 - Hall.srt", "02 - Quiet.mov"])
        let list = try await FileManager.default.contentsOfDirectory(atPath: export(.fcpxml).path).sorted()
        #expect(list == ["Hall.fcpxml", "Hall.srt", "media"])
    }
}
