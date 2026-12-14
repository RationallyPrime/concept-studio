import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

@Suite("Paired reference dataset")
struct PairedReferenceDatasetTests {
    /// A shot with a customer and a suit, resolved the way a render resolves it.
    private func fitting(
        in root: URL, suitFirst: Bool = false, views: [ReferenceMediaKind] = [.image]
    ) throws -> ShotReferenceMap {
        let customer = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "customer", name: "Customer", role: .character,
            description: "A tall man with short grey hair and broad shoulders.",
            visualEntries: views, visualTokensRefPack: 289, visualTokensRefMod: 1024
        )
        let suit = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "suit", name: "Suit", role: .outfit,
            description: "A navy two-piece suit with peak lapels.",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 1024
        )
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].referenceAssetSlug = "customer"
        scene.shots[0].referenceAssetSlugs = suitFirst ? ["suit", "customer"] : ["customer", "suit"]
        return ReferenceAssetCatalog.resolve(scene: scene, shot: scene.shots[0], catalog: [customer, suit])
    }

    private func picture(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    @Test func trainingShowsTheSamePicturesAndWordsAsTheShot() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let map = try fitting(in: root)
        let folder = root.appendingPathComponent("dataset")
        let pairings = try PairedReferenceDataset.write([
            .init(
                references: map,
                pictures: ["customer": picture("man.jpg", in: root), "suit": picture("suit.PNG", in: root)],
                answer: picture("fitted.jpg", in: root),
                description: "<Subject 1> stands facing the camera wearing the outfit in <Picture 2>."
            ),
        ], to: folder)

        // The trainer numbers its reference folders; they must be the shot's <Picture 1>, <Picture 2>.
        let pairing = try #require(pairings.first)
        let tags = Dictionary(uniqueKeysWithValues: map.groups.map { ($0.slug, $0.tags) })
        #expect(pairing.references.map(\.tag) == ["<Picture 1>", "<Picture 2>"])
        #expect(pairing.references.map(\.name) == ["<Picture 1>", "<Picture 2>"].map { tag in
            map.groups.first { $0.tags == [tag] }?.name
        })
        #expect(tags["customer"] == ["<Picture 1>"] && tags["suit"] == ["<Picture 2>"])
        #expect(pairing.references.map(\.file) == ["references/1-character/0001.jpg", "references/2-outfit/0001.png"])

        // The caption opens with exactly the reference sections the frozen shot sends.
        let shot = ShotPromptCompiler.sharedReferenceSections(for: map)
        let caption = try String(contentsOf: folder.appendingPathComponent("answers/0001.txt"), encoding: .utf8)
        #expect(caption == pairing.caption)
        #expect(caption.components(separatedBy: "\n").prefix(
            shot.joined(separator: "\n")
                .components(separatedBy: "\n").count
        ).joined(separator: "\n") == shot.joined(separator: "\n"))
        #expect(caption.hasSuffix(
            "detailed_description: <Subject 1> stands facing the camera wearing "
                + "the outfit in <Picture 2>."
        ))

        let manifest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: folder.appendingPathComponent("pairs.json"))
        ) as? [String: Any]
        #expect(manifest?["roles"] as? [String] == ["character", "outfit"])
        #expect(manifest?["pairs"] as? [[String: String]] == [[
            "target": "answers/0001.jpg", "character": "references/1-character/0001.jpg",
            "outfit": "references/2-outfit/0001.png",
        ]])
        #expect(try Data(contentsOf: folder.appendingPathComponent("references/2-outfit/0001.png"))
            == Data("suit.PNG".utf8))
    }

    @Test func pictureOrderFollowsTheShotNotTheOrderAssetsWereHanded() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let map = try fitting(in: root, suitFirst: true)
        let pairings = try PairedReferenceDataset.write([
            .init(
                references: map,
                pictures: ["suit": picture("suit.png", in: root), "customer": picture("man.jpg", in: root)],
                answer: picture("fitted.jpg", in: root), description: "The fitted customer."
            ),
        ], to: root.appendingPathComponent("dataset"))
        let first = try #require(map.groups.first { $0.tags == ["<Picture 1>"] })
        #expect(pairings[0].references.first?.role == first.role)
        #expect(pairings[0].references.first?.file.hasPrefix("references/1-\(first.role.rawValue)/") == true)
    }

    @Test func aMissingOrAmbiguousReferenceStopsTheWrite() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let map = try fitting(in: root)
        let answer = try picture("fitted.jpg", in: root)
        let man = try picture("man.jpg", in: root)
        #expect(throws: PairedReferenceDataset.Problem.missingPicture("Suit")) {
            try PairedReferenceDataset.write(
                [.init(references: map, pictures: ["customer": man], answer: answer, description: "Fitted.")],
                to: root.appendingPathComponent("a")
            )
        }
        // A reference with two views has two picture tags; one training picture cannot stand for both.
        let twoViews = try fitting(in: root, views: [.image, .image])
        #expect(throws: PairedReferenceDataset.Problem.notOneStill("Customer")) {
            try PairedReferenceDataset.write(
                [.init(
                    references: twoViews,
                    pictures: ["customer": man, "suit": man],
                    answer: answer,
                    description: "Fitted."
                )],
                to: root.appendingPathComponent("b")
            )
        }
    }

    @Test func aRefusedRewriteLeavesTheEarlierDatasetUntouched() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let map = try fitting(in: root)
        let answer = try picture("fitted.jpg", in: root)
        let man = try picture("man.jpg", in: root), suit = try picture("suit.jpg", in: root)
        let other = try picture("other-man.jpg", in: root)
        let folder = root.appendingPathComponent("dataset")
        func example(_ pictures: [String: URL]) -> PairedReferenceDataset.Example {
            .init(references: map, pictures: pictures, answer: answer, description: "Fitted.")
        }
        func contents() throws -> [String: Data] {
            let found = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
            var files: [String: Data] = [:]
            for case let file as URL in found where !file.hasDirectoryPath {
                let inside = file.resolvingSymlinksInPath().pathComponents
                    .dropFirst(folder.resolvingSymlinksInPath().pathComponents.count)
                files["/" + inside.joined(separator: "/")] = try Data(contentsOf: file)
            }
            return files
        }
        let both = ["customer": man, "suit": suit]
        try PairedReferenceDataset.write([example(both), example(both)], to: folder)
        let before = try contents()

        // A new customer picture arrives, but the second example has lost its suit.
        #expect(throws: PairedReferenceDataset.Problem.missingPicture("Suit")) {
            try PairedReferenceDataset.write(
                [example(["customer": other, "suit": suit]), example(["customer": other])], to: folder
            )
        }
        #expect(try contents() == before)
        // A shot with no references assigned is not a paired example, and it too changes nothing.
        let unreferenced = ShotReferenceMap(groups: [])
        #expect(throws: PairedReferenceDataset.Problem.noReferences) {
            try PairedReferenceDataset.write(
                [.init(references: unreferenced, pictures: [:], answer: answer, description: "Fitted.")], to: folder
            )
        }
        #expect(try contents() == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".dataset") })

        // A smaller, valid set for a new run cannot replace pictures needed to resume the first.
        let smaller = [example(["customer": other, "suit": suit])]
        #expect(throws: ShotsMediaError.self) {
            try PairedReferenceDataset.write(smaller, to: folder)
        }
        #expect(try contents() == before)
        let another = root.appendingPathComponent("another")
        try PairedReferenceDataset.write(smaller, to: another)
        #expect(try Data(contentsOf: another.appendingPathComponent("references/1-character/0001.jpg"))
            == Data(contentsOf: other))
        #expect(!FileManager.default.fileExists(atPath: another.appendingPathComponent("answers/0002.jpg").path))
    }

    @Test func foreignFolderAndUnsupportedInputsAreLeftAlone() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("unrelated")
        let old = folder.appendingPathComponent("answers")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let keep = try picture("keep.jpg", in: old)
        let map = try fitting(in: root)
        let person = try picture("person.jpg", in: root)
        let suit = try picture("suit.png", in: root)
        let answer = try picture("answer.WebP", in: root)
        var example = PairedReferenceDataset.Example(
            references: map, pictures: ["customer": person, "suit": suit],
            answer: answer, description: "Fitted."
        )
        #expect(throws: ShotsMediaError.self) { try PairedReferenceDataset.write([example], to: folder) }
        #expect(try Data(contentsOf: keep) == Data("keep.jpg".utf8))
        let output = root.appendingPathComponent("new")
        let directory = root.appendingPathComponent("directory.jpg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for invalid in try [picture("front.heic", in: root), picture("clip.mov", in: root), directory] {
            example.pictures["customer"] = invalid
            #expect(throws: ShotsMediaError.self) { try PairedReferenceDataset.write([example], to: output) }
            example.pictures["customer"] = person
            example.answer = invalid
            #expect(throws: ShotsMediaError.self) { try PairedReferenceDataset.write([example], to: output) }
            example.answer = answer
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }
}
