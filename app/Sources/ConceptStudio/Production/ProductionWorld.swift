import ConceptCore
import Foundation
import ShotsMedia

/// Which World a film belongs to, and exactly which version of it the film holds.
///
/// The film keeps its own copy of the World's entries, so it opens, renders and travels as one folder. What it took
/// is remembered here, and that is how a change made in this film or in the World is told apart.
struct WorldPin: Codable, Equatable, Sendable {
    let worldID: UUID
    var name: String
    var version: String
    /// Each entry's fingerprint in that version, by entry ID.
    var entries: [String: String] = [:]
    /// World reference names this film had already given to something else, and the name used here instead.
    var slugs: [String: String] = [:]
    /// RefPacks this film still has from other versions. They aren't changes made here.
    var retained: Set<String> = []
    /// Appearances the World's version doesn't have, kept because this film uses them.
    var retainedAppearances: Set<UUID> = []
    /// The default style in that version.
    var style: ShotStyle?
    /// Where that exact version is on Hugging Face, once it is there.
    var hub: WorldHubCommit?

    /// The World a film gets when it is made. It has the film's name and nothing in it yet.
    static func new(_ film: UUID, name: String) -> Self {
        Self(worldID: film, name: name, version: WorldVersion.contentID(name: name, entries: [:]))
    }

    var isNew: Bool {
        self == .new(worldID, name: name)
    }
}

extension WorldVersion {
    /// Names a version by what is in it.
    func contentID() throws -> String {
        let store = EntryStore(folder: folder)
        return try Self.contentID(name: manifest.name, entries: Dictionary(
            uniqueKeysWithValues: entries.map { try ($0.id.uuidString, store.fingerprint($0)) }
        ), style: manifest.style)
    }

    static func contentID(name: String, entries: [String: String], style: ShotStyle? = nil) -> String {
        let content = entries.sorted { $0.key < $1.key }.map { $0.key + $0.value }.joined(separator: "\n")
            + (style.map { "\nstyle " + $0.rawValue } ?? "")
        return String(digest(Data((name + "\n" + content).utf8)).prefix(40))
    }
}

extension WorldLibrary {
    /// Files the World of a film that was just made, or made before Worlds.
    func start(_ pin: WorldPin) throws {
        guard pin.isNew, world(pin.worldID) == nil else { return }
        let staged = try staging()
        defer { try? FileManager.default.removeItem(at: staged) }
        try AtomicFile.write(
            WorldVersion.data(WorldVersion.Manifest(worldID: pin.worldID, name: pin.name)),
            to: WorldVersion.manifestURL(in: staged)
        )
        try add(staged, as: pin.version, note: "Started with the film")
    }
}

extension WorldLibrary.World {
    /// Nothing has been saved to it yet.
    var isEmpty: Bool {
        versions.count == 1 && versions[0].id == WorldVersion.contentID(name: name, entries: [:])
    }
}

enum WorldMembership: Equatable, Sendable {
    /// Only in this film.
    case own
    case shared
    /// Shared, and changed in this film since.
    case changed
}

/// A folder holding entries and their media: a film, or one World version.
private struct EntryStore {
    let folder: URL
    /// The World's reference names, as used in this folder.
    var slugs: [String: String] = [:]
    var retained: Set<String> = []
    var retainedAppearances: Set<UUID> = []
    private let builds: [String: [ReferenceAssetRecord]]

