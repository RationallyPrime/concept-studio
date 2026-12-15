import Foundation

/// Loads the Cockpit `h3-prompt-writing` skill bundled by `BundleH3PromptSkill` and selects only
/// the reference files each task needs, mirroring `ComfyUI-MMH3-ClipLoops/writer.py`'s
/// `skill_text(continuity, ref2va)`.
public enum H3PromptSkill {
    private static let resourceTable: [String: (name: String, ext: String)] = [
        "SKILL.md": ("h3-prompt-writing-SKILL", "md"),
        "references/base-en.txt": ("h3-prompt-writing-base-en", "txt"),
        "references/ref-en.txt": ("h3-prompt-writing-ref-en", "txt"),
        "references/pipe-timeline-en.txt": ("h3-prompt-writing-pipe-timeline-en", "txt"),
    ]

    public static let relativeFiles = [
        "SKILL.md",
        "references/base-en.txt",
        "references/ref-en.txt",
        "references/pipe-timeline-en.txt",
    ]

    private static let handoffStart = "## 6a. "
    private static let handoffEnd = "## 7. "

    public static func instructions(hasReferences: Bool, isLongTake: Bool) throws -> String {
        var parts: [(path: String, text: String)] = try [
            ("SKILL.md", skillFile("SKILL.md")),
            ("references/base-en.txt", skillFile("references/base-en.txt")),
        ]
        if hasReferences {
            try parts.append(("references/ref-en.txt", skillFile("references/ref-en.txt")))
        }
        if isLongTake {
            try parts.append(("references/pipe-timeline-en.txt, section 6a", handoffSection()))
        }
        let opening = "You write prompts for MiniMax H3, a model that makes video with sound from text. "
            + "Below is the h3-prompt-writing skill: SKILL.md and the parts of its reference guides this job needs. "
            + "Follow it for everything about how an H3 prompt is written. Where SKILL.md points to a guide or a "
            + "section that is not below, this job does not need it. After the skill comes this task."
        let files = parts.map { "<skill_file path=\"\($0.path)\">\n\($0.text)\n</skill_file>" }
        return ([opening] + files).joined(separator: "\n\n")
    }

    public static func resourceURL(for relativePath: String) throws -> URL {
        guard let entry = resourceTable[relativePath],
              let url = Bundle.module.url(forResource: entry.name, withExtension: entry.ext)
        else {
            throw ShotsMediaError(
                "The bundled h3-prompt-writing skill file \(relativePath) is missing from this build."
            )
        }
        return url
    }

    static func handoffSection() throws -> String {
        let text = try skillFile("references/pipe-timeline-en.txt")
        guard let start = text.range(of: handoffStart)?.lowerBound,
              let end = text.range(of: handoffEnd, range: start ..< text.endIndex)?.lowerBound
        else {
            throw ShotsMediaError("The bundled h3-prompt-writing hand-off section could not be found.")
        }
        return text[start ..< end].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func skillFile(_ relativePath: String) throws -> String {
        let url = try resourceURL(for: relativePath)
        return try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
