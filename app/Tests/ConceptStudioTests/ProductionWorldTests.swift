@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

struct ProductionWorldTests {
    private func film(_ name: String, in root: URL) throws -> ProductionProject {
        try ProductionProject.create(at: root.appendingPathComponent(name))
    }

    /// Nora in a coat, with a picture and a RefPack, saved as the World “City”.
    private func city(in root: URL, _ library: WorldLibrary) throws -> ProductionProject {
        var film = try film("First", in: root)
        var nora = film.newAsset(name: "Nora", role: .character)
        let coat = film.newAsset(name: "Coat", role: .outfit)
        var casting = CharacterVoiceCasting()
        casting.lines = ["A private audition line."]
        casting.chosenVoice = VoiceChoice(provider: .gemini, voiceID: "Zephyr", chosenAt: Date(), notes: "Private note")
        nora.voiceCasting = casting
        try film.storeAsset(nora)
        try film.storeAsset(coat)
        let picture = root.appendingPathComponent("portrait.png")
        try Data([1, 2]).write(to: picture)
        try film.addPictures([picture], cuts: [:], to: nora.id)
        _ = try writeTestRefPackBuild(in: film.directory, slug: nora.slug, name: "Nora", role: .character)
        try film.makeWorld(named: "City", in: library)
        return film
    }

    private func change(_ name: String, in film: inout ProductionProject, to description: String) throws {
        var asset = try #require(film.assets.first { $0.name == name })
        asset.description = description
        try film.storeAsset(asset)
    }

    private func entry(_ name: String, in film: ProductionProject) throws -> WorldEntry {
        try #require(film.entries.first { $0.name == name })
    }

    @Test func aSecondFilmGetsTheSameNoraWithHerFilesAndNoneOfThePrivateWork() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let first = try city(in: root, library)
        let pin = try #require(first.world)
        #expect(try Set(first.worldMembership().values) == [.shared])

        var second = try film("Second", in: root)
        try second.useWorld(pin.worldID, version: pin.version, in: library)
        #expect(second.world?.version == pin.version)
        let nora = try entry("Nora", in: second).appearances[0]
        let picture = try #require(nora.pictures.first)
        #expect(try Data(contentsOf: picture.source(in: second.directory)) == Data([1, 2]))
        #expect(second.refPackBuilds(slug: nora.slug).count == 1)
        #expect(try entry("Coat", in: second).appearances.count == 1)
        #expect(nora.voiceCasting?.chosenVoice?.voiceID == "Zephyr")
        #expect(try Set(second.worldMembership().values) == [.shared])
        #expect(try ProductionProject.open(at: second.directory).world == second.world)

