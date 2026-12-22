@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

struct WorldEntryTests {
    @Test func aFlatProjectOpensAsEntriesAndKeepsEveryAssetBindable() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        let file = root.appendingPathComponent("production.json")
        let roles: [ReferenceAssetRole] = [.character, .style, .outfit, .item, .location, .subject, .motion]
        let flat = roles.map { ProductionAsset(assetID: UUID(), slug: $0.rawValue, name: $0.title, role: $0) }
        let assets = try #require(String(bytes: JSONEncoder().encode(flat), encoding: .utf8))
        let old = #"{"version":1,"projectID":"\#(project.id)","name":"Old","assets":\#(assets)}"#
        try Data(old.utf8).write(to: file)

        var opened = try ProductionProject.open(at: root)
        #expect(opened.entries.map(\.kind) == [.character, .artifact, .artifact, .location, .character])
        #expect(opened.materials.map(\.role) == [.style, .motion])
        #expect(Set(opened.assets.map(\.id)) == Set(flat.map(\.id)))
        #expect(try Data(contentsOf: file) == Data(old.utf8))

        var renamed = try #require(opened.assets.first)
        renamed.name = "Nora"
        try opened.storeAsset(renamed)
        let reopened = try ProductionProject.open(at: root)
        #expect(reopened.entries == opened.entries && reopened.materials == opened.materials)
        #expect(reopened.entries.first?.name == "Nora")
    }

    @Test func aNewAppearanceCopiesThePicturesAndStaysTheSamePerson() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root.appendingPathComponent("Film"))
        let nora = project.newAsset(name: "Nora", role: .character)
        try project.storeAsset(nora)
        let picture = root.appendingPathComponent("portrait.png")
        try Data([1, 2]).write(to: picture)
        try project.addPictures([picture], cuts: [:], to: nora.id)

        let wet = try project.addAppearance(named: " Soaked coat ", copying: nora.id)
        #expect(wet.name == "Nora" && wet.appearance == "Soaked coat")
        #expect(wet.slug != nora.slug)
        let entry = try #require(project.entries.first)
        #expect(project.entries.count == 1 && entry.appearances.map(\.id) == [nora.id, wet.id])
        #expect(project.characterAssets.map(\.id) == [nora.id])

        // Each appearance owns its files, so editing one leaves the other alone.
        try project.removePicture(#require(wet.pictures.first).id, from: wet.id)
        let kept = try #require(project.assets.first { $0.id == nora.id }?.pictures.first)
        #expect(try Data(contentsOf: kept.source(in: project.directory)) == Data([1, 2]))

        var renamed = try #require(project.assets.first { $0.id == wet.id })
        renamed.name = "Nora Jones"
        try project.storeAsset(renamed)
        #expect(project.entries.first?.appearances.map(\.name) == ["Nora Jones", "Nora Jones"])
        #expect(throws: StudioError.self) { try project.addAppearance(named: "soaked COAT", copying: nora.id) }
        var clash = try #require(project.assets.first { $0.id == nora.id })
        clash.appearance = "Soaked Coat"
        #expect(throws: StudioError.self) { try project.storeAsset(clash) }
        #expect(renamed.title == "Nora Jones · Soaked coat")
        #expect(try ProductionProject.open(at: project.directory).entries == project.entries)
    }

    @Test func bringingInALaterAppearanceKeepsTheCharactersVoice() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root.appendingPathComponent("First"))
        let nora = project.newAsset(name: "Nora", role: .character)
        try project.storeAsset(nora)
        try project.setChosenVoice(VoiceChoice(provider: .gemini, voiceID: "Zephyr", chosenAt: Date()), for: nora.id)
        let wet = try project.addAppearance(named: "Soaked coat", copying: nora.id)

        var other = try ProductionProject.create(at: root.appendingPathComponent("Second"))
        let copied = try other.copyAsset(wet, from: project.directory, build: nil)
        #expect(copied.title == "Nora · Soaked coat")
        #expect(other.voiceOwner(of: copied).voiceCasting?.chosenVoice?.voiceID == "Zephyr")
    }

    @Test func changingARoleMovesAnEntryButNeverSplitsItsAppearances() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var spires = project.newAsset(name: "The Hanging Spires", role: .style)
        try project.storeAsset(spires)
        #expect(project.entries.isEmpty)
        spires.role = .location
        try project.storeAsset(spires)
        #expect(project.materials.isEmpty && project.entries.map(\.kind) == [.location])
        #expect(project.assets.map(\.slug) == [spires.slug])
        spires.role = .item
        try project.storeAsset(spires)
        #expect(try ProductionProject.open(at: root).entries.map(\.kind) == [.artifact])

        try project.addAppearance(named: "Restored", copying: spires.id)
        spires.role = .style
        #expect(throws: StudioError.self) { try project.storeAsset(spires) }
        #expect(project.entries.first?.appearances.count == 2 && project.materials.isEmpty)
    }
}
