import AppKit
import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Scene edit resolution")
@MainActor
struct SceneEditResolutionTests {
    @Test func reopenedTrimsExtendIntoOriginalAndFrozenCutSurvivesAChoiceChange() async throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try ProductionProject.create(at: folder)
        let scene = try project.createScene(named: "On the roof")
        let shot = try #require(scene.shots.first)
        let shots = try Data(contentsOf: project.shotsURL(for: scene.id))
        let take = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 9)
        let chosen = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: take.id)
        try project.commitChoice(chosen)
        let bytes = try Data(contentsOf: chosen.output)
        try project.addToScene(shotID: shot.id, sceneID: scene.id)
        let original = try project.edit(for: scene.id)
        var placements = original.placements
        placements[0].inFrame = 1
        placements[0].outFrameExclusive = 8
        placements.append(.init(placementID: UUID(), shotID: shot.id, inFrame: 3, outFrameExclusive: 4))
        try project.updatePlacements(for: scene.id, edit: original, placements: placements)
        let reopened = try ProductionProject.open(at: folder)
        let edit = try reopened.edit(for: scene.id)
        let cut = try await reopened.resolveCut(scene: scene, edit: edit)
        #expect(cut.placements.map(\.id) == placements.map(\.placementID))
        #expect(cut.placements.map(\.url) == [chosen.output, chosen.output])
        #expect(cut.placements.map(\.offset) == [.zero, TakeReviewTiming.shotTime(7)])
        #expect(cut.placements.map(\.range.start) == [1, 3].map { TakeReviewTiming.shotTime($0) })
        #expect(cut.placements.map(\.range.end) == [8, 4].map { TakeReviewTiming.shotTime($0) })
        #expect(cut.duration == TakeReviewTiming.shotTime(8))
        #expect(cut.size == CGSize(width: shot.canvas.width, height: shot.canvas.height))

        let exported = try await SceneExport.write(
            cut,
            mode: .fcpxml,
            codec: .proRes,
            gainDB: 0,
            allowGaps: false,
            to: folder
        )
        #expect(try editListXML(in: exported).nodes(forXPath: "//spine/asset-clip").count == 2)
        placements[0].inFrame = nil
        placements[0].outFrameExclusive = nil
        try reopened.updatePlacements(for: scene.id, edit: edit, placements: placements)
        let extended = try reopened.edit(for: scene.id)
        #expect(try await reopened.resolveCut(scene: scene, edit: extended).duration == TakeReviewTiming.shotTime(10))
        let later = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        let replacement = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: later.id)
        try project.commitChoice(replacement)
        #expect(throws: FilmConflict.self) {
            try project.updatePlacements(for: scene.id, edit: extended, placements: [])
        }
        let current = try project.edit(for: scene.id)
        #expect(try await project.resolveCut(scene: scene, edit: current).placements.map(\.url) ==
            [replacement.output, replacement.output])
        // A later export of the earlier preview must still reference the earlier chosen media.
        let frozen = try await SceneExport.write(
            cut,
            mode: .fcpxml,
            codec: .proRes,
            gainDB: 0,
            allowGaps: false,
            to: folder
        )
        let list = try editListXML(in: frozen)
        // One delivered copy of the earlier chosen media, not the later replacement.
        let copies = try list.nodes(forXPath: "//media-rep/@src").compactMap(\.stringValue)
        #expect(copies.count == 1)
        let copy = frozen.appendingPathComponent(copies[0].removingPercentEncoding ?? "")
        // The chosen take has 9 frames and the replacement 4, so the copy's length says which one was delivered.
        let delivered = AVURLAsset(url: copy)
        let video = try #require(try await delivered.loadTracks(withMediaType: .video).first)
        #expect(try await video.load(.timeRange).duration == TakeReviewTiming.shotTime(9))
        #expect(try list.nodes(forXPath: "//asset/@duration").first?.stringValue == "3/8s")
        #expect(try list.nodes(forXPath: "//asset-clip/@duration").map(\.stringValue) == ["7/24s", "1/24s"])
        #expect(cut.placements.allSatisfy { $0.url == chosen.output })
        #expect(try Data(contentsOf: chosen.output) == bytes)
        #expect(try Data(contentsOf: project.shotsURL(for: scene.id)) == shots)
    }

    @Test func thumbnailsShowTheFirstIncludedFrameOfEachPlacement() async throws {
        let file = temporaryTestDirectory().appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: file) }
        try ProductionMovieFixture.copyNumbered(first: 0, frames: 9, to: file)
        for frame in [1, 2] {
            let key = PhotoThumbnails.Key(url: file, pixels: 128, time: TakeReviewTiming.shotTime(frame))
            let image = try #require(await PhotoThumbnails.load(key))
            var rect = CGRect(origin: .zero, size: image.size)
            let cgImage = try #require(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
            let pixels = NSBitmapImageRep(cgImage: cgImage)
            var label = 0
            for bit in 0 ..< 4 {
                let x = pixels.pixelsWide * (bit * 2 + 1) / 8
                let pixel = try #require(pixels.colorAt(x: x, y: pixels.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
                if pixel.redComponent > 0.5 { label |= 1 << bit }
            }
            #expect(label == frame)
        }
    }

    @Test func everyMissingReceiptMovieOrChoiceKeepsItsNamedPositionAndDuration() async throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try ProductionProject.create(at: folder)
        var scene = try project.createScene(named: "Gaps")
        let shot = try #require(scene.shots.first)
        let take = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 9)
        let chosen = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: take.id)
        try project.commitChoice(chosen)
        try FileManager.default.removeItem(at: chosen.output)
        var storyboard = shot
        storyboard.id = UUID().uuidString
        storyboard.name = "Across the bridge"
        scene.shots.append(storyboard)
        var noReceipt = storyboard
        noReceipt.id = UUID().uuidString
        noReceipt.name = "Inside the house"
        noReceipt.frameCount = 48
        scene.shots.append(noReceipt)
        let missingID = UUID().uuidString
        var edit = try project.edit(for: scene.id)
        edit.chosenTakeByShot[noReceipt.id] = missingID
        edit.placements = [
            .init(placementID: UUID(), shotID: storyboard.id),
            .init(placementID: UUID(), shotID: shot.id, inFrame: 2, outFrameExclusive: 6),
            .init(placementID: UUID(), shotID: noReceipt.id, inFrame: 60, outFrameExclusive: 72),
        ]
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        #expect(cut.placements.map(\.name) == [storyboard.name, shot.name, noReceipt.name])
        #expect(cut.placements.allSatisfy { $0.url == nil })
        #expect(cut.placements.map(\.range.duration) == [shot.frameCount, 4, 12]
            .map { TakeReviewTiming.shotTime($0) })
        #expect(cut.placements[0].issue?.contains("No chosen take") == true)
        #expect(cut.placements[1].issue?.contains(chosen.output.lastPathComponent) == true)
        #expect(cut.placements[1].issue?.contains(take.id.uuidString) == true)
        #expect(cut.placements[2].issue?.contains(missingID) == true)
    }
}

/// The XML inside a delivered edit-list folder.
func editListXML(in folder: URL) throws -> XMLDocument {
    let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".fcpxml") }
    #expect(files.count == 1)
    return try XMLDocument(contentsOf: folder.appendingPathComponent(files[0]))
}
