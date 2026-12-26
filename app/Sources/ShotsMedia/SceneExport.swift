import AVFoundation
import Foundation

public enum SceneExport {
    /// Keep staging and publication on the granted volume. A set of clips becomes visible in one rename.
    /// `lines` adds an .srt file: beside a movie and beside each clip under the same name, or in the edit
    /// list's folder. Nothing is written where nobody speaks. `progress` follows the frames of one movie.
    public static func write(
        _ cut: SceneCut,
        mode: SceneExportMode,
        codec: SceneCodec,
        gainDB: Double,
        allowGaps: Bool,
        lines: [UUID: [SceneSubtitles.Line]] = [:],
        to folder: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        try validate(cut, mode: mode, allowGaps: allowGaps)
        let ext = switch mode {
        case .movie: codec.fileExtension
        case .clips: ""
        case .fcpxml: ""
        }
        let stem = fileName(cut.name) + (mode == .clips ? " clips" : mode == .fcpxml ? " edit list" : "")
        let subtitles = SceneSubtitles(cut, lines: lines)
        return try await publish(
            stem: stem, ext: ext, subtitles: mode == .movie ? subtitles : nil, in: folder
        ) { payload in
            switch mode {
            case .movie:
                let length = cut.duration.seconds
                try await SceneMovie.write(cut, codec: codec, gainDB: gainDB, to: payload) { time in
                    progress?(min(1, time.seconds / length))
                }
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
                    try SceneSubtitles(clip, lines: lines).write(beside: url)
                }
            case .fcpxml:
                let name = fileName(cut.name)
                try await writeEditList(cut, codec: codec, gainDB: gainDB, name: name, to: payload)
                try subtitles.write(beside: payload.appendingPathComponent(name + ".fcpxml"))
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

    /// Subtitles are found by name, so they take the same numbered name as the movie or the next one is tried.
    static func publish(
        stem: String,
        ext: String,
        subtitles: SceneSubtitles? = nil,
        in folder: URL,
        write: (URL) async throws -> Void
    ) async throws -> URL {
        let files = FileManager.default
        let stage = folder.appendingPathComponent(".scene-export-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: stage) }
        let completed = stage.appendingPathComponent(ext.isEmpty ? "export" : "export." + ext)
        try await write(completed)
        try subtitles?.write(beside: completed)
        let sidecar = SceneSubtitles.url(beside: completed)
        let hasSidecar = files.fileExists(atPath: sidecar.path)
        var number = 1
        while true {
            try Task.checkCancellation()
            let base = number == 1 ? stem : "\(stem) (\(number))"
            let url = folder.appendingPathComponent(ext.isEmpty ? base : base + "." + ext)
            let beside = SceneSubtitles.url(beside: url)
            if try !hasSidecar || moveIfFree(sidecar, to: beside) {
                if try moveIfFree(completed, to: url) { return url }
                if hasSidecar { try files.moveItem(at: beside, to: sidecar) }
            }
            number += 1
        }
    }

    /// moveItem checks existence separately from rename. Two simultaneous exports must both survive.
    private static func moveIfFree(_ source: URL, to destination: URL) throws -> Bool {
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return false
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
