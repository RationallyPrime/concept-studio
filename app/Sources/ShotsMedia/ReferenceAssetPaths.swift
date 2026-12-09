import Foundation

package enum ReferenceAssetPaths {
    package static let rootFolderName = "reference-assets"
    package static let audioFolderName = "audio"
    package static let bundlesFolderName = "bundles"
    package static let sourcesFolderName = "sources"
    package static let referencesSuffix = ".references.safetensors"

    package static func rootFolder(in project: URL) -> URL {
        project.appendingPathComponent(".conceptstudio", isDirectory: true).appendingPathComponent(
            rootFolderName,
            isDirectory: true
        )
    }
}
