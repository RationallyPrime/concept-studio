import ConceptCore
import Foundation

enum ImportContent: Sendable {
    case image(Data)
    case video(URL)

    func write(to target: URL) throws {
        try Task.checkCancellation()
        switch self {
        case let .image(data):
            try AtomicFile.write(data, to: target)
        case let .video(source):
            guard Sources.isVideo(Sources.suffix(of: target.lastPathComponent)) else {
                throw StudioError.message("Import this clip as an MP4, MOV or M4V file.")
            }
            let temporary = target.deletingLastPathComponent().appendingPathComponent(".\(UUID()).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.copyItem(at: source, to: temporary)
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: temporary, to: target)
        }
    }
}

struct ImportFile {
    let source: URL
    var captionURL: URL?
    var recordURL: URL?

    var origin: String {
        "Folder · " + source.lastPathComponent
    }
}

extension StudioProject {
    mutating func importFiles(_ files: [URL], fromFolder: Bool = true) async throws {
        for file in try await Self.filesForImport(at: files, fromFolder: fromFolder) {
            let image = try await copyImport(file)
            try commitImport(image, origin: file.origin)
        }
    }

    mutating func keepTrainingPicture(_ result: GeneratedPicture) throws -> String {
        let target = try availableTarget(for: result.filename)
        try result.png.write(to: target, options: .withoutOverwriting)
        do {
            try result.receipt.write(beside: target)
            try commitImport(ProjectImage(url: target), origin: nil)
            return target.lastPathComponent
        } catch {
            Self.discardImport(at: target)
            throw error
        }
    }

    mutating func importData(_ data: Data, name: String, origin: String? = nil) throws -> String {
        let imported = try MediaEditor.normalizedImport(data, name: URL(fileURLWithPath: name).lastPathComponent)
        return try importMedia(.image(imported.data), name: imported.name, origin: origin)
    }

    mutating func importMedia(_ content: ImportContent, name: String, origin: String?) throws -> String {
        let target = try availableTarget(for: name)
        try content.write(to: target)
        try commitImport(ProjectImage(url: target), origin: origin)
        return target.lastPathComponent
    }

    func copyImport(_ file: ImportFile) async throws -> ProjectImage {
        try Task.checkCancellation()
        let name = file.source.lastPathComponent
        let isVideo = Sources.isVideo(Sources.suffix(of: name))
        let target: URL
        if isVideo {
            target = try availableTarget(for: name)
            try ImportContent.video(file.source).write(to: target)
        } else {
            let imported = try MediaEditor.normalizedImport(Data(contentsOf: file.source), name: name)
            target = try availableTarget(for: imported.name)
            try ImportContent.image(imported.data).write(to: target)
        }
        do {
            if !isVideo, let receipt = PictureReceipt.read(file.source) {
                try receipt.write(beside: target)
            }
            return try await importSidecars(file, target: target)
        } catch {
            Self.discardImport(at: target)
            throw error
        }
    }

    /// File copying can suspend. Commit its result against the project's current job and media state.
    mutating func commitImport(_ image: ProjectImage, origin: String?) throws {
        do {
            try Task.checkCancellation()
            var updatedJob = job
            try updatedJob.setMapping(job.mappingIncludingWholeTargets(nil), for: image.id)
            var updatedMedia = mediaState
            updatedMedia.origins[image.id] = origin
            try updatedJob.save(to: jobURL)
            do {
                try updatedMedia.save(in: directory)
            } catch {
                try job.save(to: jobURL)
                throw error
            }
            job = updatedJob
            mediaState = updatedMedia
            images.append(image)
        } catch {
            Self.discardImport(at: image.url)
            throw error
        }
    }

    private static let sidecarExtensions = ["txt", "json"]