    init(folder: URL, pin: WorldPin? = nil) {
        self.folder = folder
        slugs = pin?.slugs ?? [:]
        retained = pin?.retained ?? []
        retainedAppearances = pin?.retainedAppearances ?? []
        builds = Dictionary(
            grouping: ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: folder)), by: \.slug
        )
    }

    func local(_ slug: String) -> String {
        slugs[slug] ?? slug
    }

    /// What the World keeps of an entry held here: its own reference names, the chosen voice, and nothing about the
    /// film's auditions or the takes its pictures came from.
    func canon(_ entry: WorldEntry) -> WorldEntry {
        let names = Dictionary(slugs.map { ($0.value, $0.key) }) { first, _ in first }
        return entry.leavingOut(retainedAppearances).mapAppearances { appearance in
            var copy = appearance.renamingSlugs { names[$0] ?? $0 }
            copy.voiceCasting = appearance.voiceCasting?.chosenVoice.map { voice in
                var casting = CharacterVoiceCasting()
                casting.chosenVoice = VoiceChoice(
                    provider: voice.provider, voiceID: voice.voiceID, chosenAt: Date(timeIntervalSinceReferenceDate: 0)
                )
                return casting
            }
            copy.clip = nil
            for index in copy.pictures.indices {
                copy.pictures[index].excerpt = nil
            }
            return copy
        }
    }

    /// Changes when the entry's text, pictures or RefPacks do. Picture files are never rewritten under one name.
    func fingerprint(_ canon: WorldEntry) throws -> String {
        let packs = packs(of: canon).subtracting(retained)
        return try WorldVersion.digest(WorldVersion.data(canon) + Data(packs.sorted().joined(separator: "\n").utf8))
    }

    /// The entry's RefPacks in this folder, under the World's reference names.
    func packs(of canon: WorldEntry) -> Set<String> {
        Set(canon.appearances.flatMap { appearance in
            (builds[local(appearance.slug)] ?? []).filter(\.hasRefPack)
                .map { appearance.slug + "/" + $0.buildDirectory.lastPathComponent }
        })
    }

    /// Runs work that brings RefPacks here. If it fails, the ones that arrived go again, so nothing here looks changed.
    func importing(_ work: () throws -> Void) throws {
        let root = ReferenceAssetCatalog.folder(inProject: folder), files = FileManager.default
        let before = Set(ReferenceAssetCatalog.builds(in: root).map(\.buildDirectory.path))
        do { try work() } catch {
            for build in ReferenceAssetCatalog.builds(in: root) where !before.contains(build.buildDirectory.path) {
                let sources = root.appendingPathComponent(ReferenceAssetPaths.sourcesFolderName)
                    .appendingPathComponent(build.slug).appendingPathComponent(build.buildDirectory.lastPathComponent)
                for directory in [build.buildDirectory, sources] {
                    try? files.removeItem(at: directory)
                    let parent = directory.deletingLastPathComponent()
                    if (try? files.contentsOfDirectory(atPath: parent.path).isEmpty) == true {
                        try? files.removeItem(at: parent)
                    }
                }
            }
            throw error
        }
    }

    /// Copies an entry's files here from another store. A file already here is the same file.
    func receive(_ canon: WorldEntry, from source: EntryStore) throws {
        let files = FileManager.default
        for appearance in canon.appearances {
            for path in appearance.pictures.flatMap({ [$0.original, $0.approvedCut].compactMap(\.self) }) {
                guard let from = ReferenceAssetCatalog.safeRelativeURL(path, base: source.folder),
                      let target = ReferenceAssetCatalog.safeRelativeURL(path, base: folder),
                      files.fileExists(atPath: from.path) else {
                    throw StudioError.message("A picture of “\(appearance.title)” is missing. Add it again.")
                }
                guard !files.fileExists(atPath: target.path) else { continue }
                try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try files.copyItem(at: from, to: target)
                if let receipt = PictureReceipt.read(from) { try receipt.write(beside: target) }
            }
            for adapter in appearance.hubAdapters
                where ReferenceAssetPaths.confinedURL(relativePath: adapter.relativePath, in: folder) == nil {
                guard let file = ReferenceAssetPaths.confinedURL(relativePath: adapter.relativePath, in: source.folder)
                else {
                    throw StudioError.message("An adapter of “\(appearance.title)” is missing. Import it again.")
                }
                try adapter.install(file, into: folder)
            }
            let held = Set((builds[local(appearance.slug)] ?? []).map(\.buildDirectory.lastPathComponent))
            // The library lists the newest first, and a build is filed after the ones it replaced.
            for build in (source.builds[source.local(appearance.slug)] ?? []).reversed()
                where !held.contains(build.buildDirectory.lastPathComponent) {
                try ProjectReferenceLibrary.importBuild(
                    build, from: source.folder, as: local(appearance.slug), into: folder, asAdditionalBuild: true
                )
            }
        }
    }
}

