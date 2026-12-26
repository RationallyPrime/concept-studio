import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// One appearance in a scene or a shot. An outfit belongs to nobody until it is here with whoever wears it.
struct SceneCastMember: Codable, Equatable, Sendable {
    var slug: String
    var wornBy: String?
}

extension ShotPlan {
    var cast: [SceneCastMember] {
        routes.map { SceneCastMember(slug: $0.slug, wornBy: $0.wornBy) }
    }
}

extension ProductionProject {
    static let sceneCastFile = "cast.json"

    /// The scene's characters, locations and artifacts, and who wears which outfit. New shots start with it.
    func sceneCast(_ scene: SceneID) -> [SceneCastMember] {
        let known = (savedSceneCast(scene) ?? []).filter { member in assets.contains { $0.slug == member.slug } }
        return known.map { member in
            var member = member
            if !known.contains(where: { $0.slug == member.wornBy }) { member.wornBy = nil }
            return member
        }
    }

    /// Nil until someone chooses a cast for the scene. It sits beside the scene's shots.
    func savedSceneCast(_ scene: SceneID) -> [SceneCastMember]? {
        try? JSONDecoder().decode([SceneCastMember].self, from: Data(contentsOf: castURL(scene)))
    }

    private func castURL(_ scene: SceneID) -> URL {
        shotsURL(for: scene).deletingLastPathComponent().appendingPathComponent(Self.sceneCastFile)
    }

    private func saveSceneCast(_ cast: [SceneCastMember]?, for scene: SceneID) throws {
        try requireWritableScene(scene)
        guard let cast else {
            if savedSceneCast(scene) != nil { try FileManager.default.removeItem(at: castURL(scene)) }
            return
        }
        try AtomicFile.write(JSONEncoder().encode(cast), to: castURL(scene))
    }

    /// Who and what another scene can start with: this scene's cast, or what its shots use when nobody has chosen one.
    func castToReuse(from scene: PrevisScene) -> [SceneCastMember] {
        if savedSceneCast(scene.id) != nil { return sceneCast(scene.id) }
        let shots = scene.shots.compactMap { try? plan(sceneID: scene.id, shot: $0, scene: scene).cast }
        var cast: [SceneCastMember] = []
        // Shots can show the same person in different appearances. The first one stands for all of them.
        var chosen: [String: String] = [:]
        for member in shots.joined() where chosen[member.slug] == nil {
            guard assets.contains(where: { $0.slug == member.slug }) else { continue }
            for look in [member.slug] + appearances(besides: member.slug).map(\.slug) {
                chosen[look] = member.slug
            }
            cast.append(SceneCastMember(slug: member.slug))
        }
        // The first outfit someone wears in the scene is the one they keep.
        for member in shots.joined() {
            guard let wearer = member.wornBy.flatMap({ chosen[$0] }),
                  let index = cast.firstIndex(where: { $0.slug == chosen[member.slug] }), cast[index].wornBy == nil,
                  !cast.contains(where: { $0.wornBy == wearer }) else { continue }
            cast[index].wornBy = wearer
        }
        return cast
    }

    /// The other appearances this one can be swapped for.
    func appearances(besides slug: String) -> [ProductionAsset] {
        guard let asset = assets.first(where: { $0.slug == slug }) else { return [] }
        return (entry(of: asset)?.appearances ?? []).filter { $0.slug != slug }
    }

    /// Replaces one appearance with another of the same person, place or thing. Their outfit stays on.
    func swapping(_ slug: String, for next: String, in cast: [SceneCastMember]) -> [SceneCastMember] {
        cast.map { member in
            SceneCastMember(
                slug: member.slug == slug ? next : member.slug, wornBy: member.wornBy == slug ? next : member.wornBy
            )
        }
    }

    /// The shot's cast with everything the scene has in it. Anything only this shot has stays.
    func cast(_ own: [SceneCastMember], bringingIn scene: [SceneCastMember]) -> [SceneCastMember] {
        var result = own
        for member in scene where !result.contains(where: { $0.slug == member.slug }) {
            let others = appearances(besides: member.slug).map(\.slug)
            if let old = result.first(where: { others.contains($0.slug) }) {
                result = swapping(old.slug, for: member.slug, in: result)
            } else { result.append(member) }
        }
        return dressed(result, like: scene)
    }

