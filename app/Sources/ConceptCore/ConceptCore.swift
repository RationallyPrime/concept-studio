// ConceptCore: the captioning pipeline for diffusion LoRA training sets. See app/docs/CORE-SPEC.md.

import Foundation

public enum ConceptCore {
    /// Library version.
    public static let version = "0.2.0"

    /// The bundled default skill directory (Resources/Skills/diffusion-training-captioner).
    public static var defaultSkillURL: URL {
        Skills.defaultSkillURL()
    }
}
