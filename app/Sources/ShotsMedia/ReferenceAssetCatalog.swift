import Foundation

/// One resolved built reference asset located on disk in `.conceptstudio/reference-assets/`.
public struct ReferenceAssetRecord: Sendable, Equatable, Identifiable {
    public var id: String {
        receipt.slug
    }

    public var receipt: ReferenceAssetReceipt
    public var buildDirectory: URL

    public var slug: String {
        receipt.slug
    }

    public var name: String {
        receipt.name
    }

    public var role: ReferenceAssetRole {
        receipt.role
    }

    public var description: String {
        receipt.description
    }

    public var hasRefPackAudio: Bool {
        artifactURL(for: .refpackAudio) != nil
    }

    public var hasRefPack: Bool {
        artifactURL(for: .refpackVisual) != nil || hasRefPackAudio
    }

    public var visualTokensRefPack: Int {
        tokens(for: availableArtifact(.refpackVisual))
    }

    public var audioTokens: Int {
        tokens(for: availableArtifact(.refpackAudio))
    }

    public var totalTokensRefPack: Int {
        visualTokensRefPack + audioTokens
    }

    func tokens(for artifact: ReferenceAssetArtifact?) -> Int {
        guard let artifact else { return 0 }
        if artifact.tokens > 0 { return artifact.tokens }
        return artifact.kind == .refpackAudio ? receipt.audioTokens : receipt.visualTokensRefPack
    }

    func availableArtifact(_ kind: ReferenceAssetArtifact.Kind) -> ReferenceAssetArtifact? {
        artifactURL(for: kind) == nil ? nil : artifact(for: kind)
    }

    public init(receipt: ReferenceAssetReceipt, buildDirectory: URL) {
        self.receipt = receipt
        self.buildDirectory = buildDirectory
    }

    package var previewURL: URL? {
        guard let url = ReferenceAssetCatalog.safeRelativeURL(
                  receipt.previewPath ?? "preview.png",
                  base: buildDirectory
              ),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return url
    }

    public func artifact(for kind: ReferenceAssetArtifact.Kind) -> ReferenceAssetArtifact? {
        receipt.artifacts.first { $0.kind == kind }
    }

    public func artifactURL(for kind: ReferenceAssetArtifact.Kind) -> URL? {
        guard let artifact = artifact(for: kind),
              let url = ReferenceAssetCatalog.safeRelativeURL(artifact.path, base: buildDirectory),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return nil }
        return url
    }
}

/// Scans `.conceptstudio/reference-assets/` receipts and `.references.safetensors` bundles.
public enum ReferenceAssetCatalog {
    public static func folder(inProject project: URL) -> URL {
        ReferenceAssetPaths.rootFolder(in: project)
    }

    /// Scans `folder` for the latest valid `receipt.json` per slug, sorted by display name then slug.
    public static func scan(in folder: URL) -> [ReferenceAssetRecord] {
        Dictionary(grouping: builds(in: folder), by: \.slug).values.compactMap(\.first).sorted { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.slug < rhs.slug : order == .orderedAscending
        }
    }

    /// All valid builds, newest first. The library uses this to remove the entire history of a slug.
    package static func builds(in folder: URL) -> [ReferenceAssetRecord] {
        let canonicalRoot = folder.resolvingSymlinksInPath().standardizedFileURL
        guard let topEntries = try? FileManager.default.contentsOfDirectory(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let reserved = [ReferenceAssetPaths.audioFolderName, ReferenceAssetPaths.bundlesFolderName]
        var candidates: [(record: ReferenceAssetRecord, sortKey: String, modified: Date)] = []
        for entry in topEntries where isConfinedDirectory(entry, within: canonicalRoot) {
            let name = entry.lastPathComponent
            guard !reserved.contains(name) else { continue }
            let records = receiptDirectories(under: entry, within: canonicalRoot)
                .compactMap { loadReceiptRecord(in: $0, within: canonicalRoot) }
            // `sources` is reserved for media. Keep legacy builds made under the former "sources" asset slug.
            candidates += name == ReferenceAssetPaths.sourcesFolderName
                ? records.filter { $0.record.slug == name }
                : records
        }
        return candidates.sorted { lhs, rhs in
            lhs.sortKey != rhs.sortKey ? lhs.sortKey > rhs.sortKey : lhs.modified > rhs.modified
        }.map(\.record)
    }

    static func safeFileSlug(_ slug: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"
        )
        let cleaned = String(String.UnicodeScalarView(slug.unicodeScalars.filter { allowed.contains($0) }))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned.hasPrefix(".") {
            return PackageNames.slug(slug)
        }
        return cleaned
    }

    /// Resolves `relativePath` inside `base`, rejecting traversal segments and symlinks escaping `base`.
    package static func safeRelativeURL(_ relativePath: String, base: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"), !relativePath.contains("\0")
        else { return nil }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(".."), !parts.contains(""), !parts.contains(".") else { return nil }
        let manager = FileManager.default
        let canonicalRoot = base.resolvingSymlinksInPath().standardizedFileURL
        var current = canonicalRoot
        for part in parts {
            current.appendPathComponent(String(part))
            if (try? manager.destinationOfSymbolicLink(atPath: current.path)) != nil {
                return nil
            }
        }
        let resolved = current.resolvingSymlinksInPath().standardizedFileURL
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard resolved.path.hasPrefix(prefix) else { return nil }
        return resolved
    }

    static func normalizedSlug(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func isConfinedDirectory(_ url: URL, within canonicalRoot: URL) -> Bool {
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else { return false }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(canonicalRoot.path + "/") else { return false }
        return (try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func isConfinedFile(_ url: URL, within canonicalRoot: URL) -> Bool {
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else { return false }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(canonicalRoot.path + "/") else { return false }
        return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func receiptDirectories(under slugFolder: URL, within canonicalRoot: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: slugFolder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        return [slugFolder] + children.filter { isConfinedDirectory($0, within: canonicalRoot) }
    }

    private static func loadReceiptRecord(
        in buildDir: URL,
        within canonicalRoot: URL
    ) -> (record: ReferenceAssetRecord, sortKey: String, modified: Date)? {
        let receiptURL = buildDir.appendingPathComponent("receipt.json")
        guard isConfinedFile(receiptURL, within: canonicalRoot),
              let data = try? Data(contentsOf: receiptURL),
              let receipt = try? JSONDecoder().decode(ReferenceAssetReceipt.self, from: data),
              receipt.schemaVersion == ReferenceAssetReceipt.supportedSchemaVersion,
              !receipt.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let canonicalBuild = buildDir.resolvingSymlinksInPath().standardizedFileURL
        let record = ReferenceAssetRecord(receipt: receipt, buildDirectory: canonicalBuild)
        let hasValidArtifact = receipt.artifacts.contains { artifact in
            guard let url = safeRelativeURL(artifact.path, base: canonicalBuild) else { return false }
            return isConfinedFile(url, within: canonicalRoot)
        }
        guard hasValidArtifact else { return nil }
        let modified = (try? receiptURL.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? .distantPast
        return (record, "\(receipt.createdAt ?? "")|\(canonicalBuild.lastPathComponent)", modified)
    }
}