    /// What a shot's cast becomes when the scene's changes. A shot with exactly the scene's cast follows it. Any other
    /// shot changes only where it had the same appearance, or the same outfit on the same person.
    func cast(
        _ own: [SceneCastMember], following new: [SceneCastMember], from old: [SceneCastMember]
    ) -> [SceneCastMember] {
        let key = { (cast: [SceneCastMember]) in Set(cast.map { $0.slug + "\n" + ($0.wornBy ?? "") }) }
        if !own.isEmpty, key(own) == key(old) { return new }
        var result = own
        var before: [String: String] = [:]
        for member in old where !new.contains(where: { $0.slug == member.slug }) {
            let others = appearances(besides: member.slug).map(\.slug)
            guard let next = new.first(where: { others.contains($0.slug) })?.slug,
                  !old.contains(where: { $0.slug == next }),
                  !result.contains(where: { $0.slug == next }) else { continue }
            result = swapping(member.slug, for: next, in: result)
            before[next] = member.slug
        }
        let changed = new.filter { member in
            guard let index = result.firstIndex(where: { $0.slug == member.slug }) else { return false }
            let wearer = old.first { $0.slug == before[member.slug] ?? member.slug }?.wornBy
            return own.indices.contains(index) && own[index].wornBy == wearer
                && (member.wornBy == nil || result.contains { $0.slug == member.wornBy })
        }
        return dressed(result, like: changed)
    }

    /// Puts each outfit on its wearer. A person wears one outfit, so it takes the place of the one they had.
    private func dressed(_ cast: [SceneCastMember], like members: [SceneCastMember]) -> [SceneCastMember] {
        var result = cast
        for member in members {
            for index in result.indices where result[index].slug != member.slug
                && result[index].wornBy != nil && result[index].wornBy == member.wornBy {
                result[index].wornBy = nil
            }
            if let index = result.firstIndex(where: { $0.slug == member.slug }) { result[index].wornBy = member.wornBy }
        }
        return result
    }

    /// Saves the scene's cast and brings its shots along. It returns the names of the shots that had to stay as they
    /// were, because the blocking or the shot's text depends on what they use.
    @MainActor
    func changeSceneCast(
        _ new: [SceneCastMember],
        for scene: SceneID,
        in store: ShotsStore
    ) throws -> [String] {
        guard !store.isReadOnly else { throw ShotsEditingError.readOnly }
        guard let current = store.document.scenes.first(where: { $0.id == scene }) else {
            throw ShotsEditingError.missing("scene")
        }
        let saved = savedSceneCast(scene), old = sceneCast(scene)
        var recasts: [Recast] = []
        var kept: [String] = []
        for shot in current.shots {
            let plan = try plan(sceneID: scene, shot: shot, scene: current), own = plan.cast
            let next = cast(own, following: new, from: old)
            if next != own {
                do {
                    try recasts.append(recast(shot, to: next, in: current))
                    continue
                } catch { kept.append(shot.name) }
            }
            // A shot nobody has opened reads its wearers from the scene. Written down, it stays as it is.
            try savePlan(plan, sceneID: scene, shotID: shot.id)
        }
        try apply(recasts, in: current, store: store, sceneCast: (saved, new))
        return kept
    }

    /// Changes what one shot uses, and who wears what in it. Other shots stay as they are.
    @MainActor
    func recast(_ shot: Shot, to cast: [SceneCastMember], in store: ShotsStore) throws {
        guard !store.isReadOnly else { throw ShotsEditingError.readOnly }
        guard let scene = store.currentScene,
              scene.shots.contains(shot) else { throw ShotsEditingError.missing("shot") }
        try apply([recast(shot, to: cast, in: scene)], in: scene, store: store)
    }

    private func recast(_ shot: Shot, to cast: [SceneCastMember], in scene: PrevisScene) throws -> Recast {
        let before = try plan(sceneID: scene.id, shot: shot, scene: scene)
        var after = before
        var swaps: [String: String] = [:]
        for slug in before.routes.map(\.slug) where !cast.contains(where: { $0.slug == slug }) {
            if let entity = scene.entities.first(where: { $0.referenceAssetSlug == slug }) {
                throw StudioError
                    .message("\(entity.name) uses this in Blockout. Clear its Reference asset there first.")
            }
            let others = appearances(besides: slug).map(\.slug)
            swaps[slug] = cast.first { member in
                others.contains(member.slug) && !before.routes.contains { $0.slug == member.slug }
            }?.slug
        }
        after.routes = before.routes.compactMap { route in
            if cast.contains(where: { $0.slug == route.slug }) { return route }
            return swaps[route.slug].map { defaultRoute(for: $0, model: shot.model) }
        }
        for member in cast where !after.routes.contains(where: { $0.slug == member.slug }) {
            after.routes.append(defaultRoute(for: member.slug, model: shot.model))
        }
        after.routes = after.routes.map { route in
            let wearer = cast.first { $0.slug == route.slug }?.wornBy
            return route.worn(by: cast.contains { $0.slug == wearer } ? wearer : nil)
        }
        try requireSameTags(from: before, to: after, renamed: swaps, scene: scene, shot: shot)
        let linked = Set(scene.entities.compactMap(\.referenceAssetSlug)).subtracting(shot.referenceAssetSlugs)
        return Recast(
            shot: shot.id, slugs: after.routes.map(\.slug).filter { !linked.contains($0) },
            before: before.routes, after: after.routes, swaps: swaps
        )
    }

