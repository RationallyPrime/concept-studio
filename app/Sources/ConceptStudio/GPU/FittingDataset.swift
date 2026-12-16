import ConceptCore
import Foundation
import ImageIO
import ShotsMedia

/// One requested result, distinct from both photographs shown to the model.
struct FittingExample: Identifiable, Sendable {
    struct Picture: Sendable {
        let url: URL
        var asset: ProductionAsset?
    }

    let id = UUID()
    var person: Picture?
    var reference: Picture?
    var target: URL?
    var detail = ""

    static func instruction(triggers: [String], wearer: String?, outfit: [String]) -> String {
        triggers.joined(separator: " ") + " " + ShotPromptCompiler.outfitReference(tags: outfit, wearer: wearer)
    }

    func example(triggers: [String], role: ReferenceAssetRole = .outfit) throws -> PairedReferenceDataset.Example {
        guard role == .item || role == .outfit, let person, let reference, let target else {
            throw StudioError.message("Choose a person, an outfit or prop, and a separate photograph of the result.")
        }
        guard !triggers.isEmpty else {
            throw StudioError.message("Set the concept’s trigger in Concepts first.")
        }
        var numbering = ReferenceGroupNumbering()
        func group(_ picture: Picture, _ role: ReferenceAssetRole) throws -> ShotReferenceMap.Group {
            let asset = picture.asset
            guard asset == nil || asset?.role == role else {
                throw StudioError.message("Choose a \(role.displayName) picture for this slot.")
            }
            let number = numbering.next(role: role, entries: [.image])
            return .init(
                slug: asset?.slug ?? role.rawValue, name: asset?.name ?? role.displayName,
                role: role, roleID: number.roleID, subjectID: number.subjectID,
                subjectTag: number.subjectID.map { "<Subject \($0)>" }, roleAlias: role.aliasTag(roleID: number.roleID),
                tags: number.tags, mediaKinds: [.image], description: asset?.description ?? ""
            )
        }
        let character = try group(person, .character)
        let second = try group(reference, role)
        guard character.slug != second.slug else {
            throw StudioError.message("Pick two distinct assets for the person and the second reference.")
        }
        let action = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let text: String
        if role == .item {
            let subjects = [character, second].compactMap(\.subjectTag)
            guard Set(ShotPromptCompiler.nativeTags(in: action)) == Set(subjects),
                  ShotPromptCompiler.aliasTags(in: action).isEmpty,
                  !action.contains(where: \.isNewline) else {
                throw StudioError
                    .message("Describe the action in one line using " + subjects.joined(separator: " and ") + ".")
            }
            text = triggers.joined(separator: " ") + ". " + action
        } else {
            let sentence = Self.instruction(triggers: triggers, wearer: character.subjectTag, outfit: second.tags)
            text = [sentence, action].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return .init(
            references: .init(groups: [character, second], pictureCount: 2, allowRawPromptRequired: true),
            pictures: [character.slug: person.url, second.slug: reference.url], answer: target, description: text
        )
    }
}

/// Local-only provenance written beside `.conceptstudio/fittings/<digest>/` so blind exams can guard
/// seen identities and outfits beyond image hashes without altering `FittingDataset.digest` or uploads.
struct FittingTrainingProvenance: Codable, Equatable, Sendable {
    let digest: String
    let role: ReferenceAssetRole
    let people: [String]
    let things: [String]
    let assetIDs: [UUID]
}

/// The same numbered files the trainer reads. A set is immutable, so Resume can still use an older set.
struct FittingDataset: Sendable {
    struct Row: Sendable {
        let person: URL
        let role: ReferenceAssetRole
        let reference: URL
        let target: URL
        let caption: String

        func matches(_ triggers: [String]) -> Bool {
            guard let line = ShotPromptCompiler.referenceSections(in: caption)
                .first(where: { $0.key == "detailed_description" })?.text else { return false }
            if role == .item { return line.hasPrefix(triggers.joined(separator: " ") + ". ") }
            let tags = ShotPromptCompiler.nativeTags(in: line)
            guard tags.count >= 2 else { return false }
            // Include the first complete sentence, so removing a trailing trigger cannot pass as a prefix.
            return line.hasPrefix(FittingExample.instruction(triggers: triggers, wearer: tags[0], outfit: [tags[1]]))
        }
    }

    private struct Manifest: Decodable {
        let version: Int
        let roles: [String]
        let pairs: [[String: String]]
    }

