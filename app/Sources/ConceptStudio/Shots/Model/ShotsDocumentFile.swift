import ConceptCore
import Foundation
import PrevisCore

enum ShotsDocumentFile {
    struct Loaded {
        let document: ShotsDocument
        let readOnly: Bool
        let notice: String?
    }

    private struct Version: Decodable {
        let version: Int?
    }

    static func url(in project: URL) -> URL {
        project.appendingPathComponent(".conceptstudio", isDirectory: true)
            .appendingPathComponent("shots.json")
    }

    static func load(from url: URL, recoverUnreadable: Bool = true) throws -> Loaded {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Loaded(document: emptyDocument(), readOnly: false, notice: nil)
        }
        // File-access errors leave the original in place and reach the session's alert.
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        do {
            let version = try decoder.decode(Version.self, from: data).version ?? ShotsDocument.currentVersion
            if version > ShotsDocument.currentVersion {
                return Loaded(
                    document: emptyDocument(),
                    readOnly: true,
                    notice: "This project's Shots file needs a newer version of ConceptStudio. "
                        + "Update the app to edit it. The original file has been kept."
                )
            }
            return try Loaded(
                document: decoder.decode(ShotsDocument.self, from: data),
                readOnly: false,
                notice: nil
            )
        } catch {
            guard recoverUnreadable else { throw error }
            // The original stays where it is: the document opens read-only, so nothing is ever written over it.
            return Loaded(
                document: emptyDocument(),
                readOnly: true,
                notice: "The Shots file could not be read, so it is open read-only and has been left as it is."
            )
        }
    }

    static func save(_ document: ShotsDocument, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(encoder.encode(document), to: url)
    }

    private static func emptyDocument() -> ShotsDocument {
        ShotsDocument(version: ShotsDocument.currentVersion, scenes: [])
    }
}
