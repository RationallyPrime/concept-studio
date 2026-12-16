import Foundation
import PrevisCore

/// How one shot uses a reference clip, with the labels and length the render will really have. The choice belongs to
/// the shot, so the same clip can be edited in one shot and only lend its movement to the next.
public struct ShotVideoReference: Codable, Sendable, Equatable {
    /// The raw values are H3's own task types.
    public enum Use: String, Codable, CaseIterable, Sendable {
        case movement = "reference generation"
        case edit = "video editing"
        case continuation = "video continuation"
    }

    public var label: String
    public var use: Use
    /// Frames at 24 fps: in the clip itself, and in the part of it this take can carry.
    public var sourceFrames: Int?
    public var sentFrames: Int?
    /// The clip's own sound, when its pack has any. It is a reference: the original track is not reused.
    public var soundReference: [String]

    public init(
        label: String, use: Use = .movement, sourceFrames: Int? = nil, sentFrames: Int? = nil,
        soundReference: [String] = []
    ) {
        self.label = label
        self.use = use
        self.sourceFrames = sourceFrames
        self.sentFrames = sentFrames
        self.soundReference = soundReference
    }
}

public extension ShotPromptCompiler {
    /// Conflicts between a shot's chosen clip uses and what can be sent, as sentences for the director.
    /// `chosen` holds the assets whose use was picked; without a pick, a summary written by hand stands as it is.
    static func videoUseProblems(
        _ prompt: ShotPrompt, references: ShotReferenceMap?, chosen: [String: ShotVideoReference.Use], frameCount: Int
    ) -> [String] {
        var problems: [String] = []
        let sources = chosen.filter { $0.value != .movement }.keys.sorted()
        if sources.count > 1 { problems.append("Edit or continue one clip per shot.") }
        for slug in sources {
            let group = references?.groups.first { $0.slug == slug && $0.videos?.isEmpty == false }
            guard let group, let clips = group.videos, let clip = clips.first else {
                problems.append("Choose a RefPack with a clip for \(slug), or set it to follow the movement.")
                continue
            }
            if clips.count > 1 {
                problems
                    .append("\(group.name) has \(clips.count) clips. Use a RefPack with one clip to edit or continue.")
            }
            if clip.use == .continuation, let problem = missingEnding(clip, name: group.name, frameCount: frameCount) {
                problems.append(problem)
            }
        }
        // Only a summary the director kept in the prompt can disagree here. The writer's own is checked as it arrives.
        guard !chosen.isEmpty, let summary = prompt.sections.first(where: { $0.key == "summary" })?.text
        else { return problems }
        let clips = (references?.groups ?? []).filter { chosen[$0.slug] != nil }.flatMap { $0.videos ?? [] }
        return problems + clipSummaryProblems(summary, clips: clips)
    }

    /// Whether a summary names the task and the clip the shot chose. It is never rewritten.
    static func clipSummaryProblems(_ summary: String, clips: [ShotVideoReference]) -> [String] {
        let types = summary.prefixMatch(of: /\s*\[([^\]]+)\]/)?.output.1
            .split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? []
        return [ShotVideoReference.Use.edit, .continuation].flatMap { use -> [String] in
            let labels = clips.filter { $0.use == use }.map(\.label)
            guard !labels.isEmpty else {
                return types.contains(use.rawValue)
                    ? ["The prompt's summary asks for \(use.rawValue), but no clip in this shot is set to that."] : []
            }
            var problems: [String] = []
            if !types.contains(use.rawValue) {
                problems.append(
                    "A clip in this shot is set to \(use.rawValue), but the prompt's summary does not say so. "
                        + "Begin the summary with [\(use.rawValue)] or remove it."
                )
            }
            for label in labels where !summary.contains(label) {
                problems.append("The prompt's summary does not name \(label), the clip set to \(use.rawValue).")
            }
            return problems
        }
    }

    /// H3 gets a clip from its start. The ending can be lost when the pack is built or when the take is shorter.
    private static func missingEnding(_ clip: ShotVideoReference, name: String, frameCount: Int) -> String? {
        guard let source = clip.sourceFrames, let sent = clip.sentFrames else {
            return "\(name)’s RefPack does not record its clip’s length. Build it again to continue from its end."
        }
        guard sent < source else { return nil }
        if source > frameCount {
            return "\(name) is longer than this take, so its ending would not be sent. "
                + "Trim the clip or lengthen the shot to continue from its end."
        }
        return "\(name)’s RefPack left out the clip’s last \(source - sent) frames. "
            + "Build it again with Pad final frame to continue from its end."
    }
}
