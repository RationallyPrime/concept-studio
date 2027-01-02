import Foundation

/// The MiniMax H3 Image writing guide, copied into the build from the Cockpit's `h3-image-prompt-writing` skill by
/// `BundleH3PromptSkill`. One part is for new pictures and one for edits.
public enum H3ImagePromptGuide {
    public static func text(editing: Bool) throws -> String {
        let name = "h3-image-prompt-writing-\(editing ? "edit" : "t2i")-en"
        guard let url = Bundle.module.url(forResource: name, withExtension: "txt") else {
            throw ShotsMediaError("The bundled H3 Image writing guide is missing from this build.")
        }
        return try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
