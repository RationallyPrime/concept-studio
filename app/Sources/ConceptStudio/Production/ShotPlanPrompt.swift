import PrevisCore
import ShotsMedia

enum ShotStyle: String, CaseIterable, Codable, Sendable {
    case photorealistic = "Photorealistic"
    case eastAsianRealism = "East Asian realism"
    case threeDCG = "3D CG"
    case cinematicCG = "Cinematic CG"

    /// What the Style menu's choice puts in the style field: the keywords the Singularity V2 model card
    /// suggests for that style, verbatim. https://huggingface.co/WarmBloodAban/Minimax-h3_Singularity
    var tag: String {
        switch self {
        case .photorealistic: "photorealistic, natural lighting, realistic textures"
        case .eastAsianRealism: "East Asian realism, realistic East Asian aesthetics, natural lighting"
        case .threeDCG: "3D CG, detailed materials, stylized 3D rendering"
        case .cinematicCG: "cinematic CG, cinematic lighting, film-quality rendering"
        }
    }
}

extension ShotPlan {
    static let emptyShotMessage = "The Shot field is empty."

    /// What H3 reads beside the shot itself: Style, Soundscape and Music.
    var sharedPromptFields: [String] {
        let graph = try? Self.graph(), overrides = generationOverrides
        return ["style", "soundscape", "music"].compactMap { input in
            let address = H3CockpitFieldAddress(node: "35", input: input)
            let value = graph.map { $0.value(at: address, overrides: overrides) } ?? controls[address.fieldID]
            return value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
    }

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
    func renderContext(scene: PrevisScene, shot: Shot, plan: ShotPlan, videoLatentLimit: Int? = nil) throws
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

        let selection = try resolvedRefPackSelection(for: plan.routes)
        guard !selection.records.isEmpty else { return (copy, nil) }

        let bundleMap = try ReferenceAssetSafetensors.previewSceneMap(
            entries: selection.entries, bundleName: "shot", videoLatentLimit: videoLatentLimit
        )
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
                roleAlias: group.roleAlias,
                tags: group.mediaTags,
                mediaKinds: group.entryKinds,
                description: group.description,
                entityIDs: scene.entities.filter { $0.referenceAssetSlug == slug }.map(\.id),
                windowTokens: group.tokens,
                videos: group.role.usesClip ? group.clips?.map { clip in
                    ShotVideoReference(
                        label: clip.tag, use: plan.routes.first { $0.slug == slug }?.videoUse ?? .movement,
                        sourceFrames: clip.sourceFrames, sentFrames: clip.frames.map { min($0, shot.frameCount) },
                        soundReference: bundleMap.groups.filter { $0.slug == slug && $0.role == .audio }
                            .flatMap(\.mediaTags)
                    )
                } : nil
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
        let described = plan.routes.compactMap { route -> ShotWardrobe? in
            guard route.method == .textOnly,
                  let asset = assets.first(where: { $0.slug == route.slug }) else { return nil }
            let words = asset.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty, !prompt.text.contains(words) else { return nil }
            return ShotWardrobe(
                outfitSlug: route.slug, sentence: "\(asset.name): \(words)", unassignedSentence: nil
            )
        }
        return described + plan.routes.compactMap { route -> ShotWardrobe? in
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

    /// Resolves how each active H3 RefPack group participates in the shot's approved prompt using the exact
    /// same RefPack numbering and window context as `freezeTake`.
    func h3ReferenceUsage(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan
    ) throws -> ShotReferenceUsage.Report? {
        guard shot.model == .h3 else { return nil }
        let context = try renderContext(
            scene: scene,
            shot: shot,
            plan: plan,
            videoLatentLimit: FrameGrid.videoLatents(for: shot.frameCount)
        )
        guard let references = context.references, !references.groups.isEmpty else { return nil }
        let prompt = plan.hasShotText(for: shot)
            ? try? plan.renderPrompt(for: shot, sceneRevision: scene.revision)
            : nil
        let assignments: [ShotReferenceUsage.WardrobeAssignment] = plan.routes.compactMap { route in
            guard route.method == .refpack,
                  let wearerSlug = route.wornBy,
                  let wearerAsset = assets.first(where: { $0.slug == wearerSlug }) else { return nil }
            let wearerGroup = references.groups.first { $0.slug == wearerSlug && $0.role == wearerAsset.role }
                ?? references.groups.first { $0.slug == wearerSlug && $0.subjectTag != nil }
            return ShotReferenceUsage.WardrobeAssignment(
                outfitSlug: route.slug,
                wearerSlug: wearerSlug,
                wearerName: wearerAsset.name,
                wearerSubjectTag: wearerGroup?.subjectTag
            )
        }
        return ShotPromptCompiler.referenceUsage(
            prompt: prompt,
            referenceMap: references,
            wardrobeAssignments: assignments,
            isLongTake: plan.recipe(for: shot) == .longTake,
            extraActionTexts: plan.sharedPromptFields
        )
    }
}
