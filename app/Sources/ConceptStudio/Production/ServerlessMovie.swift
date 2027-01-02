import ConceptCore
import CryptoKit
import Foundation

/// Movie pages are consumed on read. Reopen the original pages after a disconnect, and never
/// keep a whole ProRes movie in memory as JSON, decoded chunks and assembled bytes at once.
struct ServerlessMovie {
    let folder: URL
    private var nextPage: Int
    private(set) var collecting = false
    private(set) var stage: String?
    private(set) var uploaded: JSONObject?

    init(output: URL) throws {
        folder = output.appendingPathComponent(".stream")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let indexes = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }.compactMap { Int($0.dropLast(5)) }
        nextPage = (indexes.max() ?? -1) + 1
    }

    var drained: Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("complete").path)
    }

    func finish() throws {
        try AtomicFile.write(Data(), to: folder.appendingPathComponent("complete"))
    }

    mutating func save(_ items: [JSONValue]) throws {
        guard !items.isEmpty else { return }
        let page = folder.appendingPathComponent(String(format: "%09d.json", nextPage))
        try AtomicFile.write(JSONValue.array(items).pythonDumpsData(), to: page)
        nextPage += 1
        for item in items {
            if let receipt = item.objectValue?["uploaded"]?.objectValue { uploaded = receipt }
            if item.objectValue?["chunk"] != nil { collecting = true }
            if let phase = item.objectValue?["phase"]?.stringValue { stage = phase }
        }
    }

    func read(_ page: String) throws -> [JSONValue] {
        let url = folder.appendingPathComponent(page)
        guard let items = try JSONValue(parsing: Data(contentsOf: url)).arrayValue else {
            throw StudioError.message("A saved RunPod page could not be read.")
        }
        return items
    }

    static let latentName = "source.h3latent"
    typealias Parts = [Int: (page: String, offset: Int)]
    /// H3 and LTX workers send these wall durations after the manifest. They are not billed intervals.
    struct Timing: Codable, Equatable {
        let stage: Double
        let render: Double
        let stream: Double

        init?(_ stats: JSONObject) {
            guard let stage = stats["stage_s"]?.doubleValue, let render = stats["render_s"]?.doubleValue,
                  let stream = stats["stream_s"]?.doubleValue,
                  [stage, render, stream].allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
            self.stage = stage
            self.render = render
            self.stream = stream
        }
    }

    private struct Contents {
        let movie: RunFile
        let latent: RunFile?
        let parts: [String: Parts]
        let warning: String?
        let timing: Timing?
    }

    /// Every part the manifest lists has arrived.
    func isWhole(for ext: String, retainLatent: Bool) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            (try? index(for: ext, retainLatent: retainLatent)) != nil
        }.value
    }

    /// Jobs that sent this take again, oldest first. Each adds to its cost, and Stop has to reach the last one.
    var resends: [String] {
        let saved = try? String(contentsOf: folder.appendingPathComponent("resends"), encoding: .utf8)
        return saved?.split(separator: "\n").map(String.init) ?? []
    }

    /// Forget an incomplete delivery. `job` is sending the take again.
    mutating func restart(from job: String) throws {
        let jobs = resends + [job]
        for page in try FileManager.default.contentsOfDirectory(atPath: folder.path) where page.hasSuffix(".json") {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(page))
        }
        nextPage = 0
        try AtomicFile.write(
            Data(jobs.joined(separator: "\n").utf8), to: folder.appendingPathComponent("resends")
        )
    }

    /// A crash can leave all chunks and their final manifest on disk before the empty
    /// terminal poll. Check those pages before requiring a live endpoint.
    func recoverManifest(for ext: String, retainLatent: Bool = false) async throws {
        guard nextPage > 0, !drained else { return }
        // A partial or damaged index still needs the provider's terminal state.
        if await isWhole(for: ext, retainLatent: retainLatent) { try finish() }
    }

    struct FileIndex {
        let files: [RunFile]
        let parts: [String: Parts]
        let manifest: JSONObject
        let timing: Timing?
    }

    func indexedFiles(allowing accepts: (String) -> Bool) throws -> FileIndex? {
        let pages = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }.sorted()
        var parts: [String: Parts] = [:]
        var counts: [String: Int] = [:]
        var files: [RunFile]?
        var metadata: JSONObject?
        var timing: Timing?
        for page in pages {
            try Task.checkCancellation()
            for (offset, item) in try read(page).enumerated() {
                guard let object = item.objectValue else { continue }
                timing = timing ?? object["stats"]?.objectValue.flatMap(Timing.init)
                if let manifest = object["files"] {
                    guard files == nil, let listed = manifest.arrayValue
                    else { throw StudioError.message("The worker did not list the requested take files.") }
                    metadata = object
                    files = try listed.map { entry in
                        guard let row = entry.objectValue, let path = row["path"]?.stringValue,
                              !path.contains("/"), !path.contains("\\"), accepts(path),
                              let size = row["size"]?.intValue, size > 0,
                              let digest = row["sha256"]?.stringValue, row["encoding"] == nil else {
                            throw StudioError.message("The worker returned an invalid file manifest.")
                        }
                        return RunFile(path: path, size: size, sha256: digest.lowercased())
                    }
                }
                // Worker progress and timing records have no file fields.
                guard object["chunk"] != nil || object["path"] != nil || object["chunks"] != nil ||
                    object["data"] != nil else { continue }
                guard files == nil, let path = object["path"]?.stringValue,
                      accepts(path),
                      let total = object["chunks"]?.intValue, total > 0, counts[path] ?? total == total,
                      let chunk = object["chunk"]?.intValue, (0 ..< total).contains(chunk),
                      object["encoding"] == nil, parts[path]?[chunk] == nil else {
                    throw StudioError.message("The worker returned inconsistent movie parts.")
                }
                counts[path] = total
                parts[path, default: [:]][chunk] = (page, offset)
            }
        }
        guard let files, let metadata, parts.count == files.count, Set(files.map(\.path)).count == files.count,
              files.allSatisfy({ counts[$0.path] != nil && counts[$0.path] == parts[$0.path]?.count }) else {
            return nil
        }
        return FileIndex(files: files, parts: parts, manifest: metadata, timing: timing)
    }

    private func index(for ext: String, retainLatent: Bool) throws -> Contents? {
        let contents = try indexedFiles { $0.hasSuffix("." + ext) || (retainLatent && $0 == Self.latentName) }
        guard let contents, contents.files.count == (retainLatent ? 2 : 1),
              let movie = contents.files.first(where: { $0.path.hasSuffix("." + ext) }) else { return nil }
        let latent = contents.files.first { $0.path == Self.latentName }
        guard !retainLatent || (ext == "mp4" && latent != nil) else { return nil }
        return Contents(
            movie: movie,
            latent: latent,
            parts: contents.parts,
            warning: contents.manifest["warning"]?.stringValue,
            timing: contents.timing
        )
    }

    /// Build each file in chunk order even when pages arrive out of order or share a chunk number.
    func assemble(to temporary: URL) throws -> RunFile {
        try assemble(to: temporary, latent: nil).movie
    }

    private func assemble(to temporary: URL, latent: URL?) throws -> Contents {
        guard let contents = try index(for: temporary.pathExtension, retainLatent: latent != nil) else {
            throw StudioError.message("The completed movie is missing data. No second job was submitted.")
        }
        try write(contents.movie, parts: contents.parts, to: temporary)
        if let file = contents.latent, let latent { try write(file, parts: contents.parts, to: latent) }
        return contents
    }

    func write(_ file: RunFile, parts: [String: Parts], to temporary: URL) throws {
        try Data().write(to: temporary, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        var checksum = SHA256()
        var pageName = ""
        var pageItems: [JSONValue] = []
        var bytes = 0
        let chunks = parts[file.path] ?? [:]
        for index in 0 ..< chunks.count {
            try Task.checkCancellation()
            guard let part = chunks[index] else { throw StudioError.message("Missing movie part \(index).") }
            if pageName != part.page {
                pageItems = try read(part.page)
                pageName = part.page
            }
            guard pageItems.indices.contains(part.offset), let item = pageItems[part.offset].objectValue,
                  item["path"]?.stringValue == file.path, item["chunk"]?.intValue == index,
                  item["chunks"]?.intValue == chunks.count,
                  let value = item["data"]?.stringValue,
                  let data = Data(base64Encoded: value), !data.isEmpty, data.count <= 512 * 1024 else {
                throw StudioError.message("The take arrived with a damaged part of \(file.path).")
            }
            try handle.write(contentsOf: data)
            checksum.update(data: data)
            bytes += data.count
        }
        let digest = checksum.finalize().map { String(format: "%02x", $0) }.joined()
        guard file.size == bytes, file.sha256 == digest else {
            throw StudioError.message("\(file.path) failed its size or SHA-256 check. No second job was submitted.")
        }
    }

    func collect(
        _ take: TakeRecord,
        in project: ProductionProject,
        output: URL
    ) async throws -> (outputs: [TakeOutput], warning: String?, timing: Timing?) {
        let stage = output.appendingPathComponent("." + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stage) }
        let movie = stage.appendingPathComponent("take." + take.serverlessFileExtension)
        let latent = take.execution.retainLatent == true ? stage.appendingPathComponent(Self.latentName) : nil
        let files = try await Task.detached(priority: .userInitiated) {
            try assemble(to: movie, latent: latent)
        }.value
        let media = try await TakeMedia.measure(movie)
        guard take.accepts(media) else {
            guard take.request.renderModel == .ltx25 else {
                throw StudioError.message("The returned movie has the wrong timing.")
            }
            // Verified bytes can be useful even when the movie cannot be put on the edit clock.
            let saved = output.appendingPathComponent("unmatched-\(files.movie.sha256).mp4")
            if !FileManager.default.fileExists(atPath: saved.path) {
                try FileManager.default.moveItem(at: movie, to: saved)
            }
            let path = try ComputeJobRequest.relative(saved, within: project.directory)
            throw StudioError.message("The LTX picture or sound did not match. Saved for inspection at \(path).")
        }
        // Verify both files and any interrupted delivery before publishing either one.
        var items = [(files.movie, movie)]
        if let file = files.latent, let latent { items.append((file, latent)) }
        var pending: [(URL, URL)] = []
        let outputs = try items.map { file, source in
            let url = output.appendingPathComponent(source.lastPathComponent)
            if FileManager.default.fileExists(atPath: url.path) {
                guard try RunArtifacts.sha256(of: url) == file.sha256 else {
                    throw StudioError.message("A different file already exists at \(url.lastPathComponent).")
                }
            } else {
                pending.append((source, url))
            }
            return try TakeOutput(
                server: .init(filename: file.path, subfolder: "", type: "output"),
                role: source == movie ? .playable : .latent,
                relativePath: ComputeJobRequest.relative(url, within: project.directory), format: url.pathExtension,
                byteCount: file.size, digest: file.sha256, downloadedAt: Date(), media: source == movie ? media : nil
            )
        }
        for (source, url) in pending.reversed() {
            try FileManager.default.moveItem(at: source, to: url)
        }
        return (outputs, files.warning, files.timing)
    }

    /// Durable multi-PNG collection for H3 Image stills. Every PNG is assembled, SHA-256 checked,
    /// and dimension-verified before any file enters the project gallery.
    func recoverStillManifest(prefix: String, count: Int) async throws {
        guard nextPage > 0, !drained else { return }
        let found = await Task.detached(priority: .userInitiated) {
            (try? stillIndex(prefix: prefix, count: count)) != nil
        }.value
        if found { try finish() }
    }

    private func stillIndex(
        prefix: String, count: Int
    ) throws -> (files: [RunFile], parts: [String: Parts], timing: Timing?)? {
        let pages = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }.sorted()
        var parts: [String: Parts] = [:]
        var counts: [String: Int] = [:]
        var files: [RunFile]?
        var timing: Timing?
        for page in pages {
            try Task.checkCancellation()
            for (offset, item) in try read(page).enumerated() {
                guard let object = item.objectValue else { continue }
                timing = timing ?? object["stats"]?.objectValue.flatMap(Timing.init)
                if let manifest = object["files"] {
                    guard files == nil, let listed = manifest.arrayValue, listed.count == count else {
                        throw StudioError.message("The worker did not return the requested H3 Image batch.")
                    }
                    let parsed = try listed.map { entry -> RunFile in
                        guard let row = entry.objectValue, let path = row["path"]?.stringValue,
                              !path.contains("/"), !path.contains("\\"),
                              path.hasPrefix(prefix + "_"), path.hasSuffix(".png"),
                              let size = row["size"]?.intValue, size > 0,
                              let digest = row["sha256"]?.stringValue, digest.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil,
                              row["encoding"] == nil else {
                            throw StudioError.message("The worker returned an invalid H3 Image file manifest.")
                        }
                        return RunFile(path: path, size: size, sha256: digest.lowercased())
                    }
                    guard Set(parsed.map(\.path)).count == count else {
                        throw StudioError.message("The worker returned duplicate H3 Image filenames.")
                    }
                    files = parsed
                }
                guard object["chunk"] != nil || object["path"] != nil || object["chunks"] != nil
                    || object["data"] != nil else { continue }
                guard files == nil, let path = object["path"]?.stringValue,
                      path.hasPrefix(prefix + "_"), path.hasSuffix(".png"),
                      let total = object["chunks"]?.intValue, total > 0, counts[path] ?? total == total,
                      let chunk = object["chunk"]?.intValue, (0 ..< total).contains(chunk),
                      object["encoding"] == nil, parts[path]?[chunk] == nil else {
                    throw StudioError.message("The worker returned inconsistent H3 Image parts.")
                }
                counts[path] = total
                parts[path, default: [:]][chunk] = (page, offset)
            }
        }
        guard let files, parts.count == files.count,
              files.allSatisfy({ counts[$0.path] != nil && counts[$0.path] == parts[$0.path]?.count }) else {
            return nil
        }
        return (files, parts, timing)
    }

    func collectStills(
        _ batch: StillBatch, in project: ProductionProject
    ) async throws -> (pictures: [StillBatch.Picture], timing: Timing?) {
        let prefix = "still-\(batch.id.uuidString)"
        let folder = try project.stillFolder(batch.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stage = folder.appendingPathComponent("." + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stage) }
        let assembled = try await Task.detached(priority: .userInitiated) {
            guard let contents = try stillIndex(prefix: prefix, count: batch.seeds.count) else {
                throw StudioError.message("The completed H3 Image batch is missing data. No second job was submitted.")
            }
            var staged: [(index: Int, file: RunFile, temp: URL)] = []
            for (index, file) in contents.files.enumerated() {
                let temp = stage.appendingPathComponent("\(index).png")
                try write(file, parts: contents.parts, to: temp)
                let image = try MediaEditor.orientedImage(Data(contentsOf: temp))
                guard image.width == batch.width, image.height == batch.height else {
                    throw StudioError.message("A returned picture does not match the requested size.")
                }
                staged.append((index, file, temp))
            }
            return (staged, contents.timing)
        }.value

        var pending: [(URL, URL)] = []
        var pictures: [StillBatch.Picture] = []
        for (index, file, temp) in assembled.0 {
            let destination = folder.appendingPathComponent("\(index).png")
            if FileManager.default.fileExists(atPath: destination.path) {
                guard try RunArtifacts.sha256(of: destination) == file.sha256 else {
                    throw StudioError.message("The saved picture changed. Restore it before collecting the batch.")
                }
            } else {
                pending.append((temp, destination))
            }
            pictures.append(StillBatch.Picture(batch: batch.id, index: index, sha256: file.sha256))
        }
        for (source, destination) in pending {
            try FileManager.default.moveItem(at: source, to: destination)
        }
        return (pictures, assembled.1)
    }
}