extension ProductionProject {
    /// Where each entry stands against the World version this film holds.
    func worldMembership() throws -> [UUID: WorldMembership] {
        let world = world
        let store = EntryStore(folder: directory, pin: world)
        return try Dictionary(uniqueKeysWithValues: entries.map { entry in
            guard let taken = world.entries[entry.id.uuidString] else { return (entry.id, .own) }
            return try (entry.id, store.fingerprint(store.canon(entry)) == taken ? .shared : .changed)
        })
    }

    /// This film's style isn't the one its World has.
    var styleDiffersFromWorld: Bool {
        chosenStyle != nil && chosenStyle != world.style
    }

    /// Saves the chosen entries, and the film's style if asked, as the World's next version. It moves this film to it.
    mutating func saveToWorld(
        _ ids: Set<UUID>, style: Bool = false, note: String, named name: String? = nil, in library: WorldLibrary
    ) throws {
        try requireWritable()
        try library.start(world)
        var pin = world
        let chosen = entries.filter { ids.contains($0.id) }
        let sendsStyle = style && styleDiffersFromWorld
        guard !chosen.isEmpty || sendsStyle else { throw StudioError.message("Choose what to save to “\(pin.name)”.") }
        guard let latest = library.world(pin.worldID)?.versions.last else { throw Self.missing(pin) }
        guard latest.id == pin.version else {
            throw StudioError.message("“\(pin.name)” has a newer version. Update this film, then save your changes.")
        }
        let base = try library.open(pin.version, of: pin.worldID)
        if let name {
            pin.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pin.name.isEmpty else { throw StudioError.message("Enter a name for the World.") }
        }
        pin.style = sendsStyle ? chosenStyle : base.manifest.style
        try saveWorld(
            entries: entries, materials: materials, pin: write(chosen, over: base, pin: pin, note: note, in: library)
        )
    }

    /// Moves the film to another World. That World's entries arrive beside everything the film already has.
    @discardableResult
    mutating func useWorld(_ id: UUID, version: String, in library: WorldLibrary) throws -> [String] {
        guard world.worldID != id else { throw StudioError.message("This film already uses “\(world.name)”.") }
        let opened = try library.open(version, of: id)
        let pin = WorldPin(worldID: id, name: opened.manifest.name, version: "")
        return try take(opened, version: version, pin: pin, in: library)
    }

    /// Brings in the World's newest version. An entry changed in this film stays as it is here, and its name is
    /// returned. Finished takes keep what they were made with.
    @discardableResult
    mutating func updateFromWorld(in library: WorldLibrary) throws -> [String] {
        let pin = world
        guard let latest = library.world(pin.worldID)?.versions.last else { throw Self.missing(pin) }
        return try take(library.open(latest.id, of: pin.worldID), version: latest.id, pin: pin, in: library)
    }

    /// Moves this film, and no other, to any version of its World. It keeps what was changed here, as an update does.
    @discardableResult
    mutating func useWorldVersion(_ version: String, in library: WorldLibrary) throws -> [String] {
        let pin = world
        return try take(library.open(version, of: pin.worldID), version: version, pin: pin, in: library)
    }

    /// Files this film's own copy of a World whose versions aren't on this Mac, so it can be saved to and shared here.
    mutating func restoreWorld(in library: WorldLibrary) throws {
        try requireWritable()
        guard library.world(world.worldID) == nil else { return }
        let held = entries.filter { world.entries[$0.id.uuidString] != nil }
        guard !held.isEmpty || world.style != nil else { return try library.start(world) }
        let from = world
        try saveWorld(
            entries: entries, materials: materials,
            pin: write(held, over: nil, pin: world, note: "Restored from \(name)", in: library)
        )
        // It still belongs to its dataset, so it can be published there and older versions can be fetched.
        guard let commit = from.hub else { return }
        let link = WorldHubLink(repo: commit.repo, head: commit.commit, commits: [from.version: commit.commit])
        try library.save(link, for: from.worldID)
        try rememberWorldCommit(in: library)
    }

