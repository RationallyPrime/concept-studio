import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

@MainActor
@Suite("City Lights practice project checks", .serialized)
struct CityLightsManualChecksTests {
    private nonisolated static var shippingCityLightsZipURL: URL? {
        let candidates = [
            ProcessInfo.processInfo.environment["CONCEPTSTUDIO_CITY_LIGHTS_ZIP"],
            "/Applications/ConceptStudio.app/Contents/Resources/Manual/City Lights.zip",
        ].compactMap(\.self).map { URL(fileURLWithPath: $0) }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    @Test func cityLightsFixtureExercisesFirstAppearanceCutOmittedSceneAndRooftopExport() async throws {
        ManualCheckHarness.prohibitActivation()
        let root = temporaryTestDirectory("city-lights-fixture")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("City Lights")
        var project = try ProductionProject.create(at: folder, name: "City Lights")
        try project.storeAsset(project.newAsset(name: "NORA7", role: .character))
        try project.storeAsset(project.newAsset(name: "Leather jacket", role: .outfit))

        var rooftop = try project.createScene(named: "Rooftop scene")
        rooftop.shots[0].name = "Skyline"
        var arrival = rooftop.shots[0]
        arrival.id = UUID().uuidString
        arrival.name = "Arrival"
        var railing = rooftop.shots[0]
        railing.id = UUID().uuidString
        railing.name = "Railing"
        rooftop.shots = [rooftop.shots[0], arrival, railing]
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [rooftop]),
            to: project.shotsURL(for: rooftop.id)
        )
        _ = try project.createScene(named: "Night market")
        try project.reloadScenes()

        let skyTake = try await ProductionMovieFixture.deliver(
            in: project, sceneID: rooftop.id, shotID: rooftop.shots[0].id, frames: 124
        )
        var arrivalTake = try await ProductionMovieFixture.deliver(
            in: project, sceneID: rooftop.id, shotID: arrival.id, frames: 124
        )
        arrivalTake.cost.gpuCost = 0.18
        try project.saveTake(arrivalTake, sceneID: rooftop.id)
        _ = try await ProductionMovieFixture.deliver(
            in: project, sceneID: rooftop.id, shotID: arrival.id, frames: 124
        )
        _ = try await ProductionMovieFixture.deliver(
            in: project, sceneID: rooftop.id, shotID: arrival.id, frames: 124
        )
        let railTake = try await ProductionMovieFixture.deliver(
            in: project, sceneID: rooftop.id, shotID: railing.id, frames: 124
        )

