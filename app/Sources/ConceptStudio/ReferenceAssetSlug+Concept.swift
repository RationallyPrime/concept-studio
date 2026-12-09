import ConceptCore

extension ReferenceAssetSlug {
    /// Folder names under `reference-assets/` that hold audio clips and scene bundles, not builds.
    static let reservedFolderNames: Set<String> = [
        ReferenceAssetPaths.audioFolderName,
        ReferenceAssetPaths.bundlesFolderName,
        ReferenceAssetPaths.sourcesFolderName,
    ]

    /// The reference-asset slug for a concept trigger. A slug that would land in the audio or
    /// bundles folder gets a `-ref` suffix, so its builds stay visible to the Shots catalog.
    static func forConcept(_ trigger: String) -> String {
        let slug = sanitize(trigger)
        let reserved = reservedFolderNames.contains(slug) && slug != ReferenceAssetPaths.sourcesFolderName
        return reserved ? slug + "-ref" : slug
    }

    /// The concept's slug, refused when another concept in the project would share it: two
    /// concepts with one slug would share one asset identity and overwrite each other's builds.
    static func forConcept(_ trigger: String, among concepts: [Concept]) throws -> String {
        let slug = forConcept(trigger)
        if let other = concepts.first(where: { $0.trigger != trigger && forConcept($0.trigger) == slug }) {
            throw StudioError.message(
                "Concepts \u{201C}\(trigger)\u{201D} and \u{201C}\(other.trigger)\u{201D} would share the reference "
                    + "asset name \u{201C}\(slug)\u{201D}. Rename one trigger before building references."
            )
        }
        return slug
    }
}