    private static func missing(_ pin: WorldPin) -> StudioError {
        .message("“\(pin.name)” isn’t on this Mac. This film still has its own copy of everything it uses.")
    }

    /// Replaces one entry's changes in this film with the World's own copy of it.
    mutating func undoChanges(to entry: UUID, in library: WorldLibrary) throws {
        let pin = world
        try take(
            library.open(pin.version, of: pin.worldID),
            version: pin.version,
            pin: pin,
            in: library,
            replacing: entry
        )
    }

    @discardableResult
    private mutating func take(
        _ opened: WorldVersion, version: String, pin: WorldPin, in library: WorldLibrary,
        replacing replaced: UUID? = nil
    ) throws -> [String] {
        try requireWritable()
        var pin = pin
        var entries = entries
        var kept: [String] = []
        var arriving: [WorldEntry] = []
        // Whatever this film already has from the World keeps the reference name its shots use.
        for appearance in opened.entries.flatMap(\.appearances) {
            guard let local = assets.first(where: { $0.id == appearance.id })?.slug,
                  local != pin.slugs[appearance.slug] ?? appearance.slug else { continue }
            pin.slugs[appearance.slug] = local
        }
        let world = EntryStore(folder: opened.folder)
        let film = EntryStore(folder: directory, pin: pin)
        var taken: [String: String] = [:]
        for entry in opened.entries {
            let key = entry.id.uuidString
            let fingerprint = try world.fingerprint(world.canon(entry))
            taken[key] = fingerprint
            guard let current = self.entries.first(where: { $0.id == entry.id }) else {
                arriving.append(entry)
                continue
            }
            let here = try film.fingerprint(film.canon(current))
            if here == fingerprint { continue }
            if here == pin.entries[key] || entry.id == replaced {
                arriving.append(entry)
            } else { kept.append(current.name) }
        }

        // A name this film already uses for something else gets a new one here. The shots that use it don't move.
        var used = Dictionary(assets.map { ($0.slug.lowercased(), $0.id) }) { first, _ in first }
        for appearance in arriving.flatMap(\.appearances) where !assets.contains(where: { $0.id == appearance.id }) {
            if used[appearance.slug.lowercased()] != nil {
                pin.slugs[appearance.slug] = ProjectReferenceLibrary.uniqueSlug(
                    for: appearance.slug, in: directory, occupiedSlugs: Array(used.keys)
                )
            }
            used[(pin.slugs[appearance.slug] ?? appearance.slug).lowercased()] = appearance.id
        }

        let target = EntryStore(folder: directory, pin: pin)
        try target.importing {
            for entry in arriving {
                let names = Set(entry.appearances.map(\.slug))
                pin.retained = pin.retained.filter { !names.contains(String($0.prefix { $0 != "/" })) }
                pin.retained.formUnion(target.packs(of: entry).subtracting(world.packs(of: entry)))
                try target.receive(entry, from: world)
                let current = entries.firstIndex { $0.id == entry.id }
                let local = entry.mapAppearances { appearance in
                    var copy = appearance.renamingSlugs(target.local)
                    let old = current.flatMap { entries[$0].appearances.first { $0.id == appearance.id } }
                    copy.voiceCasting = Self.casting(old?.voiceCasting, voice: appearance.voiceCasting?.chosenVoice)
                    copy.clip = old?.clip
                    for index in copy.pictures.indices {
                        copy.pictures[index].excerpt = old?.pictures
                            .first { $0.original == copy.pictures[index].original }?.excerpt
                    }
                    return copy
                }
                guard let current else { entries.append(local); continue }
                let used = entries[current].appearances.filter { appearance in
                    !local.appearances.contains { $0.id == appearance.id } && isUsed(appearance.slug)
                }
                pin.retainedAppearances.subtract(entries[current].appearances.map(\.id))
                pin.retainedAppearances.formUnion(used.map(\.id))
                entries[current] = local.including(used)
            }
            // Like an entry, a style chosen in this film stays, and one its World brought follows the World. The film's
            // own pin says which it is, because a move to another World starts from an empty one.
            let next = opened.manifest.style, follows = chosenStyle == self.world.style
            if !follows, next != nil, next != chosenStyle, pin.worldID == self.world.worldID, next != self.world.style {
                kept.append("The style")
            }
            pin.style = opened.manifest.style
            pin.name = opened.manifest.name
            pin.version = version
            pin.hub = library.world(pin.worldID)?.commit(for: version)
            pin.entries = taken
            try saveWorld(entries: entries, materials: materials, pin: pin, style: follows ? next : chosenStyle)
        }
        return kept
    }

