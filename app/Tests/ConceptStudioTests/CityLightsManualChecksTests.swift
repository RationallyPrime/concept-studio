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
        let fixture = ScreenplayTests.fixture.deletingLastPathComponent().appendingPathComponent("City Lights.fountain")
        try await verifyScriptExercise(in: folder, source: fixture)
    }

    @Test(.enabled(if: Self.shippingCityLightsZipURL != nil))
    func shippingCityLightsZipExercisesEditingAndExport() async throws {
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
        if ProcessInfo.processInfo.environment["CONCEPTSTUDIO_CITY_LIGHTS_ZIP"] != nil {
            try await verifyScriptExercise(in: folder, source: folder.appendingPathComponent("City Lights.fountain"))
        }
    }

    private func verifyCityLightsCopy(at folder: URL, expectedSize: CGSize?) async throws {
        var project = try ProductionProject.open(at: folder)
        #expect(project.name == "City Lights")
        let rooftop = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let nightMarket = try #require(project.scenes.first { $0.name == "Night market" })

        // Older installed copies had only the rooftop cut. The current build must ship both scenes.
        let complete = expectedSize != nil && ProcessInfo.processInfo
            .environment["CONCEPTSTUDIO_CITY_LIGHTS_ZIP"] != nil
        let busPlaced = try !project.edit(for: nightMarket.id).placements.isEmpty
        if complete {
            #expect(busPlaced)
            #expect(project.defaultShape == .landscape)
            let review = try project.editorialReview(for: rooftop.id)
            #expect(review?.notes.count == 2)
        }
        try await verifySuppliedCutAndSpend(at: folder, busPlaced: busPlaced)
        try await verifyExports(
            project: project,
            rooftop: rooftop,
            nightMarket: nightMarket, busPlaced: busPlaced,
            expectedSize: expectedSize
        )
        try await verifyNoraFirstAppearance(in: &project, folder: folder)
        try await verifyArrivalEdit(folder: folder, sceneID: rooftop.id)
    }

    private func verifyScriptExercise(in folder: URL, source: URL) async throws {
        let project = try ProductionProject.open(at: folder)
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let railing = try #require(scene.shots.first { $0.name == "Railing" })
        try project.addScreenplay(from: source)
        let original = try #require(try project.screenplay())
        let clicks = original.script.search("CLICK")
        try #require(clicks.count == 3)
        var updated = original
        updated.link(clicks[1], to: [.init(sceneID: scene.id, shotID: railing.id)])
        try project.saveScreenplay(updated, replacing: original)
        let response = try await ProductionCommand.run(["script", project.directory.path, "--find", "CLICK"])
        let result = try ManualCheckHarness.jsonObject(response)
        let passages = try #require(result["passages"] as? [[String: Any]])
        #expect(passages.map { $0["coverage"] as? String } == [nil, "in_cut", nil])
    }

    private func verifyArrivalEdit(folder: URL, sceneID: String) async throws {
        let scene = ["--scene", sceneID]
        let inspect = ["inspect", folder.path] + scene
        let original = try await ProductionCommand.run(inspect)
        let snapshot = try ManualCheckHarness.jsonObject(original)
        let revision = try #require(snapshot["revision"] as? String)
        let shots = try #require(snapshot["shots"] as? [[String: Any]])
        let arrival = try #require(shots.first { $0["name"] as? String == "Arrival" })
        let shotID = try #require(arrival["id"] as? String)
        let chosen = try #require(arrival["chosenTakeID"] as? String)
        let takes = try #require(arrival["takes"] as? [[String: Any]])
        let alternative = try #require(takes.compactMap { $0["id"] as? String }.first { $0 != chosen })
        let placements = try #require(snapshot["placements"] as? [[String: Any]])
        let placement = try #require(placements.first { $0["shotID"] as? String == shotID })
        let placementID = try #require(placement["id"] as? String)

        let choose = ["choose", folder.path] + scene + [
            "--shot", shotID, "--take", alternative, "--revision", revision,
        ]
        let preview = try await ManualCheckHarness.jsonObject(ProductionCommand.run(choose + ["--dry-run"]))
        #expect(preview["saved"] as? Bool == false)
        let unchanged = try await ProductionCommand.run(inspect)
        #expect(unchanged == original)
        let saved = try await ManualCheckHarness.jsonObject(ProductionCommand.run(choose))
        let updated = try #require(saved["scene"] as? [String: Any])
        let nextRevision = try #require(updated["revision"] as? String)
        #expect(nextRevision != revision)
        let trim = ["trim", folder.path] + scene + [
            "--placement", placementID, "--in-frame", "12", "--out-frame-exclusive", "48", "--revision", nextRevision,
        ]
        let trimPreview = try await ManualCheckHarness.jsonObject(ProductionCommand.run(trim + ["--dry-run"]))
        #expect(trimPreview["saved"] as? Bool == false)
        _ = try await ProductionCommand.run(trim)
        let reopened = try await ManualCheckHarness.jsonObject(ProductionCommand.run(inspect))
        let result = try #require(reopened["placements"] as? [[String: Any]])
        let trimmed = try #require(result.first { $0["id"] as? String == placementID })
        #expect(trimmed["takeID"] as? String == alternative)
        #expect(trimmed["inFrame"] as? Int == 12)
        #expect(trimmed["outFrameExclusive"] as? Int == 48)
        #expect(reopened["durationFrames"] as? Int == 284)
    }

    private func verifySuppliedCutAndSpend(at folder: URL, busPlaced: Bool) async throws {
        let inspectJSON = try await ManualCheckHarness.jsonObject(ProductionCommand.run(["inspect", folder.path]))
        let scenes = try #require(inspectJSON["scenes"] as? [[String: Any]])
        let rooftopInspect = try #require(scenes.first { $0["name"] as? String == "Rooftop scene" })
        let nightInspect = try #require(scenes.first { $0["name"] as? String == "Night market" })
        #expect((rooftopInspect["placements"] as? [[String: Any]])?.count == 3)
        #expect(rooftopInspect["durationFrames"] as? Int == 372)
        #expect((nightInspect["placements"] as? [[String: Any]])?.count == (busPlaced ? 1 : 0))

        let rooftopShots = try #require(rooftopInspect["shots"] as? [[String: Any]])
        let arrivalInspect = try #require(rooftopShots.first { $0["name"] as? String == "Arrival" })
        #expect((arrivalInspect["takes"] as? [[String: Any]])?.count == 3)
        #expect(arrivalInspect["chosenTakeID"] is String)

        let spendJSON = try await ManualCheckHarness.jsonObject(ProductionCommand.run(["spend", folder.path]))
        #expect(spendJSON["knownEstimate"] as? Double == 0.18)
        #expect(spendJSON["perChosenTake"] == nil)
        #expect(spendJSON["incomplete"] as? Bool == false)
        let spendLines = try #require(spendJSON["lines"] as? [[String: Any]])
        #expect(spendLines.count == (busPlaced ? 6 : 5))
        #expect(spendLines.filter { $0["estimatedCost"] != nil }.count == 1)
    }

    private func verifyExports(
        project: ProductionProject,
        rooftop: PrevisScene,
        nightMarket: PrevisScene, busPlaced: Bool,
        expectedSize: CGSize?
    ) async throws {
        let folder = project.directory
        let film = try await project.resolveFilm()
        #expect(film.sections.map(\.scene.id) == (busPlaced ? [rooftop.id, nightMarket.id] : [rooftop.id]))
        #expect(film.leftOut.map(\.name) == (busPlaced ? [] : [nightMarket.name]))

        let wholeOut = folder.appendingPathComponent("WholeExport")
        try FileManager.default.createDirectory(at: wholeOut, withIntermediateDirectories: true)
        let command = ["export", folder.path, "--out", wholeOut.path]
        if busPlaced {
            let movie = try await ProductionCommand.run(command)
            let duration = try await AVURLAsset(url: URL(fileURLWithPath: movie)).load(.duration)
            #expect(Int(round(CMTimeGetSeconds(duration) * 24)) == 496)
        } else {
            do {
                _ = try await ProductionCommand.run(command)
                Issue.record("Whole-film export should fail when Night market has an empty cut.")
            } catch {
                #expect(error.localizedDescription.contains("Night market"))
            }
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
