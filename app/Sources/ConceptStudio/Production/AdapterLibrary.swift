import ConceptCore
import Foundation
import Observation

/// The library owns access and journey position. The bookmarked adapter folder owns all training data.
@MainActor @Observable
final class AdapterLibrary {
    struct Entry: Codable, Identifiable {
        let id: UUID
        fileprivate var bookmark: Data
        fileprivate var folder: FolderIdentity
        var name: String
        var lastStep: StudioStep
    }

    /// A bookmark can resolve to a replacement at the old path. Check the volume and file number
    /// before treating that folder as the adapter, even when its name and job.yaml match.
    fileprivate struct FolderIdentity: Codable, Equatable {
        let volume: String
        let fileNumber: UInt64

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
            guard let number = attributes[.systemFileNumber] as? NSNumber,
                  let device = attributes[.systemNumber] as? NSNumber else {
                throw StudioError.message("Could not identify the selected adapter folder.")
            }
            volume = try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? device.stringValue
            fileNumber = number.uint64Value
        }
    }

    static let defaultURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ConceptStudio/adapters.json")

    private let createBookmark: (URL) throws -> Data
    private let resolveBookmark: (Data) throws -> (url: URL, stale: Bool)
    private let fileURL: URL
    private(set) var entries: [Entry] = []

    init(
        fileURL: URL = AdapterLibrary.defaultURL,
        createBookmark: @escaping (URL) throws -> Data = { try ProjectBookmark.create($0) },
        resolveBookmark: @escaping (Data) throws -> (url: URL, stale: Bool) = { try ProjectBookmark.resolve($0) }
    ) {
        self.createBookmark = createBookmark
        self.resolveBookmark = resolveBookmark
        self.fileURL = fileURL
    }

    func load() throws {
        do {
            entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            entries = []
        }
    }

    @discardableResult
    func register(_ url: URL) throws -> Entry {
        try connect(url, to: nil)
    }

    /// Only an explicit selection can replace a missing folder grant, including a project
    /// brought from another Mac whose adapter ID has not yet been registered here.
    func relink(_ id: UUID, to url: URL) throws {
        _ = try connect(url, to: id)
    }

    private func connect(_ url: URL, to requestedID: UUID?) throws -> Entry {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard try ProjectFolderKind.identify(at: url) == .adapter else {
            throw StudioError.message("Choose the adapter folder containing job.yaml.")
        }
        try load()
        let folder = try FolderIdentity(url)
        let registered = entries.first { $0.folder == folder }
        if let requestedID, let registered, registered.id != requestedID {
            throw StudioError.message("This folder is already linked to a different adapter.")
        }
        let id = requestedID ?? registered?.id ?? UUID()
        let entry = try Entry(
            id: id, bookmark: createBookmark(url), folder: folder, name: url.lastPathComponent,
            lastStep: entries.first(where: { $0.id == id })?.lastStep ?? .images
        )
        try write(entry)
        return entry
    }

    func entry(for directory: URL) -> Entry? {
        guard let identity = try? FolderIdentity(directory) else { return nil }
        return entries.first { $0.folder == identity }
    }

    func resolve(_ id: UUID) throws -> URL {
        guard let entry = entries.first(where: { $0.id == id }) else {
            throw StudioError.message("Choose the folder for this adapter to link it on this Mac.")
        }
        let (url, stale) = try resolveBookmark(entry.bookmark)
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard try FolderIdentity(url) == entry.folder, try ProjectFolderKind.identify(at: url) == .adapter else {
            throw StudioError.message("Choose the original folder for “\(entry.name)” to link this adapter again.")
        }
        if stale || url.lastPathComponent != entry.name { try relink(id, to: url) }
        return url
    }

    func triggers(for id: UUID) throws -> [String] {
        let url = try resolve(id)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try Job.load(contentsOf: ProjectFolderKind.adapter.recordURL(in: url)).concepts.map(\.trigger)
    }

    func saveStep(_ step: StudioStep, for id: UUID) throws {
        try load()
        guard var entry = entries.first(where: { $0.id == id }) else {
            throw StudioError.message("This adapter is missing from the library.")
        }
        guard entry.lastStep != step else { return }
        entry.lastStep = step
        try write(entry)
    }

    private func write(_ entry: Entry) throws {
        var updated = entries
        if let index = updated.firstIndex(where: { $0.id == entry.id }) {
            updated[index] = entry
        } else {
            updated.append(entry)
        }
        try AtomicFile.write(JSONEncoder().encode(updated), to: fileURL)
        entries = updated
    }
}
