import PrevisCore
import ShotsMedia

enum ShotStyle: String, CaseIterable {
    case photorealistic = "Photorealistic"
    case cgCinematic = "CG Cinematic"
    case threeDCinematic = "3d Cinematic"
    case easternRealism = "Eastern Realism"

    var tag: String {
        switch self {
        case .photorealistic: "Photorealistic live-action, cinematic"
        case .cgCinematic: "Cinematic CG animation"
        case .threeDCinematic: "Cinematic 3D animation"
        case .easternRealism: "East Asian realist live-action cinema"
        }
    }
}

extension ShotPlan {
    static let emptyShotMessage = "The Shot field is empty."

    func shotText(for shot: Shot) -> String {
        writtenShot ?? shot.prompt?.text ?? ""
    }

    func hasShotText(for shot: Shot) -> Bool {
        !shotText(for: shot).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func renderPrompt(for shot: Shot, sceneRevision: Int = 0) throws -> ShotPrompt {
        guard hasShotText(for: shot) else { throw StudioError.message(Self.emptyShotMessage) }
        if writtenShot == nil, let draft = shot.prompt { return draft }
        let text = shotText(for: shot)
        return ShotPrompt(
            sections: ShotPromptCompiler.referenceSections(in: text), text: text,
            sceneRevision: sceneRevision, writtenBy: "user"
        )
    }
}

extension ProductionProject {
    /// Planning entity bindings identify participants. The production route decides which of them
    /// actually own a picture socket, contribute words, or condition the model with a named build.
    func renderContext(scene: PrevisScene, shot: Shot, plan: ShotPlan) throws
        -> (scene: PrevisScene, references: ShotReferenceMap?) {
        guard let index = scene.shots.firstIndex(where: { $0.id == shot.id }) else {
            throw StudioError.message("Choose a shot in this scene.")
        }
        var copy = scene
        let referenceSlugs = Set(plan.routes.filter { $0.method == .reference }.map(\.slug))
        for index in copy.entities.indices {
            if let slug = copy.entities[index].referenceAssetSlug, !referenceSlugs.contains(slug) {
                copy.entities[index].referenceAssetSlug = nil
            }
        }
        copy.shots[index].referenceAssetSlugs.removeAll { !referenceSlugs.contains($0) }
        var numbering = ReferenceGroupNumbering()
        var groups: [ShotReferenceMap.Group] = []
        var descriptions: [String] = []
        for route in plan.routes {
            guard let asset = assets.first(where: { $0.slug == route.slug }) else { continue }
            switch route.method {
            case .text: descriptions.append(route.description)
            case .adapter: break
            case .reference:
                if let path = route.setPath {
                    let set = try referenceSet(at: path)
                    for member in set.groups {
                        let number = numbering.next(role: member.role, entries: member.entryKinds)
                        groups.append(ShotReferenceMap.Group(
                            slug: asset.slug, name: member.name, role: member.role, roleID: number.roleID,
                            subjectID: number.subjectID, subjectTag: number.subjectID.map { "<Subject \($0)>" },
                            tags: number.tags, mediaKinds: member.entryKinds, description: member.name
                        ))
                    }
                } else if let build = route.buildID {
                    guard let record = referenceBuilds(slug: route.slug).first(where: {
                        $0.buildDirectory.lastPathComponent == build
                    }) else { throw StudioError.message("Restore \(asset.name)'s selected RefMod build \(build).") }
                    // A RefMod patches the model. Only pictures occupy native picture-tag positions.
                    descriptions.append(record.description)
                } else if route.pictureID != nil {
                    let number = numbering.next(role: asset.role, entries: [.image])
                    groups.append(ShotReferenceMap.Group(
                        slug: asset.slug, name: asset.name, role: asset.role,
                        roleID: number.roleID, subjectID: number.subjectID,
                        subjectTag: number.subjectID.map { "<Subject \($0)>" }, tags: number.tags,
                        mediaKinds: [.image], description: asset.description,
                        entityIDs: scene.entities.filter { $0.referenceAssetSlug == asset.slug }.map(\.id)
                    ))
                }
            }
        }
        copy.shots[index].notes.description = ([shot.notes.description] + descriptions)
            .filter { !$0.isEmpty }.joined(separator: "\n")
        let map = groups.isEmpty ? nil : ShotReferenceMap(
            groups: groups,
            pictureCount: numbering.mediaCounts[.image] ?? 0,
            videoCount: numbering.mediaCounts[.video] ?? 0,
            audioCount: numbering.mediaCounts[.audio] ?? 0,
            allowRawPromptRequired: true
        )
        return (copy, map)
    }
}

/// The shot plan owns the relationship. Resolve its words against the very same numbered
/// groups as the submitted picture sockets and RefPacks, after all routes have been numbered.
struct ShotWardrobe {
    let outfitSlug: String
    let sentence: String
    let unassignedSentence: String?
}

extension ProductionProject {
    func wardrobe(for plan: ShotPlan, prompt: ShotPrompt, references: ShotReferenceMap?) -> [ShotWardrobe] {
        let groups = references?.groups ?? []
        func group(for asset: ProductionAsset) -> ShotReferenceMap.Group? {
            let matches = groups.filter { $0.slug == asset.slug && $0.role == asset.role }
            return matches.count == 1 ? matches[0] : matches.first { $0.name == asset.name || $0.name == asset.slug }
        }
        let definitions = prompt.sections.first { $0.key == "subject_definitions" }?.text ?? ""
        return plan.routes.compactMap { route -> ShotWardrobe? in
            guard let wearer = route.wornBy,
                  let character = assets.first(where: { $0.slug == wearer }),
                  let outfit = assets.first(where: { $0.slug == route.slug }) else { return nil }
            let tag = group(for: character)?.subjectTag
            // Freeform Shot text has no subject definitions. Refer to its cast by name.
            let who = tag.flatMap { definitions.contains($0) ? $0 : nil } ?? character.name
            if route.method == .reference, let tags = group(for: outfit)?.tags, !tags.isEmpty {
                return ShotWardrobe(
                    outfitSlug: route.slug,
                    sentence: ShotPromptCompiler.outfitReference(tags: tags, wearer: who),
                    unassignedSentence: ShotPromptCompiler.outfitReference(tags: tags)
                )
            }
            let detail = route.method == .text ? ": " + route.description : "."
            return ShotWardrobe(
                outfitSlug: route.slug,
                sentence: "\(who) wears \(outfit.name)" + detail,
                unassignedSentence: nil
            )
        }
    }
}
