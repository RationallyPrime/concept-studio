// ConceptCore: the captioning pipeline for diffusion LoRA training sets. See app/docs/CORE-SPEC.md.

import Foundation

public enum ConceptCore {
    /// The bundled default skill directory (Resources/Skills/diffusion-training-captioner).
    public static var defaultSkillURL: URL {
        Skills.defaultSkillURL()
    }
}
