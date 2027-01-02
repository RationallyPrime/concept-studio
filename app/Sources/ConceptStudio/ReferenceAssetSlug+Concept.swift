extension ReferenceAssetSlug {
    /// Folder names under `reference-assets/` that hold audio clips and scene bundles, not builds.
    static let reservedFolderNames: Set<String> = [
        ReferenceAssetPaths.audioFolderName,
        ReferenceAssetPaths.bundlesFolderName,
        ReferenceAssetPaths.sourcesFolderName,
    ]
}
