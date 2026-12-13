import Foundation

/// Writes a paired reference training set: each answer picture with the reference pictures the
/// model is shown for it. Roles, picture order and the reference wording come from the same
/// reference map a shot is rendered with, so training and inference describe a picture alike.
public enum PairedReferenceDataset {
    public struct Example: Sendable {
        /// The references as a shot using them resolves them.
        public var references: ShotReferenceMap
        /// One still per reference, keyed by the reference's slug.
        public var pictures: [String: URL]
        /// The photograph of the result: the picture the model learns to produce.
        public var answer: URL
        /// What the answer shows, written with the reference tags.
        public var description: String

        public init(references: ShotReferenceMap, pictures: [String: URL], answer: URL, description: String) {
            self.references = references
            self.pictures = pictures
            self.answer = answer
            self.description = description
        }
    }

    /// One answer with its references in picture order, for the filmmaker to check before training.
    public struct Pairing: Sendable, Equatable {
        public let target: String
        public let caption: String
        public let references: [ShownReference]
    }

    /// One reference picture as the model is shown it: its tag, role and file in the dataset.
    public struct ShownReference: Sendable, Equatable {
        public let tag: String
        public let role: ReferenceAssetRole
        public let name: String
        public let file: String
    }

    public enum Problem: Error, Equatable, Sendable {
        case empty
        case noReferences
        case tooManyReferences(Int)
        case notOneStill(String)
        case missingPicture(String)
        case repeatedRole(ReferenceAssetRole)
        case rolesDiffer(expected: [ReferenceAssetRole], found: [ReferenceAssetRole])
        case missingDescription
    }

    /// The trainer reads at most three ordered reference folders.
    public static let maxReferences = 3

    /// Writes the dataset whole or not at all: it is built beside `folder` and swapped in only when
    /// every example was accepted, so a refused rewrite leaves an earlier dataset exactly as it was
    /// and an accepted one leaves nothing of the earlier behind.
    @discardableResult
    public static func write(_ examples: [Example], to folder: URL) throws -> [Pairing] {
        guard !examples.isEmpty else { throw Problem.empty }
        let files = FileManager.default
        let staging = folder.deletingLastPathComponent()
            .appendingPathComponent(".\(folder.lastPathComponent)-\(UUID().uuidString)")
        defer { try? files.removeItem(at: staging) }
        let pairings = try build(examples, in: staging, files: files)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let parts = ["answers", "references", "pairs.json"]
        // Nothing live is touched unless the whole staged dataset is there to replace it.
        guard parts.allSatisfy({ files.fileExists(atPath: staging.appendingPathComponent($0).path) }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        for part in parts {
            let live = folder.appendingPathComponent(part)
            if files.fileExists(atPath: live.path) { try files.removeItem(at: live) }
            try files.moveItem(at: staging.appendingPathComponent(part), to: live)
        }
        return pairings
    }

    private static func build(_ examples: [Example], in folder: URL, files: FileManager) throws -> [Pairing] {
        var roles: [ReferenceAssetRole] = []
        var pairings: [Pairing] = []
        var rows: [[String: String]] = []
        for (index, example) in examples.enumerated() {
            let ordered = try pictureOrder(example.references)
            let found = ordered.map(\.role)
            if index == 0 { roles = found }
            guard found == roles else { throw Problem.rolesDiffer(expected: roles, found: found) }
            let text = example.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Problem.missingDescription }
            let stem = String(format: "%04d", index + 1)
            let target = "answers/\(stem).\(example.answer.pathExtension.lowercased())"
            var row = ["target": target]
            var shown: [ShownReference] = []
            for (position, group) in ordered.enumerated() {
                guard let picture = example.pictures[group.slug] else { throw Problem.missingPicture(group.name) }
                let file = "references/\(position + 1)-\(group.role.rawValue)/\(stem)."
                    + picture.pathExtension.lowercased()
                try copy(picture, to: folder.appendingPathComponent(file), files: files)
                row[group.role.rawValue] = file
                shown.append(.init(tag: group.tags[0], role: group.role, name: group.name, file: file))
            }
            let caption = (ShotPromptCompiler.sharedReferenceSections(for: example.references)
                + ["detailed_description: \(text)"]).joined(separator: "\n")
            let answer = folder.appendingPathComponent(target)
            try copy(example.answer, to: answer, files: files)
            try Data(caption.utf8).write(to: answer.deletingPathExtension().appendingPathExtension("txt"))
            rows.append(row)
            pairings.append(.init(target: target, caption: caption, references: shown))
        }
        let manifest: [String: Any] = ["version": 1, "roles": roles.map(\.rawValue), "pairs": rows]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("pairs.json"), options: .atomic)
        return pairings
    }

    /// Reference groups in the order the model numbers their pictures.
    private static func pictureOrder(_ map: ShotReferenceMap) throws -> [ShotReferenceMap.Group] {
        // A paired example is an answer against at least one reference; without one there is no pair.
        guard !map.groups.isEmpty else { throw Problem.noReferences }
        guard map.groups.count <= maxReferences else { throw Problem.tooManyReferences(map.groups.count) }
        var seen = Set<ReferenceAssetRole>()
        for group in map.groups {
            // A reference with several pictures has several tags; the trainer shows one picture each.
            guard group.tags.count == 1, group.mediaKinds == [.image] else { throw Problem.notOneStill(group.name) }
            guard seen.insert(group.role).inserted else { throw Problem.repeatedRole(group.role) }
        }
        return map.groups.sorted { $0.tags[0].localizedStandardCompare($1.tags[0]) == .orderedAscending }
    }

    private static func copy(_ source: URL, to destination: URL, files: FileManager) throws {
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
        try files.copyItem(at: source, to: destination)
    }
}
