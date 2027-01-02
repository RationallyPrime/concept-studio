import ConceptCore
import Foundation

enum StudioStep: Int, CaseIterable, Identifiable, Codable {
    case images, concepts, mapping, captioning, review, publish, pods, training, monitor

    var id: Int {
        rawValue
    }

    var title: String {
        [
            "Images",
            "Concepts",
            "Mapping",
            "Captioning",
            "Review",
            "Publish",
            "Cloud GPU",
            "Training",
            "Monitor",
        ][rawValue]
    }

    var explanation: String {
        [
            "Import and curate the images or clips used for training.",
            "Define each concept, its category and the trigger used in captions.",
            "Locate the subject each concept applies to in each training sample.",
            "Generate descriptions with your chosen captioning provider.",
            "Inspect and edit captions, then protect the ones you finish.",
            "Upload included media and saved captions for training.",
            "Choose, rent and manage training hardware and its cost.",
            "Configure and start a training run.",
            "Inspect training progress, results and saved runs.",
        ][rawValue]
    }

    var symbol: String {
        [
            "photo.on.rectangle",
            "sparkles",
            "person.crop.rectangle",
            "text.bubble",
            "checkmark.bubble",
            "arrow.up.doc",
            "server.rack",
            "play.circle",
            "chart.xyaxis.line",
        ][rawValue]
    }
}

struct ProjectImage: Identifiable {
    let url: URL
    var id: String {
        url.lastPathComponent
    }

    var caption = ""
    var status: SampleStatus?
    var notes: [String] = []
    var isFinal = false
    /// The caption came from a dataset without a response record of its own. It is kept as a model
    /// caption (`source: model`), so overwrite may replace it unless the user protects it as final.
    var isImported = false

    static let importedCaptioner = "imported"

    static func isImported(_ record: ResponseRecord?) -> Bool {
        guard let record else { return false }
        return !record.isHumanFinal && record.captioner.requested == importedCaptioner
    }

    static func isImported(_ record: ResponseRecord?, caption: String) -> Bool {
        if let record { return isImported(record) }
        return !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var captionState: CaptionState {
        if isFinal { return .final }
        guard !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return status.map(CaptionState.outcome) ?? .ready
        }
        if isImported || status == nil {
            if let status, status != .written { return .importedOutcome(status) }
            return .imported
        }
        if let status, status != .written { return .outcome(status) }
        return .captioned
    }
}

enum CaptionState: Equatable {
    case ready, captioned, imported, final
    case outcome(SampleStatus), importedOutcome(SampleStatus)

    var needsAttention: Bool {
        switch self {
        case let .outcome(status), let .importedOutcome(status): status != .written && status != .skipped
        default: false
        }
    }

    var label: String {
        switch self {
        case .ready: "Ready"
        case .captioned: "Captioned"
        case .imported: "Imported"
        case .final: "Final · protected"
        case let .outcome(status):
            Self.statusLabel(status)
        case let .importedOutcome(status): Self.statusLabel(status) + " · Imported"
        }
    }

    var symbol: String {
        switch self {
        case .ready: "circle"
        case .captioned: "checkmark.circle"
        case .imported: "tray.and.arrow.down"
        case .final: "lock.fill"
        case let .outcome(status):
            Self.statusSymbol(status)
        case let .importedOutcome(status): Self.statusSymbol(status)
        }
    }

    private static func statusLabel(_ status: SampleStatus) -> String {
        switch status {
        case .written: "Written"
        case .skipped: "Skipped"
        case .needsMapping: "Needs mapping"
        case .unusable: "Unusable"
        case .rejected: "Rejected"
        case .failed: "Failed"
        }
    }

    private static func statusSymbol(_ status: SampleStatus) -> String {
        switch status {
        case .written: "checkmark.circle"
        case .skipped: "arrow.right.circle"
        case .needsMapping: "person.crop.rectangle"
        case .unusable: "exclamationmark.triangle"
        case .rejected: "hand.raised"
        case .failed: "exclamationmark.circle"
        }
    }
}

struct StudioProject {
    /// Folder (inside the project) that holds the project's own copy of a custom skill.
    static let skillFolderName = "skill"

    let directory: URL
    var job: Job
    var images: [ProjectImage]
    var excludedImages: [ProjectImage] = []
    var mediaState = ProjectMediaState()
    var curationUndo: [CurationUndo] = []

    var allMedia: [ProjectImage] {
        (images + excludedImages).sorted { $0.id < $1.id }
    }

