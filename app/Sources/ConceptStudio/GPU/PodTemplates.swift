/// The RunPod templates ConceptStudio rents from. They live on the ConceptStudio owner's RunPod
/// account and are public, so any user's key can create a pod from them. The template decides the
/// pod image: RunPod resolves it once, when the pod is created, so a template edit reaches only pods
/// created afterwards. Each template names its image as `tag@sha256:digest`, which keeps the pod's
/// reported image inside `vetted-pod-image.pattern`.
enum PodTemplates {
    private static let ids: [String: (trainer: String, captioning: String)] = [
        "aitoolkit": ("mfelia91ws", "itehfprwvh"),
        "ltx": ("uyvhcvgvy5", "ixm9mzpipf"),
        "musubi": ("46xgozw8p8", "3d94upgm8m"),
    ]

    static func id(trainer: String, captioning: Bool) throws -> String {
        guard let pair = ids[trainer] else {
            throw StudioError.message("ConceptStudio has no cloud GPU template for the \(trainer) trainer.")
        }
        return captioning ? pair.captioning : pair.trainer
    }
}
