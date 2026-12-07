/// The RunPod templates ConceptStudio rents from. They live on the ConceptStudio owner's RunPod
/// account and are public, so any user's key can create a pod from them. The template decides the
/// pod image: RunPod resolves it once, when the pod is created, so a template edit reaches only pods
/// created afterwards. Each template names its image as `tag@sha256:digest`, which keeps the pod's
/// reported image inside `vetted-pod-image.pattern`.
enum PodTemplates {
    /// Populate only after the owner has collected the complete H3 walkthrough on this exact image and GPU.
    struct Production {
        let templateID: String
        let image: String
        let gpuID: String

        var hasPinnedImage: Bool {
            image.contains("@sha256:") && StudioSession.isVettedPodImage(image)
        }
    }

    static let acceptedProduction: Production? = nil

    private static let ids: [String: (trainer: String, captioning: String)] = [
        "aitoolkit": ("mfelia91ws", "itehfprwvh"),
        "ltx": ("uyvhcvgvy5", "ixm9mzpipf"),
        "musubi": ("46xgozw8p8", "3d94upgm8m"),
    ]

    static func id(trainer: String, captioning: Bool, production: Production? = nil) throws -> String {
        if trainer == "aitoolkit", let production, production.hasPinnedImage { return production.templateID }
        guard let pair = ids[trainer] else {
            throw StudioError.message("ConceptStudio has no cloud GPU template for the \(trainer) trainer.")
        }
        return captioning ? pair.captioning : pair.trainer
    }
}
