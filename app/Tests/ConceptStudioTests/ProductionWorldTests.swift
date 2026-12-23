@testable import ConceptStudio
import Foundation
import PrevisCore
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
        try film.saveToWorld(Set(film.entries.map(\.id)), note: "Start", named: "City", in: library)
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
        let pin = first.world
        #expect(try Set(first.worldMembership().values) == [.shared])

        var second = try film("Second", in: root)
        try second.useWorld(pin.worldID, version: pin.version, in: library)
        #expect(second.world.version == pin.version)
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
        let start = first.world
        var second = try film("Second", in: root)
        try second.useWorld(start.worldID, version: start.version, in: library)

        try change("Nora", in: &first, to: "Now with a scar.")
        let nora = try entry("Nora", in: first)
        #expect(try first.worldMembership()[nora.id] == .changed)
        try first.saveToWorld([nora.id], note: "Scar", in: library)
        #expect(try first.worldMembership()[nora.id] == .shared)
        #expect(library.world(start.worldID)?.versions.map(\.note) == ["Started with the film", "Start", "Scar"])
        #expect(try library.open(start.version, of: start.worldID).entries.first { $0.name == "Nora" }?
            .appearances[0].description == "")

        #expect(try entry("Nora", in: second).appearances[0].description == "")
        var audition = try entry("Nora", in: second).appearances[0]
        audition.voiceCasting?.lines = ["Kept in this film."]
        try second.storeAsset(audition)
        #expect(try second.updateFromWorld(in: library) == [])
        let updated = try entry("Nora", in: second).appearances[0]
        #expect(updated.description == "Now with a scar." && updated.voiceCasting?.lines == ["Kept in this film."])
        #expect(second.world.version == first.world.version)
    }

    @Test func twoFilmsThatChangeTheSamePersonNeverOverwriteEachOther() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var first = try city(in: root, library)
        let pin = first.world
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
        let start = film.world
        try change("Nora", in: &film, to: "Scar.")
        try film.saveToWorld([entry("Nora", in: film).id], note: "Scar", in: library)
        try change("Coat", in: &film, to: "Torn.")

        #expect(try film.useWorldVersion(start.version, in: library) == ["Coat"])
        #expect(film.world.version == start.version)
        #expect(try entry("Nora", in: film).appearances[0].description == "")
        #expect(try entry("Coat", in: film).appearances[0].description == "Torn.")
        #expect(library.world(start.worldID)?.versions.count == 3)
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
        let pin = first.world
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

    @Test func goingBackKeepsNewerRefPacksWithoutCallingThemChanges() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        let start = film.world, nora = try entry("Nora", in: film)
        try change("Nora", in: &film, to: "Scar.")
        _ = try writeTestRefPackBuild(
            in: film.directory, slug: "nora", name: "Nora", role: .character, buildID: "build-2"
        )
        #expect(try film.worldMembership()[nora.id] == .changed)
        try film.saveToWorld([nora.id], note: "Scar", in: library)

        #expect(try film.useWorldVersion(start.version, in: library).isEmpty)
        #expect(film.refPackBuilds(slug: "nora").count == 2)
        #expect(try Set(film.worldMembership().values) == [.shared])
        #expect(try film.updateFromWorld(in: library).isEmpty)
        #expect(try entry("Nora", in: film).appearances[0].description == "Scar.")
        #expect(try Set(film.worldMembership().values) == [.shared])
    }

    @Test(arguments: [true, false]) func goingBackKeepsAnAppearanceInUse(byAShot: Bool) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        let start = film.world, nora = try entry("Nora", in: film)
        let wet = try film.addAppearance(named: "Wet", copying: nora.id)
        _ = try film.addAppearance(named: "Unused", copying: nora.id)
        try film.saveToWorld([nora.id], note: "Wet", in: library)
        let newest = film.world
        var scene = try film.createScene(named: "Rain")
        let cast = film.shotsURL(for: scene.id).deletingLastPathComponent().appendingPathComponent("cast.json")
        if byAShot { scene.shots[0].referenceAssetSlugs = [wet.slug] } else {
            try JSONEncoder().encode([SceneCastMember(slug: wet.slug)]).write(to: cast)
        }
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: film.shotsURL(for: scene.id)
        )
        try film.reloadScenes()

        #expect(try film.useWorldVersion(start.version, in: library).isEmpty)
        #expect(try entry("Nora", in: film).appearances.map(\.appearance) == [nil, "Wet"])
        #expect(try Set(film.worldMembership().values) == [.shared])
        #expect(try film.updateFromWorld(in: library).isEmpty)
        #expect(try entry("Nora", in: film).appearances.count == 3 && film.world == newest)
        #expect(try Set(film.worldMembership().values) == [.shared])
    }

    @Test func sharingTwoPeopleWithNumberedNamesKeepsThemApart() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let first = try city(in: root, library)
        var second = try film("Second", in: root)
        for _ in 0 ..< 2 {
            try second.storeAsset(second.newAsset(name: "Nora", role: .character))
        }
        let own = second.entries.map(\.id)
        #expect(second.assets.map(\.slug) == ["nora", "nora-2"])
        try second.useWorld(first.world.worldID, version: first.world.version, in: library)
        try second.saveToWorld(Set(second.entries.map(\.id)), note: "Everyone", in: library)
        #expect(try second.worldMembership().values.allSatisfy { $0 == .shared })
        #expect(second.entries.prefix(2).map(\.id) == own)
    }

    @Test func aPictureFromATakeRemembersItWhenTheWorldReplacesTheEntry() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        var nora = try entry("Nora", in: film).appearances[0]
        let still = TakeExcerpt(
            kind: .still, sceneID: "scene", shotID: "shot", takeID: UUID(), movieSHA256: "digest", firstFrame: 3,
            lastFrame: 3, startSeconds: 0.125, endSeconds: 0.125
        )
        nora.pictures[0].excerpt = still
        nora.description = "Scar."
        try film.storeAsset(nora)
        try film.undoChanges(to: entry("Nora", in: film).id, in: library)
        #expect(try entry("Nora", in: film).appearances[0].description == "")
        #expect(try entry("Nora", in: film).appearances[0].pictures[0].excerpt == still)
    }

    @Test func anAdapterWithoutItsFileIsNotShared() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        let start = film.world
        let weights = root.appendingPathComponent("nora.safetensors")
        try Data("weights".utf8).write(to: weights)
        let adapter = try HubImportedAdapter(
            id: UUID(),
            source: .init(
                kind: .model, repo: "example/nora", commit: String(repeating: "a", count: 40),
                path: "nora.safetensors", sha256: RunArtifacts.sha256(of: weights)
            ),
            variant: .fl2va, trigger: ""
        )
        var nora = try entry("Nora", in: film).appearances[0]
        nora.importedAdapters = [adapter]
        try film.storeAsset(nora)
        let id = try entry("Nora", in: film).id
        #expect(throws: StudioError.self) { try film.saveToWorld([id], note: "", in: library) }
        #expect(film.world == start && library.world(start.worldID)?.versions.last?.id == start.version)
        try adapter.install(weights, into: film.directory)
        try film.saveToWorld([id], note: "", in: library)
        #expect(film.world.version != start.version)
    }

    @Test func aWorldThatNamesFilesElsewhereIsRefusedAndLeavesNothingBehind() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let pin = try city(in: root, library).world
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
        #expect(library.world(pin.worldID)?.versions.count == 2)
        #expect(throws: StudioError.self) { try library.open("abc123", of: pin.worldID) }
    }

    @Test func everyFilmHasAWorldFromTheStart() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let film = try film("Harbour", in: root)
        #expect(film.world.name == "Harbour" && film.world.isNew)
        #expect(try ProductionProject.open(at: film.directory).world == film.world)
        try library.start(film.world)
        try library.start(film.world)
        let world = try #require(library.world(film.world.worldID))
        #expect(world.versions.map(\.id) == [film.world.version] && world.isEmpty)

        // A film saved before Worlds gets the same one each time it opens.
        let record = ProjectFolderKind.production.recordURL(in: film.directory)
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        saved["world"] = nil
        try JSONSerialization.data(withJSONObject: saved).write(to: record)
        #expect(try ProductionProject.open(at: film.directory).world == film.world)
    }

    @Test func aFilmMovesToAnotherWorldAndKeepsItsOwnCast() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let first = try city(in: root, library)
        var second = try film("Second", in: root)
        let guest = second.newAsset(name: "Guest", role: .character)
        try second.storeAsset(guest)
        try second.saveToWorld([guest.id], note: "", in: library)
        let left = second.world
        try second.useWorld(first.world.worldID, version: first.world.version, in: library)
        #expect(second.world == first.world && second.entries.count == 3)
        #expect(try second.worldMembership()[guest.id] == .own)
        #expect(library.world(left.worldID)?.versions.last?.id == left.version)
    }

    @Test func aFailedUpdateLeavesTheFilmAsItWas() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var first = try city(in: root, library)
        var second = try film("Second", in: root)
        try second.useWorld(first.world.worldID, version: first.world.version, in: library)
        let before = second.world

        let picture = root.appendingPathComponent("portrait.png")
        let zoe = first.newAsset(name: "Zoe", role: .character)
        try first.storeAsset(zoe)
        try first.addPictures([picture], cuts: [:], to: zoe.id)
        try change("Nora", in: &first, to: "Scar.")
        _ = try writeTestRefPackBuild(
            in: first.directory, slug: "nora", name: "Nora", role: .character, buildID: "build-2"
        )
        try first.saveToWorld(Set(first.entries.map(\.id)), note: "", in: library)
        // Zoe's picture goes missing from the version on this Mac, and Nora comes before her.
        let version = try library.open(first.world.version, of: first.world.worldID)
        let path = try #require(entry("Zoe", in: first).appearances[0].pictures.first).original
        let file = version.folder.appendingPathComponent(path), aside = root.appendingPathComponent("aside.png")
        try FileManager.default.moveItem(at: file, to: aside)
        #expect(throws: StudioError.self) { try second.updateFromWorld(in: library) }
        #expect(second.world == before && second.refPackBuilds(slug: "nora").count == 1)

        try FileManager.default.moveItem(at: aside, to: file)
        #expect(try second.updateFromWorld(in: library).isEmpty)
        #expect(try entry("Nora", in: second).appearances[0].description == "Scar.")
        #expect(try Set(second.worldMembership().values) == [.shared])
    }

    @Test func aLongNameStillGetsANumberInTheWorld() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let name = String(repeating: "n", count: ReferenceAssetSlug.maxLength)
        var films = try ["First", "Second"].map { try film($0, in: root) }
        for index in films.indices {
            try films[index].storeAsset(films[index].newAsset(name: name, role: .character))
        }
        let ids = films.map { Set($0.entries.map(\.id)) }
        try films[0].saveToWorld(ids[0], note: "", in: library)
        try films[1].useWorld(films[0].world.worldID, version: films[0].world.version, in: library)
        try films[1].saveToWorld(ids[1], note: "", in: library)
        #expect(try films[1].worldMembership().values.count { $0 == .shared } == 2)
    }

    @Test func comingBackToAWorldKeepsTheNamesTheShotsUse() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let city = try city(in: root, library).world
        var other = try film("Other", in: root)
        let hat = other.newAsset(name: "Hat", role: .outfit)
        try other.storeAsset(hat)
        try other.saveToWorld([hat.id], note: "", in: library)

        var film = try film("Second", in: root)
        try film.storeAsset(film.newAsset(name: "Nora", role: .character))
        try film.useWorld(city.worldID, version: city.version, in: library)
        let slugs = film.assets.map(\.slug)
        try film.useWorld(other.world.worldID, version: other.world.version, in: library)
        #expect(try film.useWorld(city.worldID, version: city.version, in: library).isEmpty)
        #expect(film.assets.map(\.slug).prefix(slugs.count) == slugs[...])
        #expect(try film.worldMembership().values.count { $0 == .shared } == 2)
    }

    @Test func aFilmMovedToAnotherMacKeepsItsWorldGoingThere() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try city(in: root, WorldLibrary(root: root.appendingPathComponent("Worlds")))
        let elsewhere = WorldLibrary(root: root.appendingPathComponent("Another Mac"))
        let nora = try entry("Nora", in: film), pin = film.world
        #expect(throws: StudioError.self) { try film.updateFromWorld(in: elsewhere) }
        #expect(throws: StudioError.self) { try film.saveToWorld([nora.id], note: "", in: elsewhere) }
        try film.restoreWorld(in: elsewhere)
        #expect(film.world == pin && elsewhere.worlds().map(\.name) == ["City"])
        try change("Nora", in: &film, to: "Scar.")
        try film.saveToWorld([nora.id], note: "Scar", in: elsewhere)
        #expect(elsewhere.world(pin.worldID)?.versions.count == 2)
    }
}