    var imagesDirectory: URL {
        directory.appendingPathComponent("images", isDirectory: true)
    }

    var jobURL: URL {
        directory.appendingPathComponent("job.yaml")
    }

    var skillFolder: URL {
        directory.appendingPathComponent(Self.skillFolderName, isDirectory: true)
    }

    static func create(at directory: URL) throws -> StudioProject {
        let images = directory.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let project = try StudioProject(
            directory: directory,
            job: Job(profile: ModelTable.shared.newProjectProfile, concepts: []),
            images: []
        )
        guard !FileManager.default.fileExists(atPath: project.jobURL.path) else {
            throw StudioError.message("This folder already contains a project. Choose Open project to continue it.")
        }
        try project.save()
        return project
    }

    static func open(at directory: URL) async throws -> StudioProject {
        let job = try Job.load(contentsOf: directory.appendingPathComponent("job.yaml"))
        let images = try await loadImages(in: directory.appendingPathComponent("images"))
        var project = StudioProject(directory: directory, job: job, images: images)
        var changed = false
        for image in images {
            let previous = project.job.mapping(for: image.id)
            let mapping = project.job.mappingIncludingWholeTargets(previous)
            if previous != mapping {
                try project.job.setMapping(mapping, for: image.id)
                changed = true
            }
        }
        if changed { try project.job.save(to: project.jobURL) }
        project.mediaState = ProjectMediaState.load(in: directory)
        if FileManager.default.fileExists(atPath: project.excludedDirectory.path) {
            project.excludedImages = try await loadImages(in: project.excludedDirectory)
        }
        return project
    }

    static func loadImages(in directory: URL) async throws -> [ProjectImage] {
        let source = try LocalFolderSource(directory: directory)
        let sink = try SidecarSink(directory: source.directory)
        var images: [ProjectImage] = []
        for url in source.files {
            let id = url.lastPathComponent
            let record = try await sink.record(id)
            let caption = (try? String(contentsOf: sink.captionURL(for: id), encoding: .utf8)) ?? ""
            images.append(ProjectImage(
                url: url,
                caption: caption,
                status: record?.status,
                isFinal: record?.isHumanFinal ?? false,
                isImported: ProjectImage.isImported(record, caption: caption)
            ))
        }
        return images
    }

    func save() throws {
        try job.save(to: jobURL)
        try mediaState.save(in: directory)
    }

    /// Write job.yaml only when `updated` differs from what the project already holds.
    /// Returns whether anything was written.
    @discardableResult
    mutating func update(job updated: Job) throws -> Bool {
        guard updated != job else { return false }
        job = updated
        try save()
        return true
    }

    // MARK: Skill

    /// The skill name written into records: the bundled skill's name, or the project skill's folder.
    var skillName: String {
        guard let skill = job.skill else { return Skills.defaultSkillName }
        return URL(fileURLWithPath: skill).lastPathComponent
    }

    /// The project's skill folder: a relative `skill:` resolves against the project directory (the
    /// CLI resolves it against the directory it runs in, which is the project folder); nil for the
    /// bundled skill.
    var skillURL: URL? {
        guard let skill = job.skill else { return nil }
        if skill.hasPrefix("/") || skill.hasPrefix("~") {
            return URL(fileURLWithPath: (skill as NSString).expandingTildeInPath, isDirectory: true)
        }
        return directory.appendingPathComponent(skill, isDirectory: true).standardizedFileURL
    }

    /// True when job.yaml points at a skill outside the project folder, the layout before custom
    /// skills were copied in. The sandbox cannot read such a folder without the user choosing it.
    var skillIsOutsideProject: Bool {
        guard let url = skillURL else { return false }
        return !url.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/")
    }

    /// Copy a user-chosen skill into `<project>/skill/<name>/` and point job.yaml at it with a path
    /// relative to the project (`./skill/<name>`), so the project and its published job file carry
    /// the skill with them. The folder is named after the skill because the Agent Skills spec
    /// requires the directory name to match the skill's `name`. Any earlier copy is replaced.
    /// The caller must already have access to `source` (it comes from an open panel).
    @discardableResult
    mutating func adoptSkill(from source: URL) throws -> Skill {
        let chosen = try Skills.load(source)
        let destination = skillFolder.appendingPathComponent(chosen.name, isDirectory: true)
        let relative = "./\(Self.skillFolderName)/\(chosen.name)"
        if source.standardizedFileURL.resolvingSymlinksInPath().path
            == destination.standardizedFileURL.resolvingSymlinksInPath().path {
            try selectSkill(chosen, relativePath: relative)
            return chosen
        }
        let manager = FileManager.default
        let staging = ProjectAppState.folder(in: directory)
            .appendingPathComponent("skill-\(UUID().uuidString)", isDirectory: true)
        let staged = staging.appendingPathComponent(chosen.name, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: source, to: staged)
        let copied = try Skills.load(staged) // the copy must load on its own, before replacing anything
        if manager.fileExists(atPath: skillFolder.path) { try manager.removeItem(at: skillFolder) }
        try manager.createDirectory(at: skillFolder, withIntermediateDirectories: true)
        try manager.moveItem(at: staged, to: destination)
        try selectSkill(copied, relativePath: relative)
        return try Skills.load(destination)
    }