        let version = try library.open(pin.version, of: pin.worldID)
        let files = try #require(FileManager.default.enumerator(at: version.folder, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "json" {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("private audition") && !text.contains("Private note"))
        }
    }

    @Test func aChangeReachesAnotherFilmOnlyWhenItUpdates() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var first = try city(in: root, library)
        let start = try #require(first.world)
        var second = try film("Second", in: root)
        try second.useWorld(start.worldID, version: start.version, in: library)

        try change("Nora", in: &first, to: "Now with a scar.")
        let nora = try entry("Nora", in: first)
        #expect(try first.worldMembership()[nora.id] == .changed)
        try first.saveToWorld([nora.id], note: "Scar", in: library)
        #expect(try first.worldMembership()[nora.id] == .shared)
        #expect(library.world(start.worldID)?.versions.map(\.note) == ["Started from First", "Scar"])
        #expect(try library.open(start.version, of: start.worldID).entries.first { $0.name == "Nora" }?
            .appearances[0].description == "")

        #expect(try entry("Nora", in: second).appearances[0].description == "")
        var audition = try entry("Nora", in: second).appearances[0]
        audition.voiceCasting?.lines = ["Kept in this film."]
        try second.storeAsset(audition)
        #expect(try second.updateFromWorld(in: library) == [])
        let updated = try entry("Nora", in: second).appearances[0]
        #expect(updated.description == "Now with a scar." && updated.voiceCasting?.lines == ["Kept in this film."])
        #expect(second.world?.version == first.world?.version)
    }

    @Test func twoFilmsThatChangeTheSamePersonNeverOverwriteEachOther() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var first = try city(in: root, library)
        let pin = try #require(first.world)
        var second = try film("Second", in: root)
        try second.useWorld(pin.worldID, version: pin.version, in: library)
        try change("Nora", in: &first, to: "Scar.")
        try first.saveToWorld([entry("Nora", in: first).id], note: "Scar", in: library)
        try change("Nora", in: &second, to: "Glasses.")
        try change("Coat", in: &first, to: "Torn.")
        try first.saveToWorld([entry("Coat", in: first).id], note: "Torn", in: library)

        let nora = try entry("Nora", in: second)
        #expect(throws: StudioError.self) { try second.saveToWorld([nora.id], note: "Glasses", in: library) }
        #expect(try second.updateFromWorld(in: library) == ["Nora"])
        #expect(try entry("Nora", in: second).appearances[0].description == "Glasses.")
        #expect(try entry("Coat", in: second).appearances[0].description == "Torn.")
        #expect(try second.worldMembership()[nora.id] == .changed)
        try second.saveToWorld([nora.id], note: "Glasses", in: library)
        #expect(try first.updateFromWorld(in: library) == [])
        #expect(try entry("Nora", in: first).appearances[0].description == "Glasses.")
        #expect(try entry("Coat", in: first).appearances[0].description == "Torn.")
    }

    @Test func aFilmCanGoBackWithoutMovingTheWorldOrLosingItsOwnChanges() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        let start = try #require(film.world)
        try change("Nora", in: &film, to: "Scar.")
        try film.saveToWorld([entry("Nora", in: film).id], note: "Scar", in: library)
        try change("Coat", in: &film, to: "Torn.")

        #expect(try film.useWorldVersion(start.version, in: library) == ["Coat"])
        #expect(film.world?.version == start.version)
        #expect(try entry("Nora", in: film).appearances[0].description == "")
        #expect(try entry("Coat", in: film).appearances[0].description == "Torn.")
        #expect(library.world(start.worldID)?.versions.count == 2)
        // The World has moved on, so this film can't save over it from an older version.
        let coat = try entry("Coat", in: film).id
        #expect(throws: StudioError.self) { try film.saveToWorld([coat], note: "", in: library) }

        try film.undoChanges(to: coat, in: library)
        #expect(try entry("Coat", in: film).appearances[0].description == "")
        #expect(try Set(film.worldMembership().values) == [.shared])
        try film.updateFromWorld(in: library)
        #expect(try entry("Nora", in: film).appearances[0].description == "Scar.")
    }

    @Test func aFilmWithItsOwnNoraKeepsHerAndItsShots() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let first = try city(in: root, library)
        let pin = try #require(first.world)
        var second = try film("Second", in: root)
        let own = second.newAsset(name: "Nora", role: .character)
        let coat = second.newAsset(name: "Coat", role: .outfit)
        for asset in [own, coat] {
            try second.storeAsset(asset)
        }
        try second.useWorld(pin.worldID, version: pin.version, in: library)
        #expect(second.assets.count == 4 && Set(second.assets.map(\.slug)).count == 4)
        #expect(second.assets.first { $0.id == own.id }?.slug == own.slug)
        let shared = try #require(second.assets.first { $0.name == "Nora" && $0.id != own.id })
        let sharedCoat = try #require(second.assets.first { $0.name == "Coat" && $0.id != coat.id })
        #expect(second.refPackBuilds(slug: shared.slug).count == 1)
        #expect(try second.worldMembership() == [
            own.id: .own, coat.id: .own, shared.id: .shared, sharedCoat.id: .shared,
        ])

        // The film's own Nora joins under a free name, and arrives in the first film as somebody new.
        try second.saveToWorld([own.id], note: "Another Nora", in: library)
        var again = first
        #expect(try again.updateFromWorld(in: library) == [])
        #expect(again.entries.count { $0.name == "Nora" } == 2)
        #expect(try again.worldMembership().values.allSatisfy { $0 == .shared })
    }

    @Test func aWorldThatNamesFilesElsewhereIsRefusedAndLeavesNothingBehind() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let pin = try #require(city(in: root, library).world)
        let good = try library.open(pin.version, of: pin.worldID)
        let staged = try library.staging()
        try FileManager.default.removeItem(at: staged)
        try FileManager.default.copyItem(at: good.folder, to: staged)
        let nora = try #require(good.entries.first { $0.name == "Nora" })
        let file = WorldVersion.entryURL(nora.id, in: staged)
        let text = try String(contentsOf: file, encoding: .utf8)
        try text.replacingOccurrences(of: "Cast & World/\(nora.id.uuidString)/pictures/", with: "scenes/../")
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: StudioError.self) { try library.add(staged, as: "abc123", note: "Downloaded") }
        #expect(library.world(pin.worldID)?.versions.count == 1)
        #expect(throws: StudioError.self) { try library.open("abc123", of: pin.worldID) }
    }

    @Test func aFilmMovedToAnotherMacKeepsItsCastAndCanLeaveTheWorld() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try city(in: root, WorldLibrary(root: root.appendingPathComponent("Worlds")))
        let elsewhere = WorldLibrary(root: root.appendingPathComponent("Another Mac"))
        let nora = try entry("Nora", in: film)
        #expect(throws: StudioError.self) { try film.updateFromWorld(in: elsewhere) }
        #expect(throws: StudioError.self) { try film.saveToWorld([nora.id], note: "", in: elsewhere) }
        try film.leaveWorld()
        #expect(film.world == nil && film.entries.count == 2 && film.refPackBuilds(slug: "nora").count == 1)
        try film.makeWorld(named: "City again", in: elsewhere)
        #expect(elsewhere.worlds().map(\.name) == ["City again"])
    }
}