    private func isUsed(_ slug: String) -> Bool {
        scenes.contains { scene in
            scene.entities.contains { $0.referenceAssetSlug == slug }
                || scene.shots.contains { $0.referenceAssetSlugs.contains(slug) }
                || savedSceneCast(scene.id)?.contains { $0.slug == slug } == true
        }
    }

    /// The World says who speaks. The film's auditions and approved reading stay its own.
    private static func casting(_ film: CharacterVoiceCasting?, voice: VoiceChoice?) -> CharacterVoiceCasting? {
        guard film != nil || voice != nil else { return nil }
        var casting = film ?? CharacterVoiceCasting()
        if casting.chosenVoice?.catalogKey != voice?.catalogKey { casting.chosenVoice = voice }
        return casting
    }

    /// Writes a complete version folder, files it and returns the pin that matches it.
    private func write(
        _ chosen: [WorldEntry], over base: WorldVersion?, pin: WorldPin, note: String, in library: WorldLibrary
    ) throws -> WorldPin {
        var pin = pin
        let rest = (base?.entries ?? []).filter { entry in !chosen.contains { $0.id == entry.id } }
        // Everything chosen goes up with the RefPacks it has here.
        let worldNames = Dictionary(pin.slugs.map { ($0.value, $0.key) }) { first, _ in first }
        let slugs = chosen.flatMap(\.appearances).map(\.slug)
        let sent = Set(slugs.map { worldNames[$0] ?? $0 })
        pin.retained = pin.retained.filter { !sent.contains(String($0.prefix { $0 != "/" })) }
        pin.retainedAppearances.subtract(chosen.flatMap(\.appearances).map(\.id))
        let unnamed = slugs.filter { worldNames[$0] == nil }
        var used = Set((rest.flatMap(\.appearances).map(\.slug) + pin.slugs.keys).map { $0.lowercased() })
        for slug in unnamed where used.contains(slug.lowercased()) {
            let others = used.union(unnamed.map { $0.lowercased() })
            let names = (2...).lazy.map { number in
                String(slug.prefix(ReferenceAssetSlug.maxLength - "-\(number)".count)) + "-\(number)"
            }
            guard let name = names.first(where: { !others.contains($0.lowercased()) }) else { continue }
            pin.slugs[name] = slug
            used.insert(name.lowercased())
        }
        let film = EntryStore(folder: directory, pin: pin)
        let canon = chosen.map(film.canon)

        let staged = try library.staging()
        defer { try? FileManager.default.removeItem(at: staged) }
        let empty = EntryStore(folder: staged)
        for entry in canon {
            try empty.receive(entry, from: film)
        }
        if let base {
            let previous = EntryStore(folder: base.folder)
            for entry in rest {
                try empty.receive(entry, from: previous)
            }
        }
        let everything = canon + rest
        let files = FileManager.default
        try files.createDirectory(at: staged.appendingPathComponent("entries"), withIntermediateDirectories: true)
        try AtomicFile.write(
            WorldVersion.data(WorldVersion.Manifest(worldID: pin.worldID, name: pin.name, style: pin.style)),
            to: WorldVersion.manifestURL(in: staged)
        )
        let store = EntryStore(folder: staged)
        pin.entries = [:]
        for entry in everything {
            try AtomicFile.write(WorldVersion.data(entry), to: WorldVersion.entryURL(entry.id, in: staged))
            pin.entries[entry.id.uuidString] = try store.fingerprint(entry)
        }
        pin.version = WorldVersion.contentID(name: pin.name, entries: pin.entries, style: pin.style)
        pin.hub = library.world(pin.worldID)?.commit(for: pin.version)
        try library.add(staged, as: pin.version, note: note)
        return pin
    }
}