    static let partition = "ref2va_pruned"
    let rows: [Row]
    private let files: [LocalTrainingDataset.File]
    var digest: String {
        LocalTrainingDataset.inputDigest(files)
    }

    private static func location(in project: URL, name: String) throws -> URL {
        guard let url = ReferenceAssetCatalog.safeRelativeURL(".conceptstudio/fittings/\(name)", base: project)
        else { throw StudioError.message("Restore the paired pictures in this project.") }
        return url
    }

    private static func provenanceLocation(in project: URL, digest: String) -> URL? {
        guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else { return nil }
        return ReferenceAssetCatalog.safeRelativeURL(".conceptstudio/fitting-provenance/\(digest).json", base: project)
    }

    static func provenance(in project: URL, digest: String) -> FittingTrainingProvenance? {
        guard let url = provenanceLocation(in: project, digest: digest),
              let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(FittingTrainingProvenance.self, from: data),
              record.digest == digest else { return nil }
        return record
    }

    static func save(
        _ examples: [FittingExample], in project: URL, triggers: [String], role: ReferenceAssetRole = .outfit
    ) throws -> Self {
        let temporary = try location(in: project, name: UUID().uuidString)
        let manager = FileManager.default
        let inputs = try examples.map { try $0.example(triggers: triggers, role: role) }
        try PairedReferenceDataset.write(inputs, to: temporary)
        defer { try? manager.removeItem(at: temporary) }
        let result = try Self(reading: temporary)
        let destination = try location(in: project, name: result.digest)
        if !manager.fileExists(atPath: destination.path) { try manager.moveItem(at: temporary, to: destination) }
        if let provURL = provenanceLocation(in: project, digest: result.digest) {
            let people = Self.identityTokens(from: examples.compactMap(\.person))
            let things = Self.identityTokens(from: examples.compactMap(\.reference))
            let assetIDs = Array(Set(examples.flatMap { [$0.person?.asset?.assetID, $0.reference?.asset?.assetID] }
                    .compactMap(\.self))).sorted { $0.uuidString < $1.uuidString }
            let record = FittingTrainingProvenance(
                digest: result.digest, role: role, people: people, things: things, assetIDs: assetIDs
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? AtomicFile.write(encoder.encode(record), to: provURL)
        }
        return try load(in: project, digest: result.digest)
    }

    private static func identityTokens(from pictures: [FittingExample.Picture]) -> [String] {
        var seen: Set<String> = []
        var tokens: [String] = []
        for picture in pictures {
            let candidates = [
                picture.asset?.name,
                picture.asset?.slug,
                picture.url.deletingPathExtension().lastPathComponent,
            ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            for token in candidates where seen.insert(token.lowercased()).inserted {
                tokens.append(token)
            }
        }
        return tokens
    }

    static func load(in project: URL, digest: String) throws -> Self {
        guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else {
            throw StudioError.message("Choose a saved paired set in this project.")
        }
        let set = try Self(reading: location(in: project, name: digest))
        guard set.digest == digest else {
            throw StudioError.message("The paired pictures or captions changed. Review and save a new set.")
        }
        return set
    }

    private init(reading folder: URL) throws {
        var inputs: [LocalTrainingDataset.File] = []
        var bytes: Int64 = 0
        func input(_ path: String) throws -> LocalTrainingDataset.File {
            guard !path.contains("~"), let url = ReferenceAssetCatalog.safeRelativeURL(path, base: folder),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw StudioError.message("Restore the missing or unsafe paired file \(path).")
            }
            bytes += Int64(size)
            guard size <= LocalTrainingDataset.maximumFileBytes,
                  bytes <= LocalTrainingDataset.maximumDatasetBytes else {
                throw StudioError.message("A paired upload allows 2 GiB per file and 20 GiB in total.")
            }
            // The upload API is flat. Only the writer's generated basenames cross it.
            let file = try LocalTrainingDataset.File(
                name: path.replacingOccurrences(of: "/", with: "~"), url: url,
                size: Int64(size), sha256: RunArtifacts.sha256(of: url)
            )
            inputs.append(file)
            return file
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: input("pairs.json").url))
        guard manifest.version == 1, !manifest.pairs.isEmpty, manifest.roles.count == 2,
              manifest.roles.first == ReferenceAssetRole.character.rawValue,
              let role = ReferenceAssetRole(rawValue: manifest.roles[1]), role == .outfit || role == .item else {
            throw StudioError.message("Expected a person, an outfit or item, and a separate result.")
        }
        var seen: [String: String] = [:]
        var reviewed: [Row] = []
        for pair in manifest.pairs {
            func picture(_ role: String) throws -> URL {
                guard let path = pair[role] else { throw StudioError.message("Restore the \(role) picture.") }
                let file = try input(path)
                guard let image = CGImageSourceCreateWithURL(file.url as CFURL, nil),
                      CGImageSourceGetCount(image) == 1 else {
                    throw StudioError.message("Choose a single PNG, JPEG or WebP photograph for each slot.")
                }
                if let earlier = seen[file.sha256], earlier != role || role == "target" {
                    throw StudioError.message("The \(role) and \(earlier) photos must be different. "
                        + "Each result must be unique and cannot appear among the references.")
                }
                seen[file.sha256] = role
                return file.url
            }
            let person = try picture("character"), reference = try picture(role.rawValue),
                answer = try picture("target")
            let path = "answers/" + answer.deletingPathExtension().lastPathComponent + ".txt"
            let caption = try String(contentsOf: input(path).url, encoding: .utf8)
            reviewed.append(Row(person: person, role: role, reference: reference, target: answer, caption: caption))
        }
        files = inputs
        rows = reviewed
    }