    /// Go back to the bundled skill: job.yaml gets no `skill` key and the project's copy is removed.
    mutating func useBundledSkill() throws {
        job.skill = nil
        try save()
        if FileManager.default.fileExists(atPath: skillFolder.path) {
            try FileManager.default.removeItem(at: skillFolder)
        }
    }

    private mutating func selectSkill(_ skill: Skill, relativePath: String) throws {
        job.skill = relativePath
        let profiles = skill.profiles()
        if !profiles.contains(job.profile), let first = profiles.first { job.profile = first }
        try save()
    }

    func referenceURL(for trigger: String) -> URL {
        let name = trigger.utf8.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("references", isDirectory: true).appendingPathComponent(name + ".png")
    }

    mutating func apply(_ outcome: Outcome) {
        guard let index = images.firstIndex(where: { $0.id == outcome.sampleID }) else { return }
        images[index].status = outcome.status
        images[index].notes = outcome.notes
        if let caption = outcome.caption { images[index].caption = caption }
        if let record = outcome.record {
            images[index].isFinal = record.isHumanFinal
            images[index].isImported = ProjectImage.isImported(record)
        }
    }

    mutating func saveCaption(id: String, text: String, final: Bool) async throws {
        try await Self.writeCaption(
            id: id, text: text, final: final, imagesDirectory: imagesDirectory, skill: skillName, profile: job.profile
        )
        applySavedCaption(id: id, text: text, final: final)
    }

    /// Write a caption sidecar and its response record without holding a copy of the project
    /// across the await, so a caption run's results that arrive meanwhile are not lost. Refused with
    /// `CaptionConflict` when a `version` is given and the saved caption is no longer that one.
    static func writeCaption(
        id: String, text: String, final: Bool, imagesDirectory: URL, skill: String, profile: String,
        basedOn version: String? = nil, by app: String? = nil
    ) async throws {
        let sink = try SidecarSink(directory: imagesDirectory)
        var record = try await sink.record(id) ?? ResponseRecord(
            sampleID: id, status: .written, skill: skill, profile: profile,
            captioner: ModelNames(requested: "human"), critic: nil
        )
        record.status = .written
        record.source = final ? "human" : "model"
        // A connected app wrote these words, so the record says so and not which model wrote the old ones.
        if let app { record.captioner = ModelNames(requested: app) }
        record.caption = Caption(caption: text)
        guard try await sink.write(id, caption: text, record: record, over: version) else {
            throw CaptionConflict(id: id, current: sink.saved(id))
        }
        OutsideEdit.announceCaptions(in: imagesDirectory)
    }

    mutating func applySavedCaption(id: String, text: String, final: Bool) {
        if let index = images.firstIndex(where: { $0.id == id }) {
            Self.applyCaption(to: &images[index], text: text, final: final)
        } else if let index = excludedImages.firstIndex(where: { $0.id == id }) {
            Self.applyCaption(to: &excludedImages[index], text: text, final: final)
        }
    }

    private static func applyCaption(to image: inout ProjectImage, text: String, final: Bool) {
        image.caption = text
        image.isFinal = final
        image.isImported = image.isImported && !final
        image.status = .written
    }
}

/// A caption that wasn't saved because a newer one is there. It says what is there now and its version, so the change
/// can be made again at once.
struct CaptionConflict: LocalizedError {
    let id: String
    let current: SavedCaption

    var errorDescription: String? {
        "The caption for \(id) has changed since you read it. Nothing was saved. The current revision is "
            + "\(current.version) and it now reads:\n\(current.text)"
    }
}

extension ProjectImage {
    /// The caption on screen, as it was last read or saved.
    var savedCaption: SavedCaption {
        SavedCaption(text: caption, isFinal: isFinal)
    }
}

