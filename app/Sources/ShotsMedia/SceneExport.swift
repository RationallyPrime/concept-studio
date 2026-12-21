import AVFoundation
import Foundation

public enum SceneExport {
    /// Keep staging and publication on the granted volume. A set of clips becomes visible in one rename.
    public static func write(
        _ cut: SceneCut,
        mode: SceneExportMode,
        codec: SceneCodec,
        gainDB: Double,
        allowGaps: Bool,
        to folder: URL
    ) async throws -> URL {
        try Task.checkCancellation()
        try validate(cut, mode: mode, allowGaps: allowGaps)
        let ext = switch mode {
        case .movie: codec.fileExtension
        case .clips: ""
        case .fcpxml: ""
        }
        let stem = fileName(cut.name) + (mode == .clips ? " clips" : mode == .fcpxml ? " edit list" : "")
        return try await publish(stem: stem, ext: ext, in: folder) { payload in
            switch mode {
            case .movie:
                try await SceneMovie.write(cut, codec: codec, gainDB: gainDB, to: payload)
            case .clips:
                try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
                let digits = max(2, String(cut.placements.count).count)
                for (index, placement) in cut.placements.enumerated() {
                    try Task.checkCancellation()
                    let ordinal = String(format: "%0*d", digits, index + 1)
                    let name = ordinal + " - " + fileName(placement.name)
                    let url = payload.appendingPathComponent(name).appendingPathExtension(codec.fileExtension)
                    let clip = SceneCut(
                        name: placement.name,
                        size: cut.size,
                        frameDuration: cut.frameDuration,
                        editFrameDuration: cut.editFrameDuration,
                        placements: [placement]
                    )
                    try await SceneMovie.write(clip, codec: codec, gainDB: gainDB, to: url)
                }
            case .fcpxml:
                try await writeEditList(cut, codec: codec, gainDB: gainDB, name: fileName(cut.name), to: payload)
            }
        }
    }

    /// A folder holding the XML and a `media` folder of fresh copies, one per distinct source. The copies go
    /// through the same writer as the clips, so no container metadata or project path reaches the editor.
    private static func writeEditList(
        _ cut: SceneCut, codec: SceneCodec, gainDB: Double, name: String, to folder: URL
    ) async throws {
        let media = folder.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        var seen: Set<URL> = []
        let firsts = cut.placements.filter { placement in
            guard let source = placement.source, placement.issue == nil else { return false }
            return seen.insert(source.url).inserted
        }
        var copies: [URL: SceneEditList.Copy] = [:]
        let digits = max(2, String(firsts.count).count)
        for (index, placement) in firsts.enumerated() {
            try Task.checkCancellation()
            guard let source = placement.source else { continue }
            let stem = String(format: "%0*d", digits, index + 1) + " - " + fileName(placement.name)
            let file = stem + "." + codec.fileExtension
            // The whole source span at the source's own size and cadence, so clip times only shift by its start.
            // It stays uncropped: one copy can serve placements framed differently, and the XML carries each crop.
            let whole = SceneCut.Placement(
                id: placement.id,
                name: placement.name,
                source: source,
                range: source.span,
                frameCount: placement.frameCount,
                inFrame: 0,
                outFrameExclusive: placement.frameCount
            )
            let copy = SceneCut(name: stem, size: source.size, frameDuration: source.frameDuration, placements: [whole])
            try await SceneMovie.write(copy, codec: codec, gainDB: 0, to: media.appendingPathComponent(file))
            let path = "media/" + (file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file)
            copies[source.url] = SceneEditList.Copy(name: stem, path: path, duration: copy.duration)
        }
        try SceneEditList.document(cut, gainDB: gainDB, copies: copies)
            .xmlData(options: .nodePrettyPrint)
            .write(to: folder.appendingPathComponent(name + ".fcpxml"))
    }

    static func publish(
        stem: String,
        ext: String,
        in folder: URL,
        write: (URL) async throws -> Void
    ) async throws -> URL {
        let files = FileManager.default
        let stage = folder.appendingPathComponent(".scene-export-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: stage) }
        let completed = stage.appendingPathComponent(ext.isEmpty ? "export" : "export." + ext)
        try await write(completed)
        var number = 1
        while true {
            try Task.checkCancellation()
            let base = number == 1 ? stem : "\(stem) (\(number))"
            let url = folder.appendingPathComponent(ext.isEmpty ? base : base + "." + ext)
            // moveItem checks existence separately from rename. Two simultaneous exports must both survive.
            let status = renamex_np(completed.path, url.path, UInt32(RENAME_EXCL))
            if status == 0 { return url }
            let code = errno
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            number += 1
        }
    }

    /// A new failure after the preview was loaded needs fresh disclosure, even for an edit list with gaps.
    public static func validate(_ cut: SceneCut, mode: SceneExportMode, allowGaps: Bool) throws {
        guard !cut.placements.isEmpty else { throw ShotsMediaError("Add a placement before exporting.") }
        let problems = cut.placements.enumerated().compactMap { index, placement -> String? in
            let context = "\(index + 1). \(placement.name)"
            if let url = placement.url, !FileManager.default.isReadableFile(atPath: url.path) {
                return "\(context) — restore \(url.lastPathComponent) or reload the edit."
            }
            if placement.url == nil || placement.issue != nil {
                if mode == .fcpxml, allowGaps { return nil }
                return "\(context) — \(placement.issue ?? "Missing output.")"
            }
            return nil
        }
        guard problems.isEmpty else { throw ShotsMediaError(problems.joined(separator: "\n")) }
    }

    private static func fileName(_ title: String) -> String {
        let separators = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        let name = title.components(separatedBy: separators).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        // Leave space for an ordinal, a collision suffix, and the extension on the destination filesystem.
        var bytes = 0
        let shortened = name.prefix { character in
            bytes += String(character).utf8.count
            return bytes <= 180
        }
        return shortened.isEmpty ? "Untitled" : String(shortened)
    }
}