    func capture() throws -> LocalTrainingDataset {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("studio-upload-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let copies = try files.map { file in
                try Task.checkCancellation()
                let url = folder.appendingPathComponent(file.name)
                try FileManager.default.copyItem(at: file.url, to: url)
                guard try RunArtifacts.sha256(of: url) == file.sha256 else {
                    throw StudioError.message("The paired set changed during capture. Review the pictures again.")
                }
                return LocalTrainingDataset.File(name: file.name, url: url, size: file.size, sha256: file.sha256)
            }
            return LocalTrainingDataset(
                folder: folder, files: copies, digest: digest, containsVideo: false, itemCount: rows.count
            )
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

extension TrainingRun {
    var isFitting: Bool {
        isH3 && params["extra"]?.objectValue?["model"]?.objectValue?["model_kwargs"]?
            .objectValue?["partition"]?.stringValue == FittingDataset.partition
    }
}

extension GPUWorkspace {
    /// Reopening a fitting can load its selection before H3's ordinary defaults are applied.
    func applyFittingSettings() {
        guard fittingDigest != nil, isH3Training else { return }
        batchSize = 1
        trainingAugmentation = .none
        regularizationOn = false
        repaOn = false
    }

    var fittingTrainingIssue: String? {
        guard fittingDigest != nil else { return nil }
        guard !demoMode, projectFolder != nil, isH3Training else {
            return "Select MiniMax H3 in a training project to use the paired set."
        }
        guard batchSize == 1, !usesRegularization, !usesRepa, effectiveAugmentation == .none,
              nativeRecipe == nil, initialCheckpoint == nil else {
            return "Paired examples require batch size 1 with no augmentation, regularization, REPA or starting recipe."
        }
        return nil
    }

    func chooseFitting(_ set: FittingDataset) throws {
        guard !isBusy, !isTraining, isH3Training, !demoMode, projectFolder != nil,
              nativeRecipe == nil, initialCheckpoint == nil else {
            throw StudioError.message("Choose the standard H3 recipe and finish any active training first.")
        }
        repeatSourceRunID = ""
        fittingDigest = set.digest
        if !saveProjectRecord() { throw StudioError.message(message) }
    }

    func captureFitting(_ digest: String, triggers: [String]? = nil) async throws -> LocalTrainingDataset {
        guard let projectFolder else { throw StudioError.message("Open the training project with this paired set.") }
        return try await Task.detached {
            let set = try FittingDataset.load(in: projectFolder, digest: digest)
            if let triggers, !set.rows.allSatisfy({ $0.matches(triggers) }) {
                throw StudioError.message("The triggers changed. Review and save the paired set again.")
            }
            return try set.capture()
        }.value
    }

    func checkFittingInputs(_ local: LocalTrainingDataset?) throws {
        if let issue = fittingTrainingIssue { throw StudioError.message(issue) }
        let paired = local?.files.contains { $0.name == "pairs.json" } == true
        guard (fittingDigest != nil) == paired, !paired || local?.digest == fittingDigest else {
            throw StudioError.message("The paired training selection changed. Review the paired set before starting.")
        }
    }
}