/// App-only state for one project, kept in `<project>/.conceptstudio/project.json`.
/// It is never published and is not part of job.yaml (the shared contract).
struct HubDestination: Codable, Equatable {
    var repo = ""
    var isPrivate = true

    init(repo: String = "", isPrivate: Bool = true) {
        self.repo = repo
        self.isPrivate = isPrivate
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repo = try container.decodeIfPresent(String.self, forKey: .repo) ?? ""
        isPrivate = try container.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? true
    }
}

struct ProjectAppState: Codable, Equatable {
    static let folderName = ".conceptstudio"
    static let fileName = "project.json"

    /// App-only review state; an empty note still means Not sure.
    var includeUncaptioned = false
    var notSure: [String: String] = [:]
    var mappingSuggestions: [String: [String: String]] = [:]
    var mappingDescriptions: [String: String] = [:]

    /// Where Publish sends the captioned dataset.
    var dataset = HubDestination()
    var datasetRevision = ""
    /// Where the trained LoRA is uploaded (GPU journey).
    var trainingOutput = HubDestination()
    var referenceConfigs: [String: ConceptReferenceConfig] = [:]
    var builtReferenceAssets: [BuiltReferenceAsset] = []

    init(
        dataset: HubDestination = HubDestination(),
        datasetRevision: String = "",
        trainingOutput: HubDestination = HubDestination(),
        referenceConfigs: [String: ConceptReferenceConfig] = [:],
        builtReferenceAssets: [BuiltReferenceAsset] = []
    ) {
        self.dataset = dataset
        self.datasetRevision = datasetRevision
        self.trainingOutput = trainingOutput
        self.referenceConfigs = referenceConfigs
        self.builtReferenceAssets = builtReferenceAssets
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        includeUncaptioned = try container.decodeIfPresent(Bool.self, forKey: .includeUncaptioned) ?? false
        notSure = try container.decodeIfPresent([String: String].self, forKey: .notSure) ?? [:]
        mappingSuggestions = try container.decodeIfPresent(
            [String: [String: String]].self,
            forKey: .mappingSuggestions
        ) ?? [:]
        mappingDescriptions = try container.decodeIfPresent([String: String].self, forKey: .mappingDescriptions) ?? [:]
        dataset = try container.decodeIfPresent(HubDestination.self, forKey: .dataset) ?? HubDestination()
        datasetRevision = try container.decodeIfPresent(String.self, forKey: .datasetRevision) ?? ""
        trainingOutput = try container.decodeIfPresent(HubDestination.self, forKey: .trainingOutput)
            ?? HubDestination()
        referenceConfigs = try container.decodeIfPresent(
            [String: ConceptReferenceConfig].self,
            forKey: .referenceConfigs
        ) ?? [:]
        builtReferenceAssets = try container.decodeIfPresent(
            [BuiltReferenceAsset].self,
            forKey: .builtReferenceAssets
        ) ?? []
    }

    static func folder(in projectDirectory: URL) -> URL {
        projectDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    static func url(in projectDirectory: URL) -> URL {
        folder(in: projectDirectory).appendingPathComponent(fileName)
    }

    /// The saved state, or a blank one when the project has none yet (or it cannot be read).
    static func load(from projectDirectory: URL) -> ProjectAppState {
        guard let data = try? Data(contentsOf: url(in: projectDirectory)),
              let state = try? JSONDecoder().decode(ProjectAppState.self, from: data) else { return ProjectAppState() }
        return state
    }

    func save(to projectDirectory: URL) throws {
        // A file this version could not read was opened as a blank state; it is never written over.
        let existing = Self.url(in: projectDirectory)
        if FileManager.default.fileExists(atPath: existing.path),
           (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: existing))) == nil {
            throw StudioError.message(
                "The saved project state \(existing.lastPathComponent) could not be read, so it was not changed."
            )
        }
        try FileManager.default.createDirectory(
            at: Self.folder(in: projectDirectory),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(encoder.encode(self), to: Self.url(in: projectDirectory))
    }
}

/// The one way the app shows money. Prices from providers are US dollars; the current locale
/// decides separators and symbol placement.
enum StudioMoney {
    static func format(_ dollars: Double) -> String {
        dollars.formatted(style)
    }

    static func perHour(_ dollars: Double) -> String {
        format(dollars) + "/hour"
    }

    static let style = FloatingPointFormatStyle<Double>.Currency(code: "USD").precision(.fractionLength(2))
}

enum StudioError: Error, LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case let .message(message): message
        }
    }
}

private extension String {
    var withDot: String {
        "." + self
    }
}
