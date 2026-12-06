import ConceptCore
import ShotsMedia
import SwiftUI

struct LegacyCockpitMedia: View {
    let project: ProductionProject
    @Environment(\.openMediaViewer) private var viewer
    @State private var files: [URL] = []

    /// Read only committed, explicitly requested P1 copies. A filename cannot assign footage to a shot.
    static func copiedFiles(in project: ProductionProject) throws -> [URL] {
        try project.cockpitImports().flatMap { folder, map -> [URL] in
            map.files.keys.sorted().compactMap { path in
                guard path.hasPrefix(LegacyProductionImport.rendersPath + "/") ||
                    path.hasPrefix(LegacyProductionImport.cockpitPath + "/"),
                    let url = ReferenceAssetCatalog.safeRelativeURL("original/" + path, base: folder),
                    FileManager.default.fileExists(atPath: url.path) else { return nil }
                return url
            }
        }.sorted { $0.path < $1.path }
    }

    var body: some View {
        Group {
            if !files.isEmpty {
                DisclosureGroup("Copied Cockpit material") {
                    ForEach(files, id: \.self) { url in
                        Button(url.lastPathComponent) {
                            if Sources.mediaSuffixes.contains(url.pathExtension.lowercased()) {
                                let item = MediaViewerItem.render(
                                    url: url,
                                    title: url.lastPathComponent,
                                    prompt: "Settings unavailable",
                                    source: "Legacy Cockpit"
                                )
                                viewer(item, among: [item])
                            } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                    }
                }
            }
        }.task(id: project.directory) { files = (try? Self.copiedFiles(in: project)) ?? [] }
    }
}

extension ProductionProject {
    fileprivate func cockpitImports() throws -> [(URL, LegacyImportMap)] {
        let imports = directory.appendingPathComponent("imports")
        guard FileManager.default.fileExists(atPath: imports.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: imports,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ).compactMap { folder in
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("map.json").path)
            else { return nil }
            let map = try LegacyImportMap.read(in: folder)
            return map.complete ? (folder, map) : nil
        }
    }

    func pendingCockpitAttempts(sceneID: String) throws -> [UUID] {
        let path = LegacyProductionImport.cockpitPath + "/latest.json"
        func read(_ url: URL) throws -> CockpitReceipt {
            try JSONDecoder().decode(CockpitReceipt.self, from: Data(contentsOf: url))
        }
        var pending = Set<UUID>()
        var delivered = Set<UUID>()
        let local = directory.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: local.path) {
            let receipt = try read(local)
            if receipt.isPending { pending.insert(receipt.takeID) }
        }
        for (folder, map) in try cockpitImports() where map.files[path] != nil {
            let receipt = try read(LegacyProductionImport.child("original/" + path, of: folder))
            if !receipt.isPending {
                delivered.insert(receipt.takeID)
            } else if map.scenes.values.contains(sceneID) { pending.insert(receipt.takeID) }
        }
        return pending.subtracting(delivered).sorted { $0.uuidString < $1.uuidString }
    }
}