        var edit = SceneEdit()
        edit.chosenTakeByShot = [
            rooftop.shots[0].id: skyTake.id.uuidString,
            arrival.id: arrivalTake.id.uuidString,
            railing.id: railTake.id.uuidString,
        ]
        edit.placements = [
            SceneEdit.Placement(placementID: UUID(), shotID: rooftop.shots[0].id),
            SceneEdit.Placement(placementID: UUID(), shotID: arrival.id),
            SceneEdit.Placement(placementID: UUID(), shotID: railing.id),
        ]
        try project.saveEdit(edit, replacing: .init(), for: rooftop.id)
        try await verifyCityLightsCopy(at: folder, expectedSize: nil)
    }

    @Test(.enabled(if: Self.shippingCityLightsZipURL != nil))
    func shippingCityLightsZipCopyExercisesFirstAppearanceCutOmittedSceneAndRooftopExport() async throws {
        ManualCheckHarness.prohibitActivation()
        let zipURL = try #require(Self.shippingCityLightsZipURL)
        let work = temporaryTestDirectory("shipping-city-lights")
        defer { try? FileManager.default.removeItem(at: work) }

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-qq", zipURL.path, "-d", work.path]
        try unzip.run()
        unzip.waitUntilExit()
        try #require(unzip.terminationStatus == 0, "Failed to unpack \(zipURL.path)")

        let folder = work.appendingPathComponent("City Lights")
        try await verifyCityLightsCopy(at: folder, expectedSize: CGSize(width: 1024, height: 576))
    }

    private func verifyCityLightsCopy(at folder: URL, expectedSize: CGSize?) async throws {
        var project = try ProductionProject.open(at: folder)
        #expect(project.name == "City Lights")
        let rooftop = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let nightMarket = try #require(project.scenes.first { $0.name == "Night market" })

        try await verifySuppliedCutAndSpend(at: folder)
        try await verifyExports(
            project: project,
            rooftop: rooftop,
            nightMarket: nightMarket,
            expectedSize: expectedSize
        )
        try await verifyNoraFirstAppearance(in: &project, folder: folder)
    }

    private func verifySuppliedCutAndSpend(at folder: URL) async throws {
        let inspectJSON = try await ManualCheckHarness.jsonObject(ProductionCommand.run(["inspect", folder.path]))
        let scenes = try #require(inspectJSON["scenes"] as? [[String: Any]])
        let rooftopInspect = try #require(scenes.first { $0["name"] as? String == "Rooftop scene" })
        let nightInspect = try #require(scenes.first { $0["name"] as? String == "Night market" })
        #expect((rooftopInspect["placements"] as? [[String: Any]])?.count == 3)
        #expect(rooftopInspect["durationFrames"] as? Int == 372)
        #expect((nightInspect["placements"] as? [[String: Any]])?.isEmpty == true)

        let rooftopShots = try #require(rooftopInspect["shots"] as? [[String: Any]])
        let arrivalInspect = try #require(rooftopShots.first { $0["name"] as? String == "Arrival" })
        #expect((arrivalInspect["takes"] as? [[String: Any]])?.count == 3)
        #expect(arrivalInspect["chosenTakeID"] is String)

        let spendJSON = try await ManualCheckHarness.jsonObject(ProductionCommand.run(["spend", folder.path]))
        #expect(spendJSON["knownEstimate"] as? Double == 0.18)
        #expect(spendJSON["perChosenTake"] == nil)
        #expect(spendJSON["incomplete"] as? Bool == false)
        let spendLines = try #require(spendJSON["lines"] as? [[String: Any]])
        #expect(spendLines.count == 5)
        #expect(spendLines.filter { $0["estimatedCost"] != nil }.count == 1)
    }

    private func verifyExports(
        project: ProductionProject,
        rooftop: PrevisScene,
        nightMarket: PrevisScene,
        expectedSize: CGSize?
    ) async throws {
        let folder = project.directory
        let film = try await project.resolveFilm()
        #expect(film.sections.map(\.scene.id) == [rooftop.id])
        #expect(film.leftOut.map(\.name) == [nightMarket.name])

        let wholeOut = folder.appendingPathComponent("WholeExport")
        try FileManager.default.createDirectory(at: wholeOut, withIntermediateDirectories: true)
        do {
            _ = try await ProductionCommand.run(["export", folder.path, "--out", wholeOut.path])
            Issue.record("Whole-film export should fail when Night market has an empty cut.")
        } catch {
            #expect(error.localizedDescription.contains("Night market"))
        }

        let sceneOut = folder.appendingPathComponent("RooftopExport")
        try FileManager.default.createDirectory(at: sceneOut, withIntermediateDirectories: true)
        let exportedPath = try await ProductionCommand.run([
            "export", folder.path, "--scene", rooftop.id, "--out", sceneOut.path,
        ])
        let exportedURL = URL(fileURLWithPath: exportedPath)
        #expect(FileManager.default.fileExists(atPath: exportedURL.path))
        let asset = AVURLAsset(url: exportedURL)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let duration = try await asset.load(.duration)
        #expect(Int(round(CMTimeGetSeconds(duration) * 24)) == 372)
        if let expectedSize {
            let size = try await video.load(.naturalSize)
            #expect(size == expectedSize)
        }
    }

    private func verifyNoraFirstAppearance(in project: inout ProductionProject, folder: URL) async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let nora = try #require(project.assets.first { $0.name == "NORA7" })
        #expect(project.entry(of: nora)?.appearances.count == 1)
        let session = ManualCheckHarness.makeSession(in: folder, preferences: preferences.defaults)
        session.production = project

        let before = ShotControls(
            content: CastAppearances(session: session, asset: nora, project: project).pickerStyle(.inline),
            size: CGSize(width: 520, height: 180)
        )
        try await before.requireText("New appearance…")
        #expect(!before.containsText("Appearance"))
        #expect(!before.containsText("Name…"))
        before.close()

        let shortHair = try project.addAppearance(named: "Short hair", copying: nora.id)
        session.production = project
        let after = ShotControls(
            content: CastAppearances(session: session, asset: shortHair, project: project).pickerStyle(.inline),
            size: CGSize(width: 520, height: 180)
        )
        try await after.requireText("Appearance")
        try await after.requireText("Name…")
        try await after.requireText("Default")
        try await after.requireText("Short hair")
        after.close()

        let reopened = try ProductionProject.open(at: folder)
        let reopenedNora = try #require(reopened.assets.first { $0.id == nora.id })
        #expect(reopened.entry(of: reopenedNora)?.appearances.count == 2)
    }
}