    static func discardImport(at target: URL) {
        for file in mediaAndSidecars(at: target) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func mediaAndSidecars(at target: URL) -> [URL] {
        let stem = target.deletingPathExtension()
        return [target, PictureReceipt.sidecar(target)] + sidecarExtensions.map { stem.appendingPathExtension($0) }
    }

    static func droppedFiles(_ urls: [URL]) async throws -> (files: [ImportFile], ignoredCount: Int) {
        var seen: Set<URL> = []
        var folderFiles: [URL] = []
        var individualFiles: [URL] = []
        var ignoredCount = 0
        func firstOccurrence(_ url: URL) -> Bool {
            seen.insert(url.standardizedFileURL).inserted
        }
        for url in urls {
            guard url.isFileURL else {
                ignoredCount += 1
                continue
            }
            try Task.checkCancellation()
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isRegularFileKey])
            if values?.isDirectory == true, values?.isPackage != true {
                folderFiles += try MediaEditor.importableFiles(in: url).filter(firstOccurrence)
            } else if values?.isRegularFile == true, MediaEditor.isImportableMedia(url) {
                individualFiles.append(url)
            } else {
                ignoredCount += 1
            }
        }
        // A loose file also dropped inside a folder gets the folder's companion-discovery rules.
        let fromFolders = try await filesForImport(at: folderFiles, fromFolder: true)
        let individual = try await filesForImport(at: individualFiles.filter(firstOccurrence), fromFolder: false)
        return (fromFolders + individual, ignoredCount)
    }

    /// Resolve companions against the original files before normalization or collision renaming.
    /// Case-insensitive matches are safe only when exactly one media file owns that stem.
    static func filesForImport(at files: [URL], fromFolder: Bool) async throws -> [ImportFile] {
        let media = files.filter(MediaEditor.isImportableMedia)
        var result: [URL: ImportFile] = [:]
        let folders = Dictionary(grouping: media, by: { $0.deletingLastPathComponent().standardizedFileURL })
        for (folder, requested) in folders {
            let listing: [URL]
            do {
                listing = try FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: [.isRegularFileKey]
                )
            } catch where !fromFolder {
                continue
            }
            let children = listing
                .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            let requestedStems = Set(requested.map { stemKey($0.lastPathComponent) })
            let mediaByStem = Dictionary(grouping: children.filter(MediaEditor.isImportableMedia)) {
                stemKey($0.lastPathComponent)
            }
            let companions = children.filter {
                !isPictureReceiptFile($0)
                    && sidecarExtensions.contains($0.pathExtension.lowercased())
                    && requestedStems.contains(stemKey($0.lastPathComponent))
            }
            let companionsByStem = Dictionary(grouping: companions, by: { stemKey($0.lastPathComponent) })
            for key in companionsByStem.keys {
                let matchingMedia = mediaByStem[key] ?? []
                guard matchingMedia.count == 1 else {
                    let stem = Sources.stem(of: matchingMedia.first?.lastPathComponent ?? key)
                    throw StudioError.message(
                        "More than one image or clip named ‘\(stem)’ matches the same captions. "
                            + "Rename the files or separate them before importing."
                    )
                }
            }
            for source in requested {
                guard let matching = companionsByStem[stemKey(source.lastPathComponent)] else { continue }
                func one(_ suffix: String) throws -> URL? {
                    let candidates = matching.filter { $0.pathExtension.caseInsensitiveCompare(suffix) == .orderedSame }
                    guard candidates.count <= 1 else {
                        throw StudioError.message(
                            "More than one .\(suffix) sidecar matches ‘\(source.lastPathComponent)’. "
                                + "Keep one companion file and import again."
                        )
                    }
                    return candidates.first
                }
                result[source.standardizedFileURL] = try ImportFile(
                    source: source, captionURL: one("txt"), recordURL: one("json")
                )
            }
        }
        return media.map { result[$0.standardizedFileURL] ?? ImportFile(source: $0) }
    }

    private static func pictureReceiptMediaName(for fileName: String) -> String? {
        guard fileName.lowercased().hasSuffix(".ai.json") else { return nil }
        let mediaName = String(fileName.dropLast(".ai.json".count))
        let suffix = Sources.suffix(of: mediaName).lowercased()
        guard Sources.imageSuffixes.contains(suffix) || MediaEditor.convertibleImageSuffixes.contains(suffix) else {
            return nil
        }
        return mediaName
    }

    private static func isPictureReceiptFile(_ url: URL) -> Bool {
        guard pictureReceiptMediaName(for: url.lastPathComponent) != nil,
              let props = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              props.isRegularFile == true, props.isSymbolicLink != true,
              let data = try? Data(contentsOf: url) else { return false }
        return (try? JSONDecoder().decode(PictureReceipt.self, from: data)) != nil
    }

    private static func reservedStemKeys(for fileName: String) -> [String] {
        let primary = stemKey(fileName)
        if let mediaName = pictureReceiptMediaName(for: fileName) {
            return [primary, stemKey(mediaName)]
        }
        return [primary]
    }

    private static func stemKey(_ name: String) -> String {
        Sources.stem(of: name).folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private func importSidecars(_ file: ImportFile, target: URL) async throws -> ProjectImage {
        let sampleID = target.lastPathComponent
        let caption = try file.captionURL.map { try String(contentsOf: $0, encoding: .utf8) }
        var record: ResponseRecord?
        if let url = file.recordURL {
            do {
                record = try ResponseRecord(json: JSONValue(parsing: Data(contentsOf: url)), sampleID: sampleID)
            } catch {
                throw StudioError.message(
                    "The response record ‘\(url.lastPathComponent)’ could not be read. "
                        + "Check that it is a valid Concept Captioner JSON record and import again."
                )
            }
        }
        let text = caption ?? record?.caption?.caption
        guard var record = record ?? text.map({ _ in
            ResponseRecord(
                sampleID: sampleID, status: .written, skill: skillName, profile: job.profile,
                captioner: ModelNames(requested: ProjectImage.importedCaptioner), critic: nil
            )
        }) else { return ProjectImage(url: target) }
        record.sampleID = sampleID
        if let text {
            record.caption = Caption(caption: text, usable: record.caption?.usable ?? true, note: record.caption?.note)
        }
        try await SidecarSink(directory: imagesDirectory).write(sampleID, caption: text, record: record)
        return ProjectImage(
            url: target, caption: text ?? "", status: record.status, isFinal: record.isHumanFinal,
            isImported: ProjectImage.isImported(record, caption: text ?? "")
        )
    }

    /// Finder can add files after the project opens. Reserve their stems along with the tracked media.
    private func availableTarget(for fileName: String) throws -> URL {
        let file = URL(fileURLWithPath: fileName)
        let stem = file.deletingPathExtension().lastPathComponent
        let suffix = Sources.suffix(of: file.lastPathComponent)
        let manager = FileManager.default
        var taken = Set((images + excludedImages).flatMap {
            [Self.stemKey($0.id), Self.stemKey(PictureReceipt.sidecar($0.url).lastPathComponent)]
        })
        for directory in [imagesDirectory, excludedDirectory] where manager.fileExists(atPath: directory.path) {
            let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            for entry in files {
                let name = entry.lastPathComponent
                let media = Sources.mediaSuffixes.contains(Sources.suffix(of: name).lowercased())
                let sidecar = directory == imagesDirectory && Self.sidecarExtensions
                    .contains(entry.pathExtension.lowercased())
                let receiptSidecar = Self.pictureReceiptMediaName(for: name) != nil
                if sidecar || receiptSidecar {
                    taken.formUnion(Self.reservedStemKeys(for: name))
                } else if media, (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false {
                    taken.insert(Self.stemKey(name))
                    taken.insert(Self.stemKey(PictureReceipt.sidecar(entry).lastPathComponent))
                }
            }
        }
        var target = imagesDirectory.appendingPathComponent(file.lastPathComponent)
        var counter = 1
        while taken.contains(Self.stemKey(target.lastPathComponent))
            || taken.contains(Self.stemKey(PictureReceipt.sidecar(target).lastPathComponent))
            || manager.fileExists(atPath: target.path)
            || manager.fileExists(atPath: PictureReceipt.sidecar(target).path) {
            counter += 1
            target = imagesDirectory.appendingPathComponent("\(stem)-\(counter)\(suffix)")
        }
        return target
    }
}
