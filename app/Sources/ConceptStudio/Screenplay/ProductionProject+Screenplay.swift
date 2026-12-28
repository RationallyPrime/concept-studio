import ConceptCore
import Foundation
import ShotsMedia

extension ProductionProject {
    private var screenplayRecordURL: URL {
        directory.appendingPathComponent(ProductionScreenplay.recordName)
    }

    /// The Fountain files in the film's Screenplay folder, by name.
    var screenplayFiles: [String] {
        let folder = directory.appendingPathComponent(ProductionScreenplay.folder, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".fountain") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { ProductionScreenplay.folder + "/" + $0 }
    }

    /// The film's script and its links, or nil when it has no script. Nothing is written.
    func screenplay() throws -> ProductionScreenplay? {
        let record = try screenplayLinks()
        let files = screenplayFiles
        let source: String
        if let saved = record.source {
            guard files.contains(saved) else {
                throw StudioError.message(
                    "\(saved) is missing from this film’s folder. Put it back, or choose another screenplay in Studio."
                )
            }
            source = saved
        } else {
            guard let first = files.first else { return nil }
            guard files.count == 1 else {
                throw StudioError.message(
                    "This film has \(files.count) screenplays. Open Screenplay in Studio and choose the one to use."
                )
            }
            source = first
        }
        guard let url = ReferenceAssetCatalog.safeRelativeURL(source, base: directory) else {
            throw StudioError.message("The screenplay has to be a file inside this film’s folder.")
        }
        try requireOnThisMac(url)
        return try ProductionScreenplay(source: source, script: Screenplay(data: Data(contentsOf: url)), record: record)
    }

    /// Reading a file that is still in iCloud would hold up the window until it has downloaded.
    private func requireOnThisMac(_ url: URL) throws {
        guard !LocalFile.isPlaceholder(url) else {
            throw StudioError.message("\(url.lastPathComponent) is still in iCloud. Download it in Finder first.")
        }
    }

    private func screenplayLinks() throws -> ScreenplayLinks {
        guard FileManager.default.fileExists(atPath: screenplayRecordURL.path) else { return ScreenplayLinks() }
        try requireOnThisMac(screenplayRecordURL)
        struct Version: Decodable { let version: Int }
        let data = try Data(contentsOf: screenplayRecordURL)
        let decoder = JSONDecoder()
        guard let version = try? decoder.decode(Version.self, from: data).version,
              version <= ScreenplayLinks.currentVersion else {
            throw StudioError.message("This film’s screenplay links need a newer ConceptStudio.")
        }
        return try decoder.decode(ScreenplayLinks.self, from: data)
    }

    /// Refused when the links or the script changed on disk since `original` was read.
    func saveScreenplay(_ updated: ProductionScreenplay, replacing original: ProductionScreenplay) throws {
        try requireWritable()
        guard let current = try screenplay(), current.record == original.record,
              current.script.revision == original.script.revision else {
            throw StudioError.message("The screenplay or its links changed on disk. Look at the passage again first.")
        }
        try writeScreenplayLinks(updated.record)
    }

    private func writeScreenplayLinks(_ record: ScreenplayLinks) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(encoder.encode(record), to: screenplayRecordURL)
    }

    /// Uses another script in the film's folder. Links confirmed in the old one stay, and wait for review.
    func useScreenplay(_ source: String) throws {
        try requireWritable()
        guard screenplayFiles.contains(source) else {
            throw StudioError.message("Choose a Fountain file in this film’s Screenplay folder.")
        }
        var record = try screenplayLinks()
        record.source = source
        try writeScreenplayLinks(record)
    }

    /// Copies a script into the film, byte for byte, and uses it. The original stays where it is.
    func addScreenplay(from url: URL) throws {
        try requireWritable()
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "fountain" else {
            throw StudioError.message("Choose a Fountain screenplay, a file that ends in .fountain.")
        }
        let folder = directory.appendingPathComponent(ProductionScreenplay.folder, isDirectory: true)
        let source = ProductionScreenplay.folder + "/" + url.lastPathComponent
        let data = try Data(contentsOf: url)
        _ = try Screenplay(data: data)
        let target = folder.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path) {
            guard try Data(contentsOf: target) == data else {
                throw StudioError.message(
                    "This film already has another \(url.lastPathComponent). Rename one of them and try again."
                )
            }
        } else {
            try AtomicFile.write(data, to: target)
        }
        try useScreenplay(source)
    }
}