    /// One edit for all of them, so one undo puts every shot back with the same reference settings, and the scene's own
    /// cast with them.
    @MainActor
    private func apply(
        _ recasts: [Recast], in scene: PrevisScene, store: ShotsStore,
        sceneCast: (old: [SceneCastMember]?, new: [SceneCastMember])? = nil
    ) throws {
        let folder = directory, sceneID = scene.id
        var replaced: [ShotID: ShotPlan] = [:]
        do {
            try store.performWithPlans(
                recasts.map { .setShotReferenceAssets($0.shot, $0.slugs) },
                beforeCommit: {
                    replaced = try save(recasts, in: scene, undo: false)
                    if let sceneCast { try saveSceneCast(sceneCast.new, for: sceneID) }
                },
                restorePlan: { document, undo in
                    guard let scene = document.scenes.first(where: { $0.id == sceneID }) else {
                        throw ShotsEditingError.missing("scene")
                    }
                    let project = try ProductionProject.open(at: folder)
                    try project.requireWritableScene(sceneID)
                    let replaced = try project.save(recasts, in: scene, undo: undo)
                    guard let sceneCast else { return }
                    do {
                        try project.saveSceneCast(undo ? sceneCast.old : sceneCast.new, for: sceneID)
                    } catch {
                        project.putBack(replaced, in: sceneID)
                        throw error
                    }
                }
            )
        } catch {
            // The shots weren't saved, so their plans go back too.
            putBack(replaced, in: sceneID)
            if let sceneCast { try? saveSceneCast(sceneCast.old, for: sceneID) }
            throw error
        }
    }

    /// Only the references change. If one plan can't be saved, the ones already written go back. It returns the plans
    /// it replaced.
    private func save(_ recasts: [Recast], in scene: PrevisScene, undo: Bool) throws -> [ShotID: ShotPlan] {
        var written: [ShotID: ShotPlan] = [:]
        do {
            for recast in recasts {
                guard let shot = scene.shots.first(where: { $0.id == recast.shot }) else {
                    throw ShotsEditingError.missing("shot")
                }
                let current = try plan(sceneID: scene.id, shot: shot, scene: scene)
                var changed = current
                changed.routes = recast.routes(from: current.routes, undo: undo)
                // The text may have changed since the edit this takes off or puts back.
                try requireSameTags(
                    from: current, to: changed, renamed: recast.renamed(undo: undo), scene: scene, shot: shot
                )
                try savePlan(changed, sceneID: scene.id, shotID: shot.id)
                written[shot.id] = current
            }
        } catch {
            putBack(written, in: scene.id)
            throw error
        }
        return written
    }

    private func putBack(_ plans: [ShotID: ShotPlan], in scene: SceneID) {
        for (shot, plan) in plans {
            try? savePlan(plan, sceneID: scene, shotID: shot)
        }
    }

    /// Text that names a picture by its tag must keep meaning that picture.
    private func requireSameTags(
        from before: ShotPlan, to after: ShotPlan, renamed: [String: String], scene: PrevisScene, shot: Shot
    ) throws {
        let text = [before.shotText(for: shot)] + (shot.model == .h3 ? before.sharedPromptFields : [])
        let tags = ShotPromptCompiler.nativeTags(in: text.joined(separator: "\n"))
        guard !tags.isEmpty else { return }
        let old = try renderContext(scene: scene, shot: shot, plan: before).references
        let new = try renderContext(scene: scene, shot: shot, plan: after).references
        for tag in tags {
            func owner(in map: ShotReferenceMap?) -> (slug: String?, index: Int?) {
                let group = map?.groups.first { $0.subjectTag == tag || $0.tags.contains(tag) }
                return (group?.slug, group?.tags.firstIndex(of: tag))
            }
            let was = owner(in: old), now = owner(in: new)
            guard was.slug.map({ renamed[$0] ?? $0 }) == now.slug, was.index == now.index else {
                throw StudioError.message("This would change what \(tag) points to. Edit that tag in the shot first.")
            }
        }
    }
}

/// One shot's references before and after a change of cast.
private struct Recast {
    let shot: ShotID
    let slugs: [String]
    let before: [ShotRoute]
    let after: [ShotRoute]
    let swaps: [String: String]

    func renamed(undo: Bool) -> [String: String] {
        undo ? Dictionary(swaps.map { ($0.value, $0.key) }) { first, _ in first } : swaps
    }

    /// Takes the change on or off. What it didn't touch keeps the settings it has now.
    func routes(from current: [ShotRoute], undo: Bool) -> [ShotRoute] {
        let old = undo ? after : before, new = undo ? before : after
        let kept = new.map { route in
            guard let now = current.first(where: { $0.slug == route.slug }),
                  let was = old.first(where: { $0.slug == route.slug }) else { return route }
            return was.wornBy == route.wornBy ? now : now.worn(by: route.wornBy)
        }
        let others = current.filter { route in !(old + new).contains { $0.slug == route.slug } }
        return kept + others
    }
}
