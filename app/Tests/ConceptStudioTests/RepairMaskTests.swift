import AppKit
@testable import ConceptStudio
import CoreGraphics
import Foundation
import Testing

@Suite("Tracked repair mask")
@MainActor
struct RepairMaskTests {
    struct Fixture {
        let project: ProductionProject
        let sceneID: String
        let take: TakeRecord
        let movie: URL
        let media: TakeMedia
        var mask: RepairMask
    }

    func fixture(_ root: URL, frames: Range<Int> = 0 ..< 48) async throws -> Fixture {
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Crossing")
        let shot = try #require(scene.shots.first?.id)
        let take = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 48)
        let output = try #require(take.completedMovie)
        return try Fixture(
            project: project, sceneID: scene.id, take: take,
            movie: project.reviewMovieURL(output, sceneID: scene.id, shotID: shot, takeID: take.id),
            media: #require(output.media),
            mask: RepairMaskSheet.open(take, sceneID: scene.id, marked: frames, in: project)
        )
    }

    private func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> [CGPoint] {
        let rect = CGRect(x: x, y: y, width: width, height: height)
        return [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.maxX, rect.maxY), (rect.minX, rect.maxY)]
            .map { CGPoint(x: $0.0, y: $0.1) }
    }

    /// Where the fixture really draws the garment and the hand on it.
    private func garment(_ frame: Int) -> [CGPoint] {
        box(CGFloat(60 + frame * 2), 50, 60, 90)
    }

    private func hand(_ frame: Int) -> [CGPoint] {
        box(CGFloat(96 + frame * 2), 60, 18, 22)
    }

    private func value(_ pixels: Data?, _ x: Int, _ y: Int) -> UInt8? {
        pixels.map { $0[y * 320 + x] }
    }

    @Test func theGarmentIsFollowedLostBehindTheCrossingFigureAndCorrected() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await fixture(root)
        f.mask.change.draw(garment(0), at: 0)
        f.mask = try await RepairMaskTracker.follow(f.mask, movie: f.movie, media: f.media)
        for frame in [8, 16] {
            let found = try RepairMaskRegion.bounds(#require(f.mask.change.outline(at: frame)))
            #expect(abs(found.midX - CGFloat(90 + frame * 2)) < 6 && abs(found.midY - 95) < 6)
            #expect(abs(found.width - 60) < 9 && abs(found.height - 90) < 13)
        }
        // Behind the figure there is no outline at all, rather than a guess or the whole picture.
        let lost = try #require((0 ..< 48).first { f.mask.state(at: $0) == .lost })
        #expect((20 ..< 32).contains(lost))
        #expect(f.mask.pixels(at: lost) == nil)
        #expect((lost ..< 48).allSatisfy { f.mask.state(at: $0) == .lost })
        #expect(f.mask.problem(in: 0 ..< 48)?.contains("frame \(lost)") == true)
        #expect(f.mask.problem(in: 0 ..< lost) == nil)

        // A correction after the crossing is followed both from itself on and not over earlier work.
        let before = f.mask.change.followed.filter { $0.key < lost }
        f.mask.change.draw(garment(40), at: 40)
        f.mask = try await RepairMaskTracker.follow(f.mask, movie: f.movie, media: f.media)
        #expect(f.mask.change.followed.filter { $0.key < lost } == before)
        #expect(f.mask.state(at: 39) == .lost)
        let end = try RepairMaskRegion.bounds(#require(f.mask.change.outline(at: 47)))
        #expect(abs(end.midX - 184) < 6)
    }

    /// The fixture’s container rounds every frame to a millisecond, so ideal 24 fps ticks fall a frame short.
    @Test func everyFrameIsReadFromItsOwnPicture() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        #expect(f.media.presentationTimes[1] == 0.042)
        for frame in 0 ..< 20 {
            let picture = try await RepairMaskTracker.picture(of: frame, in: f.movie, media: f.media)
            try expect(NSBitmapImageRep(cgImage: picture), shows: frame)
        }
    }

    /// The director marks a frame in the note. The model has to be shown that frame, not the one before.
    @Test func theDirectorsNoteSendsTheFrameThatWasMarked() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let source = DirectorNote.Source(
            title: "Crossing",
            take: f.take,
            media: f.media,
            url: f.movie,
            frames: 0 ..< 20
        )
        for frame in 0 ..< 20 {
            guard case let .image(data, _) = try await source.picture(at: frame) else {
                Issue.record("The note sent no picture.")
                return
            }
            try expect(#require(NSBitmapImageRep(data: data)), shows: frame)
        }
    }

    /// The garment moves two pixels a frame, so its left edge tells one frame from the next.
    private func expect(_ picture: NSBitmapImageRep, shows frame: Int) throws {
        let left = 60 + frame * 2
        let inside = try #require(picture.colorAt(x: left + 1, y: 120)?.usingColorSpace(.sRGB))
        let outside = try #require(picture.colorAt(x: left - 2, y: 120)?.usingColorSpace(.sRGB))
        #expect(inside.redComponent - inside.greenComponent > 0.4, "frame \(frame)")
        #expect(outside.redComponent - outside.greenComponent < 0.3, "frame \(frame)")
    }

    @Test func theHandStaysOutAndTheApprovedMaskReopens() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await fixture(root, frames: 4 ..< 16)
        // Drawn in the middle, so the part is followed both ways.
        f.mask.change.draw(garment(10), at: 10)
        f.mask.protected = [RepairMaskRegion()]
        f.mask.protected[0].draw(hand(10), at: 10)
        f.mask = try await RepairMaskTracker.follow(f.mask, movie: f.movie, media: f.media)
        for frame in [4, 10, 15] {
            let pixels = f.mask.pixels(at: frame)
            #expect(value(pixels, 105 + frame * 2, 71) == 0, "hand at \(frame)")
            #expect(value(pixels, 75 + frame * 2, 110) == 255, "garment at \(frame)")
            #expect(value(pixels, 20, 20) == 0)
        }
        let approval = try await f.project.approval(of: f.mask, frames: 4 ..< 16, for: f.take, sceneID: f.sceneID)
        #expect(approval.coverage.count == 12 && approval.coverage.allSatisfy { (0.05 ..< 0.1).contains($0) })
        f.mask.approve(approval)
        try f.project.saveRepairMask(f.mask, for: f.take, sceneID: f.sceneID)

        let reopened = try ProductionProject.open(at: root)
        let saved = try RepairMaskSheet.open(f.take, sceneID: f.sceneID, marked: 0 ..< 48, in: reopened)
        #expect(saved == f.mask && saved.approval == approval && saved.frames == 4 ..< 16)
        #expect(try await reopened.approval(
            of: saved, frames: 4 ..< 16, for: f.take, sceneID: f.sceneID
        ) == approval)

        let folder = root.appendingPathComponent("exported")
        try await reopened.exportRepairMask(saved, for: f.take, sceneID: f.sceneID, to: folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names.count == 12 && names.first == "mask-00004.png" && names.last == "mask-00015.png")

        // Any correction withdraws the approval. A changed movie refuses a new one.
        var corrected = saved
        corrected.protected[0].draw(hand(12), at: 12)
        #expect(corrected.approval == nil)
        try (Data(contentsOf: f.movie) + Data([0, 0, 0, 8]) + Data("free".utf8)).write(to: f.movie)
        await #expect(throws: StudioError.self) {
            try await reopened.approval(of: saved, frames: 4 ..< 16, for: f.take, sceneID: f.sceneID)
        }
    }

    @Test func correctionsOnlyRestartTheFramesThatFollowedThem() {
        var region = RepairMaskRegion()
        region.draw(box(0, 0, 10, 10), at: 2)
        let first = region.spans(in: 0 ..< 10)
        #expect(first == [.init(source: 2, frames: [1, 0]), .init(source: 2, frames: Array(3 ..< 10))])
        for span in first {
            region.follow(span, boxes: span.frames.prefix(4).map { CGRect(x: $0 * 2, y: 0, width: 20, height: 10) })
        }
        #expect(region.outline(at: 5)?[2] == CGPoint(x: 30, y: 10))
        #expect(region.state(at: 7) == .lost && region.outline(at: 7) == nil)
        region.draw(box(5, 5, 10, 10), at: 5)
        #expect(region.state(at: 4) == .followed && region.state(at: 5) == .drawn)
        #expect(region.spans(in: 0 ..< 10) == [.init(source: 5, frames: [6, 7, 8, 9])])
        region.draw([], at: 8)
        #expect(region.state(at: 9) == .absent && region.outline(at: 9) == [])
        #expect(region.spans(in: 0 ..< 10) == [.init(source: 5, frames: [6, 7])])
        region.draw(nil, at: 8)
        #expect(region.spans(in: 0 ..< 10) == [.init(source: 5, frames: [6, 7, 8, 9])])
    }

    /// Longer marks follow again from the outline, and the later run decides every frame it covers.
    @Test func followingLongerMarksReplacesWhatTheShorterRunFound() throws {
        var region = RepairMaskRegion()
        region.draw(box(0, 0, 10, 10), at: 0)
        func follow(_ frames: Range<Int>, found: Int, x: CGFloat) throws {
            let span = try #require(region.spans(in: frames).first)
            #expect(span == .init(source: 0, frames: Array(1 ..< frames.upperBound)))
            region.follow(span, boxes: (0 ..< found).map { _ in CGRect(x: x, y: 0, width: 10, height: 10) })
        }
        try follow(0 ..< 6, found: 5, x: 20)
        try follow(0 ..< 11, found: 2, x: 40)
        #expect(region.outline(at: 2)?.first == CGPoint(x: 40, y: 0))
        #expect((3 ..< 11).allSatisfy { region.state(at: $0) == .lost && region.outline(at: $0) == nil })
        try follow(0 ..< 14, found: 13, x: 60)
        #expect((1 ..< 14).allSatisfy { region.state(at: $0) == .followed } && region.lost.isEmpty)
    }

    @Test func preparedPicturesKeepTheirSoftEdgesAndPolarity() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, frames: 8 ..< 11)
        let folder = root.appendingPathComponent("prepared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func write(_ value: (Int) -> UInt8, count: Int = 3) throws -> [URL] {
            try (0 ..< count).map { index in
                let image = try #require(f.mask.image(Data((0 ..< 320 * 192).map { value($0 % 320) })))
                let url = folder.appendingPathComponent("m\(index + 9).png")
                try MediaEditor.png(image).write(to: url)
                return url
            }
        }
        func importing(_ files: [URL], whiteKeeps: Bool = false) throws -> RepairMask {
            try f.project.importRepairMask(
                files, whiteKeeps: whiteKeeps, into: f.mask, for: f.take, sceneID: f.sceneID
            )
        }
        let soft = try write { $0 < 100 ? 0 : $0 < 110 ? 64 : $0 < 120 ? 191 : 255 }
        var mask = try importing(soft.reversed())
        var pixels = try f.project.repairMaskPixels(mask, at: 9, for: f.take, sceneID: f.sceneID)
        #expect([50, 105, 115, 200].map { value(pixels, $0, 90) } == [0, 64, 191, 255])
        mask.protected = [RepairMaskRegion()]
        mask.protected[0].draw(box(190, 80, 20, 20), at: 8)
        #expect(try f.project.repairMaskPixels(mask, at: 9, for: f.take, sceneID: f.sceneID) == nil)
        let inverted = try importing(soft, whiteKeeps: true)
        pixels = try f.project.repairMaskPixels(inverted, at: 9, for: f.take, sceneID: f.sceneID)
        #expect([50, 105, 115, 200].map { value(pixels, $0, 90) } == [255, 191, 64, 0])
        #expect(try await f.project.approval(
            of: inverted, frames: 8 ..< 11, for: f.take, sceneID: f.sceneID
        ).coverage.count == 3)

        #expect(throws: StudioError.self) { try importing(Array(soft.prefix(2))) }
        for flat in [UInt8(0), 255] {
            let wrong = try importing(write { _ in flat })
            await #expect(throws: StudioError.self) {
                try await f.project.approval(of: wrong, frames: 8 ..< 11, for: f.take, sceneID: f.sceneID)
            }
        }
        // The retained copies are what the mask reads, and a damaged one is refused.
        let digest = try #require(inverted.prepared?.digests.first)
        let copy = try f.project.takeFolder(sceneID: f.sceneID, shotID: f.take.shotID, id: f.take.id)
            .appendingPathComponent("mask/\(digest)")
        try Data("changed".utf8).write(to: copy)
        #expect(throws: StudioError.self) {
            try f.project.repairMaskPixels(inverted, at: 8, for: f.take, sceneID: f.sceneID)
        }
    }

    @Test func theSheetFollowsStopsAtTheLostFrameAndApprovesWhatHolds() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await fixture(root, frames: 12 ..< 36)
        f.mask.change.draw(garment(12), at: 12)
        let controls = ShotControls(content: RepairMaskSheet(
            project: f.project, sceneID: f.sceneID, take: f.take, takeName: "Take 1",
            movie: f.movie, media: f.media, marked: 12 ..< 36, mask: f.mask
        ))
        defer { controls.close() }
        try await controls.press("Follow")
        var saved: RepairMask?
        try #require(await eventually {
            saved = try? f.project.repairMask(for: f.take, sceneID: f.sceneID)
            return saved != nil
        })
        let lost = try #require((12 ..< 36).first { saved?.state(at: $0) == .lost })
        try await controls.press("Approve mask")
        try await controls.requireText(
            "The part to change is missing at frame \(lost). Draw it there or approve a shorter range."
        )
        #expect(try f.project.repairMask(for: f.take, sceneID: f.sceneID)?.approval == nil)
        try await controls.press("Go to lost frame \(lost)")
        try await controls.requireText("Lost here")
    }
}
