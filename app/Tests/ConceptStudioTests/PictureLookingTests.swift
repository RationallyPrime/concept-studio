import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

/// Improve prompt… and Draft boundary with AI look at pictures. What goes out is what the person chose.
@Suite("buttons that look at pictures")
@MainActor
struct PictureLookingTests {
    private static func plain(_ side: Int, _ color: NSColor) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return try MediaEditor.png(#require(context.makeImage()))
    }

    @Test func improvingAStillPromptSendsItsPicturesAndTheGuideForItsModel() async throws {
        let film = try ProductionProject.create(at: temporaryTestDirectory("improve"))
        defer { try? FileManager.default.removeItem(at: film.directory) }
        let lab = StandInLab { _ in #"{"text":"  A red coat on a wet platform.  "}"# }
        let session = StudioSession.withLab(film: film)
        let pictures = try [
            PicturePrompt.reference(Self.plain(2000, .red), label: "Red coat"),
            PicturePrompt.reference(Self.plain(64, .blue), label: "Platform"),
        ]
        for editing in [false, true] {
            let guide = try PicturePrompt.h3ImageGuide(width: 768, height: 1344, editing: editing)
            let rewrite = try await session.improvedPicturePrompt(
                "the coat on the platform", about: .init(pictures: pictures, guide: guide), film: film, transport: lab
            )
            #expect(rewrite == "A red coat on a wet platform.")
        }
        #expect(await lab.asked.map(\.media.count) == [2, 2])
        #expect(await lab.requests.first?.contains("the coat on the platform") == true)
        #expect(await lab.requests.first?.contains("Red coat:") == true)
        let told = await lab.asked.map(\.instructions)
        #expect(told[0].contains("Text-to-image prompt writing guide"))
        #expect(told[1].contains("Reference-image edit prompt writing guide"))
    }

    @Test func aRewriteIsRefusedWhenThePicturesChangedMeanwhile() async throws {
        let film = try ProductionProject.create(at: temporaryTestDirectory("improve-changed"))
        defer { try? FileManager.default.removeItem(at: film.directory) }
        let lab = StandInLab { _ in #"{"text":"A red coat beside a blue door."}"# }
        let session = StudioSession.withLab(film: film)
        let red = try PicturePrompt.reference(Self.plain(64, .red), label: "Picture 1")
        let blue = try PicturePrompt.reference(Self.plain(64, .blue), label: "Picture 1")
        #expect(try await session.improvedPicturePrompt(
            "the coat", gathering: { .init(pictures: [red], guide: "") }, film: film, transport: lab
        ) == "A red coat beside a blue door.")
        var gathered = 0
        await #expect(throws: StudioError.self) {
            try await session.improvedPicturePrompt("the coat", gathering: {
                gathered += 1
                return .init(pictures: [gathered == 1 ? red : blue], guide: "")
            }, film: film, transport: lab)
        }
    }

    @Test func aFilmKeptFromLabsSendsNoPictureToImproveAPrompt() async throws {
        let film = try ProductionProject.create(at: temporaryTestDirectory("improve-declined"))
        defer { try? FileManager.default.removeItem(at: film.directory) }
        let lab = StandInLab { _ in #"{"text":"x"}"# }
        let session = StudioSession.withLab(film: film)
        session.filmSharing[film.id] = false
        await #expect(throws: FilmNotSent.declined) {
            try await session.improvedPicturePrompt(
                "a coat", about: .init(pictures: [], guide: ""), film: film, transport: lab
            )
        }
        #expect(await lab.requests.isEmpty)
    }

    @Test func redMarksAreDrawnWhereThePersonDrewThem() throws {
        let white = try Self.plain(200, .white)
        let base = try MediaEditor.orientedImage(white)
        // A stroke across the top quarter.
        let markup = try PictureMarkup.render([[CGPoint(x: 0, y: 0.25), CGPoint(x: 1, y: 0.25)]], image: base)
        let reference = try PicturePrompt.references(
            [PictureSource(png: white, name: "base")], markup: markup
        )[0]
        guard case let .image(data, _) = reference.picture else {
            Issue.record("A picture was expected")
            return
        }
        let bitmap = try #require(NSBitmapImageRep(data: data))
        // The first row of a bitmap is the top of the picture.
        let marked = try #require(bitmap.colorAt(x: 100, y: 50))
        let clear = try #require(bitmap.colorAt(x: 100, y: 150))
        #expect(marked.greenComponent < 0.5)
        #expect(clear.greenComponent > 0.9)
    }

    @Test func aBoundaryDraftSeesAFewTrainingPicturesAcrossTheSet() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let lab = StandInLab { _ in #"{"learn":["the face"],"describe":["clothing"],"decisions":[]}"# }
        let session = StudioSession.withLab()
        session.chooseAccount(.anthropic, for: .draftBoundary)
        session.project = project

        let draft = try await session.boundaryDraft("Learn this person", transport: lab)

        #expect(draft.learn == ["the face"])
        #expect(await lab.asked.map(\.media.count) == [StudioSession.boundaryPictureLimit])
        #expect(await lab.requests.first?.hasPrefix("Learn this person") == true)
    }
}
