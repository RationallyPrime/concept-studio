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
    /// Planning entity bindings identify participants. Each RefPack route contributes its exact
    /// post-bundle native tags and captioner-written RefPack text automatically.
    func renderContext(scene: PrevisScene, shot: Shot, plan: ShotPlan) throws
        -> (scene: PrevisScene, references: ShotReferenceMap?) {
        guard let index = scene.shots.firstIndex(where: { $0.id == shot.id }) else {
            throw StudioError.message("Choose a shot in this scene.")
        }
        var copy = scene
        let refPackSlugs = Set(plan.routes.filter { $0.method == .refpack }.map(\.slug))
        for entityIndex in copy.entities.indices {
            if let slug = copy.entities[entityIndex].referenceAssetSlug, !refPackSlugs.contains(slug) {
                copy.entities[entityIndex].referenceAssetSlug = nil
            }
        }
        copy.shots[index].referenceAssetSlugs.removeAll { !refPackSlugs.contains($0) }

        var refPackRecords: [ReferenceAssetRecord] = []
        var descriptions: [String: String] = [:]
        for route in plan.routes where route.method == .refpack {
            guard let asset = assets.first(where: { $0.slug == route.slug }) else { continue }
            let record = try refPackRecord(for: route, asset: asset)
            refPackRecords.append(record)
            descriptions[asset.slug] = refPackDescription(for: asset, record: record)
        }
        guard !refPackRecords.isEmpty else { return (copy, nil) }

        let entries = ReferenceAssetSafetensors.bundleInputs(for: refPackRecords, descriptions: descriptions)
        let bundleMap = try ReferenceAssetSafetensors.previewSceneMap(entries: entries, bundleName: "shot")
        let groups: [ShotReferenceMap.Group] = bundleMap.groups.map { group in
            let slug = group.slug ?? group.name
            let assetName = assets.first { $0.slug == slug }?.name ?? group.name
            return ShotReferenceMap.Group(
                slug: slug,
                name: assetName,
                role: group.role,
                roleID: group.roleID,
                subjectID: group.subjectID,
                subjectTag: group.subjectID.map { "<Subject \($0)>" },
                tags: group.mediaTags,
                mediaKinds: group.entryKinds,
                description: group.description,
                entityIDs: scene.entities.filter { $0.referenceAssetSlug == slug }.map(\.id)
            )
        }
        let allKinds = groups.flatMap(\.mediaKinds)
        let map = ShotReferenceMap(
            groups: groups,
            pictureCount: allKinds.count { $0 == .image },
            videoCount: allKinds.count { $0 == .video },
            audioCount: allKinds.count { $0 == .audio },
            allowRawPromptRequired: true
        )
        return (copy, map)
    }
}

/// The shot plan owns the relationship. Resolve its words against the very same numbered
/// RefPack groups as the auto-bundled `.references.safetensors` set.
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
            let who = tag.flatMap { definitions.isEmpty || definitions.contains($0) ? $0 : nil } ?? character.name
            if route.method == .refpack, let tags = group(for: outfit)?.tags, !tags.isEmpty {
                return ShotWardrobe(
                    outfitSlug: route.slug,
                    sentence: ShotPromptCompiler.outfitReference(tags: tags, wearer: who),
                    unassignedSentence: ShotPromptCompiler.outfitReference(tags: tags)
                )
            }
            return ShotWardrobe(
                outfitSlug: route.slug,
                sentence: "\(who) wears \(outfit.name).",
                unassignedSentence: nil
            )
        }
    }
}
