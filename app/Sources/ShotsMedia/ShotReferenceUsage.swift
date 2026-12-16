import Foundation
import PrevisCore

/// Explains how each loaded H3 RefPack group participates in an approved prompt,
/// distinguishing explicit action mentions, declared wearer bindings, automatic companions,
/// definition-only entries, and unmentioned references without guessing from asset names.
public enum ShotReferenceUsage {
    public struct WardrobeAssignment: Sendable, Equatable {
        public var outfitSlug: String
        public var wearerSlug: String
        public var wearerName: String
        public var wearerSubjectTag: String?

        public init(
            outfitSlug: String,
            wearerSlug: String,
            wearerName: String,
            wearerSubjectTag: String? = nil
        ) {
            self.outfitSlug = outfitSlug
            self.wearerSlug = wearerSlug
            self.wearerName = wearerName
            self.wearerSubjectTag = wearerSubjectTag
        }
    }

    public struct WearerBinding: Codable, Sendable, Equatable {
        public var slug: String
        public var name: String
        public var subjectTag: String?
        /// `nil` when the wearer is not a RefPack group (for example, an adapter or text-only character).
        public var addressedInAction: Bool?

        public init(slug: String, name: String, subjectTag: String? = nil, addressedInAction: Bool? = nil) {
            self.slug = slug
            self.name = name
            self.subjectTag = subjectTag
            self.addressedInAction = addressedInAction
        }

        public var displayLabel: String {
            subjectTag.map { "\(name) (\($0))" } ?? name
        }
    }

    public enum Status: String, Codable, Sendable, Equatable {
        /// At least one of the group's native labels appears explicitly in the action or sound text.
        case explicitAction
        /// An outfit group bound via `wornBy` whose wardrobe direction is added at freeze.
        case boundWardrobe
        /// A companion group (such as voice `<Audio n>`) carried automatically with an addressed sibling group.
        case automaticCompanion
        /// Mentioned only in shared definitions (`subject_definitions`, `summary`, or `retention_analysis`).
        case definitionOnly
        /// Not mentioned in either shared definitions or the action/sound text.
        case unmentioned

        public var isUnaddressed: Bool {
            self == .definitionOnly || self == .unmentioned
        }

        public var title: String {
            switch self {
            case .explicitAction: "Used in action"
            case .boundWardrobe: "Bound to wearer"
            case .automaticCompanion: "Automatic companion"
            case .definitionOnly: "Definitions only"
            case .unmentioned: "Not in prompt"
            }
        }
    }

    public struct GroupUsage: Codable, Sendable, Equatable, Identifiable {
        public var id: String {
            group.id
        }

        public var group: ShotReferenceMap.Group
        public var nativeLabels: [String]
        public var mediaRoleSummary: String
        public var wearer: WearerBinding?
        public var companionOf: String?
        public var status: Status
        public var matchedActionTags: [String]
        public var matchedDefinitionTags: [String]
        public var retentionConsequence: String

        public var isUnaddressed: Bool {
            status.isUnaddressed || wearer?.addressedInAction == false
        }

        public var primaryLabel: String {
            group.subjectTag ?? group.tags.first ?? group.name
        }

        public var subjectOrWearerSummary: String {
            if let subjectTag = group.subjectTag {
                return "Named subject · \(group.name) (\(subjectTag))"
            }
            if let wearer {
                return "Worn by \(wearer.displayLabel)"
            }
            if let companionOf {
                return "Companion for \(companionOf)"
            }
            if group.role == .outfit {
                return "No wearer assigned"
            }
            return "Unnamed reference"
        }
    }

    public struct Report: Codable, Sendable, Equatable {
        public var hasApprovedPrompt: Bool
        public var isLongTake: Bool
        public var groups: [GroupUsage]
        public var tagProblems: [String]

        public var unaddressedGroups: [GroupUsage] {
            hasApprovedPrompt ? groups.filter(\.isUnaddressed) : []
        }

