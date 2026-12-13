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

    private typealias Parts = [Int: (page: String, offset: Int)]

    /// A crash can leave all chunks and their final manifest on disk before the empty
    /// terminal poll. Check those pages before requiring a live endpoint.
    func recoverManifest(for ext: String) async throws {
        guard nextPage > 0, !drained else { return }
        // This is an offline shortcut. A partial or damaged index still needs the
        // provider's terminal state before regular collection can report failure.
        let found = await Task.detached(priority: .userInitiated) {
            (try? index(for: ext)) != nil
        }.value
        if found { try finish() }
    }

    private func index(for ext: String) throws -> (RunFile, Parts)? {
        let pages = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }.sorted()
        var parts: Parts = [:]
        var file: RunFile?
        var name: String?
        var count: Int?
        for page in pages {
            try Task.checkCancellation()
            for (offset, item) in try read(page).enumerated() {
                guard let object = item.objectValue else { continue }
                if let listed = object["files"]?.arrayValue {
                    guard file == nil, listed.count == 1, let row = listed.first?.objectValue,
                          let path = row["path"]?.stringValue, !path.contains("/"), !path.contains("\\"),
                          path.hasSuffix("." + ext),
                          let size = row["size"]?.intValue, size > 0,
                          let digest = row["sha256"]?.stringValue, row["encoding"] == nil else {
                        throw StudioError.message("The worker did not list the requested movie.")
                    }
                    file = RunFile(path: path, size: size, sha256: digest)
                }
                guard let index = object["chunk"]?.intValue else { continue }
                guard let path = object["path"]?.stringValue, name == nil || path == name,
                      let total = object["chunks"]?.intValue, total > 0, count == nil || total == count,
                      (0 ..< total).contains(index), parts[index] == nil else {
                    throw StudioError.message("The worker returned inconsistent movie parts.")
                }
                count = total
                name = path
                parts[index] = (page, offset)
            }
        }
        guard let file, name == file.path, count == parts.count else { return nil }
        return (file, parts)
    }

    /// Build the movie in chunk order even if its pages arrived out of order.
    func assemble(to temporary: URL) throws -> RunFile {
        guard let (file, parts) = try index(for: temporary.pathExtension) else {
            throw StudioError.message("The completed movie is missing data. No second job was submitted.")
        }
        try Data().write(to: temporary, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        var checksum = SHA256()
        var pageName = ""
        var pageItems: [JSONValue] = []
        var bytes = 0
        for index in 0 ..< parts.count {
            try Task.checkCancellation()
            guard let part = parts[index] else { throw StudioError.message("Missing movie part \(index).") }
            if pageName != part.page {
                pageItems = try read(part.page)
                pageName = part.page
            }
            guard pageItems.indices.contains(part.offset),
                  let value = pageItems[part.offset].objectValue?["data"]?.stringValue,
                  let data = Data(base64Encoded: value), !data.isEmpty else {
                throw StudioError.message("The movie arrived with a damaged part.")
            }
            try handle.write(contentsOf: data)
            checksum.update(data: data)
            bytes += data.count
        }
        let digest = checksum.finalize().map { String(format: "%02x", $0) }.joined()
        guard file.size == bytes, file.sha256.lowercased() == digest else {
            throw StudioError
                .message("The completed movie failed its size or SHA-256 check. No second job was submitted.")
        }
        return file
    }

    func collect(_ take: TakeRecord, in project: ProductionProject, output: URL) async throws -> TakeOutput {
        let ext = take.serverlessFileExtension
        let temporary = output.appendingPathComponent(".\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let savedPages = self
        let file = try await Task.detached(priority: .userInitiated) {
            try savedPages.assemble(to: temporary)
        }.value
        let media = try await TakeMedia.measure(temporary)
        guard take.accepts(media) else { throw StudioError.message("The returned movie has the wrong timing.") }
        let url = output.appendingPathComponent("take." + ext)
        if FileManager.default.fileExists(atPath: url.path) {
            guard try RunArtifacts.sha256(of: url) == file.sha256 else {
                throw StudioError.message("A different movie already exists at this take’s destination.")
            }
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        return try TakeOutput(
            server: .init(filename: file.path, subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(url, within: project.directory), format: ext,
            byteCount: file.size, digest: file.sha256, downloadedAt: Date(), media: media
        )
    }
}