        public var unaddressedTokens: Int {
            unaddressedGroups.reduce(0) { $0 + ($1.group.windowTokens ?? 0) }
        }

        public func usages(forSlug slug: String) -> [GroupUsage] {
            groups.filter { $0.group.slug == slug }
        }
    }
}

public extension ShotPromptCompiler {
    private static let definitionSectionKeys: Set<String> = [
        "subject_definitions", "summary", "retention_analysis",
    ]
    private static let actionSectionKeys: Set<String> = [
        "detailed_description", "overall_soundscape", "non_diegetic_music",
    ]

    /// Inspects every active RefPack group against the approved H3 prompt, Setup's shared sound/music fields,
    /// and declared wardrobe bindings. Never matches asset names or prose keywords, and never blocks or rewrites
    /// the prompt.
    static func referenceUsage(
        prompt: ShotPrompt?,
        referenceMap: ShotReferenceMap,
        wardrobeAssignments: [ShotReferenceUsage.WardrobeAssignment] = [],
        isLongTake: Bool = false,
        extraActionTexts: [String] = []
    ) -> ShotReferenceUsage.Report {
        let ordered = referenceMap.orderedForPrompt
        let assignmentsByOutfit = Dictionary(
            wardrobeAssignments.map { ($0.outfitSlug, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var tagProblems = prompt.map { referenceTagProblems($0, referenceMap: referenceMap) } ?? []
        if prompt != nil, !extraActionTexts.isEmpty {
            let validTags = referenceMap.allValidNativeTags
            for text in extraActionTexts {
                for tag in nativeTags(in: text) where !validTags.contains(tag) {
                    let message = "The prompt refers to \(tag), which is not in this shot's reference map; "
                        + "write the prompt again."
                    if !tagProblems.contains(message) { tagProblems.append(message) }
                }
            }
        }
        let (definitionTags, actionTags) = splitNativeTags(in: prompt, extraActionTexts: extraActionTexts)

        // Pass 1: find direct native-tag matches in action/sound vs shared definitions.
        let directActionByID = Dictionary(uniqueKeysWithValues: ordered.map { group in
            let labels = nativeLabels(for: group)
            return (group.id, labels.filter { actionTags.contains($0) })
        })
        let directDefinitionByID = Dictionary(uniqueKeysWithValues: ordered.map { group in
            let labels = nativeLabels(for: group)
            return (group.id, labels.filter { definitionTags.contains($0) })
        })
        let activeBySlug: [String: ShotReferenceMap.Group] = Dictionary(
            ordered.compactMap { group in
                guard !(directActionByID[group.id] ?? []).isEmpty else { return nil }
                return (group.slug, group)
            },
            uniquingKeysWith: { first, _ in first }
        )

        let usages = ordered.map { group in
            buildGroupUsage(
                group: group,
                hasPrompt: prompt != nil,
                isLongTake: isLongTake,
                ordered: ordered,
                assignmentsByOutfit: assignmentsByOutfit,
                directAction: directActionByID[group.id] ?? [],
                directDefinition: directDefinitionByID[group.id] ?? [],
                activeBySlug: activeBySlug
            )
        }
        return ShotReferenceUsage.Report(
            hasApprovedPrompt: prompt != nil,
            isLongTake: isLongTake,
            groups: usages,
            tagProblems: tagProblems
        )
    }

    private static func splitNativeTags(
        in prompt: ShotPrompt?,
        extraActionTexts: [String]
    ) -> (definitions: Set<String>, action: Set<String>) {
        guard let prompt else { return ([], []) }
        let extraTags = extraActionTexts.flatMap { nativeTags(in: $0) }
        let sections = prompt.sections.isEmpty ? referenceSections(in: prompt.text) : prompt.sections
        let hasStructured = sections.contains {
            definitionSectionKeys.contains($0.key) || $0.key == "detailed_description"
        }
        guard hasStructured else {
            return ([], Set(nativeTags(in: prompt.text) + extraTags))
        }
        let definitions = sections
            .filter { definitionSectionKeys.contains($0.key) }
            .flatMap { nativeTags(in: $0.text) }
        let action = sections
            .filter { actionSectionKeys.contains($0.key) }
            .flatMap { nativeTags(in: $0.text) } + extraTags
        return (Set(definitions), Set(action))
    }

    private static func nativeLabels(for group: ShotReferenceMap.Group) -> [String] {
        var result: [String] = []
        if let subjectTag = group.subjectTag { result.append(subjectTag) }
        for tag in group.tags where !result.contains(tag) {
            result.append(tag)
        }
        return result
    }

    private static func mediaRoleSummary(for group: ShotReferenceMap.Group) -> String {
        var kinds: [String] = []
        for kind in group.mediaKinds {
            let label = switch kind {
            case .image: "Picture"
            case .video: "Video"
            case .audio: "Audio"
            }
            if !kinds.contains(label) { kinds.append(label) }
        }
        let media = kinds.isEmpty ? "Reference" : kinds.joined(separator: " + ")
        return "\(group.role.displayName) · \(media)"
    }

    private static func buildGroupUsage(
        group: ShotReferenceMap.Group,
        hasPrompt: Bool,
        isLongTake: Bool,
        ordered: [ShotReferenceMap.Group],
        assignmentsByOutfit: [String: ShotReferenceUsage.WardrobeAssignment],
        directAction: [String],
        directDefinition: [String],
        activeBySlug: [String: ShotReferenceMap.Group]
    ) -> ShotReferenceUsage.GroupUsage {
        let labels = nativeLabels(for: group)
        let roleSummary = mediaRoleSummary(for: group)
        let wearer = resolveWearer(
            for: group,
            hasPrompt: hasPrompt,
            ordered: ordered,
            assignmentsByOutfit: assignmentsByOutfit,
            activeBySlug: activeBySlug
        )
        let sibling = ordered.first { $0.slug == group.slug && $0.id != group.id }
        let addressedSibling = activeBySlug[group.slug].flatMap { $0.id == group.id ? nil : $0 }

        guard hasPrompt else {
            let companionLabel = sibling.map { siblingDisplay($0) }
            return ShotReferenceUsage.GroupUsage(
                group: group,
                nativeLabels: labels,
                mediaRoleSummary: roleSummary,
                wearer: wearer,
                companionOf: group.role == .audio ? companionLabel : nil,
                status: .unmentioned,
                matchedActionTags: [],
                matchedDefinitionTags: [],
                retentionConsequence: "Write or approve the H3 prompt in Setup to check action participation."
            )
        }

        let status: ShotReferenceUsage.Status
        let companionOf: String?
        if !directAction.isEmpty {
            status = .explicitAction
            companionOf = nil
        } else if wearer != nil {
            status = .boundWardrobe
            companionOf = nil
        } else if let addressedSibling {
            status = .automaticCompanion
            companionOf = siblingDisplay(addressedSibling)
        } else if !directDefinition.isEmpty {
            status = .definitionOnly
            companionOf = group.role == .audio ? sibling.map { siblingDisplay($0) } : nil
        } else {
            status = .unmentioned
            companionOf = group.role == .audio ? sibling.map { siblingDisplay($0) } : nil
        }

        let consequence = retentionExplanation(
            group: group,
            status: status,
            wearer: wearer,
            companionOf: companionOf,
            matchedAction: directAction,
            isLongTake: isLongTake
        )
        return ShotReferenceUsage.GroupUsage(
            group: group,
            nativeLabels: labels,
            mediaRoleSummary: roleSummary,
            wearer: wearer,
            companionOf: companionOf,
            status: status,
            matchedActionTags: directAction,
            matchedDefinitionTags: directDefinition,
            retentionConsequence: consequence
        )
    }

    private static func resolveWearer(
        for group: ShotReferenceMap.Group,
        hasPrompt: Bool,
        ordered: [ShotReferenceMap.Group],
        assignmentsByOutfit: [String: ShotReferenceUsage.WardrobeAssignment],
        activeBySlug: [String: ShotReferenceMap.Group]
    ) -> ShotReferenceUsage.WearerBinding? {
        guard group.role == .outfit, let assigned = assignmentsByOutfit[group.slug] else { return nil }
        let wearerRefPack = ordered.first { $0.slug == assigned.wearerSlug && $0.subjectTag != nil }
            ?? ordered.first { $0.slug == assigned.wearerSlug }
        let subjectTag = assigned.wearerSubjectTag ?? wearerRefPack?.subjectTag
        let addressed: Bool? = if hasPrompt, wearerRefPack != nil {
            activeBySlug[assigned.wearerSlug] != nil
        } else {
            nil
        }
        return ShotReferenceUsage.WearerBinding(
            slug: assigned.wearerSlug,
            name: assigned.wearerName,
            subjectTag: subjectTag,
            addressedInAction: addressed
        )
    }

    private static func siblingDisplay(_ group: ShotReferenceMap.Group) -> String {
        let tag = group.subjectTag ?? group.tags.first
        return tag.map { "\(group.name) (\($0))" } ?? group.name
    }

    private static func retentionExplanation(
        group: ShotReferenceMap.Group,
        status: ShotReferenceUsage.Status,
        wearer: ShotReferenceUsage.WearerBinding?,
        companionOf: String?,
        matchedAction: [String],
        isLongTake: Bool
    ) -> String {
        let tokens = group.windowTokens ?? 0
        let clipTokens = tokens > 0 ? " (\(tokens) tokens)" : ""
        let longTakeTokens = tokens > 0 ? " (up to \(tokens) tokens per window)" : ""
        let primary = group.subjectTag ?? group.tags.first ?? group.name
        switch status {
        case .explicitAction:
            let tags = matchedAction.joined(separator: ", ")
            if let wearer {
                return "Explicitly addressed in action (\(tags)) and bound to \(wearer.displayLabel)."
            }
            return "Explicitly addressed in the approved prompt (\(tags))."
        case .boundWardrobe:
            guard let wearer else { return "Bound to a wearer at freeze." }
            if wearer.addressedInAction == false {
                if isLongTake {
                    return "Bound to \(wearer.displayLabel), who is not addressed in the approved shot text. "
                        + "Freeze still inserts the wardrobe line, but whether \(primary) stays in every window"
                        + "\(longTakeTokens) depends on the final per-window prompts written at freeze."
                }
                return "Bound to \(wearer.displayLabel), who is not addressed in the action. Freeze still inserts "
                    + "the wardrobe line and retains \(primary)\(clipTokens) in this take."
            }
            return "Bound to \(wearer.displayLabel); freeze adds the wardrobe direction for \(primary) into the action."
        case .automaticCompanion:
            let owner = companionOf ?? group.name
            if isLongTake {
                return "Carried automatically with \(owner) only in the final windows where \(owner) appears; "
                    + "not mentioned directly in the approved prompt."
            }
            return "Carried automatically with \(owner) in this take; not mentioned directly in the action or sound."
        case .definitionOnly:
            if isLongTake {
                return "Appears only in shared prompt definitions, not in the action or sound. Still bundled, and "
                    + "only stays across every window\(longTakeTokens) if final beat prompts written at freeze do "
                    + "not scope it; you can keep it, assign a wearer, or mention \(primary) in Setup."
            }
            return "Appears only in shared prompt definitions, not in the action or sound. Still bundled and retained "
                + "in this take\(clipTokens) without an explicit action job; you can keep it, assign a wearer, or "
                + "mention \(primary) in Setup."
        case .unmentioned:
            if isLongTake {
                return "Not mentioned in the approved shot text. Still bundled, and only stays across every window"
                    + "\(longTakeTokens) if final beat prompts written at freeze do not scope it; you can keep it "
                    + "as ambient context, assign a wearer, or remove it from the shot."
            }
            return "Not mentioned in the approved prompt. Still bundled and retained in this take\(clipTokens) without "
                + "action direction; you can keep it as ambient context, assign a wearer, or remove it from the shot."
        }
    }
}
