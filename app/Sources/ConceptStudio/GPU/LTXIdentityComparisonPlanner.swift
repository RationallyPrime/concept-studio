import ConceptCore
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia

extension LTXIdentityComparison {
    static func plan(_ spec: PlanSpec) throws -> Self {
        try validateSpec(spec)
        let trigger = spec.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptWithTrigger = spec.promptWithTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptWithoutTrigger = spec.promptWithoutTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let comparisonID = UUID()
        let checkpoint = try resolveVerifiedCheckpoint(run: spec.run, relativePath: spec.checkpointPath)
        let (heldOut, provenance) = try verifyHeldOutAndProvenance(spec, comparisonID: comparisonID)
        let arms: [Arm] = spec.includeNeutralBaseline
            ? [.off, .on, .noTrigger, .noTriggerOff]
            : Arm.requiredControls
        let planDigest = canonicalPlanDigest(
            spec: spec,
            checkpointDigest: checkpoint.sha256,
            arms: arms,
            heldOutDigests: heldOut.map(\.sha256)
        )
        let clips = try buildBlindClips(
            spec: spec,
            checkpointDigest: checkpoint.sha256,
            arms: arms,
            planDigest: planDigest
        )
        let comparison = Self(
            id: comparisonID,
            createdAt: Date(),
            runID: spec.run.runID,
            checkpointPath: spec.checkpointPath,
            checkpointDigest: checkpoint.sha256,
            trigger: trigger,
            promptWithTrigger: promptWithTrigger,
            promptWithoutTrigger: promptWithoutTrigger,
            seeds: spec.seeds,
            frames: spec.frames,
            canvas: spec.canvas,
            adapterStrength: spec.adapterStrength,
            arms: arms,
            heldOutReferences: heldOut,
            trainingProvenance: provenance,
            blindShuffleSeed: spec.blindShuffleSeed,
            planDigest: planDigest,
            clips: clips
        )
        try comparison.verifyControlAlignment()
        return comparison
    }

    static func planWithLocalProject(_ spec: PlanSpec) async throws -> Self {
        var enriched = spec
        if enriched.knownTrainingDigests == nil,
           let local = try? await LocalTrainingDataset.prepare(projectFolder: spec.projectFolder) {
            defer { try? FileManager.default.removeItem(at: local.folder) }
            let mediaDigests = Set(
                local.files
                    .filter { !isSidecarFile($0.name) }
                    .map(\.sha256)
            )
            enriched.knownTrainingDigests = mediaDigests
            enriched.verifiedTrainingInputDigest = local.digest
        }
        return try plan(enriched)
    }

    /// Confirms that across every seed only the declared control change differs in the frozen LTX graphs.
    func verifyControlAlignment() throws {
        let lowerTrigger = trigger.lowercased()
        for seed in seeds {
            guard let offClip = clips.first(where: { $0.seed == seed && $0.arm == .off }),
                  let onClip = clips.first(where: { $0.seed == seed && $0.arm == .on }),
                  let noTriggerClip = clips.first(where: { $0.seed == seed && $0.arm == .noTrigger }) else {
                throw StudioError.message("Seed \(seed) is missing one of the required off/on/no-trigger controls.")
            }
            let offGraph = try normalizedGraph(offClip.decodedGraph(), stripAdapter: true, stripPrompt: false)
            let onGraphNoAdapter = try normalizedGraph(onClip.decodedGraph(), stripAdapter: true, stripPrompt: false)
            guard offGraph == onGraphNoAdapter else {
                throw StudioError.message("Seed \(seed) off and on graphs diverged outside the adapter.")
            }
            guard try offClip.decodedGraph()["adapter0"] == nil,
                  let onAdapter = try onClip.decodedGraph()["adapter0"]?.objectValue,
                  onAdapter["class_type"] == .string("LoraLoaderModelOnly") else {
                throw StudioError.message("Seed \(seed) adapter arm must load LoraLoaderModelOnly on adapter0.")
            }
            let onGraphNoPrompt = try normalizedGraph(onClip.decodedGraph(), stripAdapter: false, stripPrompt: true)
            let bleedGraphNoPrompt = try normalizedGraph(
                noTriggerClip.decodedGraph(), stripAdapter: false, stripPrompt: true
            )
            guard onGraphNoPrompt == bleedGraphNoPrompt else {
                throw StudioError.message("Seed \(seed) on and no-trigger graphs diverged outside the prompt.")
            }
            guard !noTriggerClip.prompt.lowercased().contains(lowerTrigger) else {
                throw StudioError.message("Seed \(seed) no-trigger prompt still contains the trigger word.")
            }
        }
    }

    func storageDirectory(in projectFolder: URL) throws -> URL {
        let relative = "results/\(Self.folderName)/\(id.uuidString)"
        guard let url = ReferenceAssetPaths.confinedURL(
            relativePath: relative, in: projectFolder, requireExisting: false
        ) else {
            throw StudioError.message("Comparison storage folder falls outside this project.")
        }
        return url
    }

    @discardableResult
    func save(in projectFolder: URL) throws -> URL {
        let folder = try storageDirectory(in: projectFolder)
        let file = folder.appendingPathComponent("comparison.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(encoder.encode(self), to: file)
        return file
    }

    static func load(from file: URL) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let record = try decoder.decode(Self.self, from: Data(contentsOf: file))
        guard record.version == currentVersion else {
            throw StudioError.message("Unsupported LTX identity comparison version \(record.version).")
        }
        return record
    }

    static func loadAll(in projectFolder: URL) throws -> [Self] {
        let relative = "results/\(folderName)"
        guard let root = ReferenceAssetPaths.confinedURL(
            relativePath: relative, in: projectFolder, requireExisting: true
        ) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        var loaded: [Self] = []
        for name in names.sorted() {
            let file = root.appendingPathComponent(name).appendingPathComponent("comparison.json")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            try loaded.append(load(from: file))
        }
        return loaded.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    static func resolveVerifiedCheckpoint(
        run: TrainingRun, relativePath: String, modelLabel: String = "LTX"
    ) throws -> RunFile {
        guard let savedPath = run.localSavedFolder else {
            throw StudioError.message("Retrieve this \(modelLabel) run’s checkpoint to this Mac before comparing.")
        }
        let root = URL(fileURLWithPath: savedPath).standardizedFileURL
        guard let file = ReferenceAssetPaths.confinedURL(
                  relativePath: relativePath, in: root, requireExisting: true
              ),
              file.pathExtension.lowercased() == "safetensors",
              let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            throw StudioError
                .message("The selected \(modelLabel) checkpoint “\(relativePath)” is unavailable in this run.")
        }
        let digest = try RunArtifacts.sha256(of: file)
        if let recorded = run.retrievedCheckpoint, recorded.path == relativePath, !recorded.sha256.isEmpty {
            guard recorded.sha256 == digest else {
                throw StudioError.message("Checkpoint “\(relativePath)” changed on disk since retrieval.")
            }
        }
        if let recorded = run.checkpoints.first(where: { $0.path == relativePath }), !recorded.sha256.isEmpty {
            guard recorded.sha256 == digest else {
                throw StudioError.message("Checkpoint “\(relativePath)” digest does not match this run’s record.")
            }
        }
        return RunFile(path: relativePath, size: values.fileSize ?? 0, sha256: digest)
    }
}

private extension LTXIdentityComparison {
    static func validateSpec(_ spec: PlanSpec) throws {
        guard spec.run.modelRow()?.id == ShotRenderModel.ltx25.rawValue else {
            throw StudioError.message("Held-out LTX identity comparisons require an LTX-2.5 training run.")
        }
        let trigger = spec.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty else {
            throw StudioError.message("Enter the trained concept trigger word before creating a comparison.")
        }
        let withTrigger = spec.promptWithTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutTrigger = spec.promptWithoutTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !withTrigger.isEmpty, !withoutTrigger.isEmpty else {
            throw StudioError.message("Enter both the held-out brief (with trigger) and the no-trigger bleed prompt.")
        }
        guard withTrigger.localizedCaseInsensitiveContains(trigger) else {
            throw StudioError.message("The held-out brief must contain the trigger “\(trigger)”.")
        }
        guard !withoutTrigger.localizedCaseInsensitiveContains(trigger) else {
            throw StudioError.message("The no-trigger bleed prompt must omit the trigger “\(trigger)”.")
        }
        for (label, text) in [("Held-out brief", withTrigger), ("No-trigger prompt", withoutTrigger)] {
            let problems = ShotPromptCompiler.ltxProblems(in: text)
            guard problems.isEmpty else {
                throw StudioError.message("\(label): " + problems.joined(separator: " "))
            }
        }
        guard !spec.seeds.isEmpty, spec.seeds.allSatisfy({ $0 >= 0 }),
              Set(spec.seeds).count == spec.seeds.count else {
            throw StudioError.message("Enter one or more distinct non-negative whole-number seeds.")
        }
        guard spec.adapterStrength.isFinite, spec.adapterStrength > 0 else {
            throw StudioError.message("Adapter strength must be positive.")
        }
        guard !spec.heldOutFiles.isEmpty else {
            throw StudioError.message("Choose at least one held-out reference photo to check unseen provenance.")
        }
    }

    static func verifyHeldOutAndProvenance(
        _ spec: PlanSpec, comparisonID: UUID
    ) throws -> ([HeldOutReference], TrainingProvenance) {
        let localImagesRoot = spec.projectFolder.appendingPathComponent("images").resolvingSymlinksInPath()
        let scannedLocal = scanTrainingImageDigests(in: localImagesRoot)
        let allKnownTrainingDigests = scannedLocal.union(spec.knownTrainingDigests ?? [])

        var validated: [(url: URL, name: String, digest: String)] = []
        var seenDigests: Set<String> = []
        for url in spec.heldOutFiles {
            let resolved = url.resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: resolved.path) else {
                throw StudioError.message("Held-out reference “\(url.lastPathComponent)” could not be found.")
            }
            if resolved.path.hasPrefix(localImagesRoot.path + "/") {
                throw StudioError.message(
                    "Held-out reference “\(url.lastPathComponent)” is inside this project’s training images folder "
                        + "and cannot be used as unseen evidence."
                )
            }
            let digest = try RunArtifacts.sha256(of: resolved)
            if allKnownTrainingDigests.contains(digest) {
                throw StudioError.message(
                    "Held-out reference “\(url.lastPathComponent)” matches an exact training file "
                        + "and cannot be used as unseen evidence."
                )
            }
            guard seenDigests.insert(digest).inserted else {
                throw StudioError.message("Held-out reference “\(url.lastPathComponent)” was added twice.")
            }
            validated.append((resolved, url.lastPathComponent, digest))
        }

        // Retain external held-out photos inside comparison storage after all checks pass so reopen stays resolvable.
        var references: [HeldOutReference] = []
        for (index, item) in validated.enumerated() {
            let relative: String
            if let existing = try? ComputeJobRequest.relative(item.url, within: spec.projectFolder) {
                relative = existing
            } else {
                let holdoutDirRel = "results/\(Self.folderName)/\(comparisonID.uuidString)/holdout"
                guard let holdoutDir = ReferenceAssetPaths.confinedURL(
                    relativePath: holdoutDirRel, in: spec.projectFolder, requireExisting: false
                ) else {
                    throw StudioError.message("Could not create holdout folder inside this project.")
                }
                try FileManager.default.createDirectory(at: holdoutDir, withIntermediateDirectories: true)
                let rawExt = item.url.pathExtension.lowercased()
                let ext = rawExt.isEmpty || !rawExt.allSatisfy(\.isASCII) ? "png" : rawExt
                let retainedName = String(format: "%02d-%@.%@", index + 1, String(item.digest.prefix(12)), ext)
                let destination = holdoutDir.appendingPathComponent(retainedName)
                try AtomicFile.write(Data(contentsOf: item.url), to: destination)
                relative = "\(holdoutDirRel)/\(retainedName)"
            }
            references.append(HeldOutReference(name: item.name, relativePath: relative, sha256: item.digest))
        }

        let provenance: TrainingProvenance = if let expected = spec.run.localInputDigest, !expected.isEmpty {
            if let verified = spec.verifiedTrainingInputDigest, verified == expected, !allKnownTrainingDigests.isEmpty {
                .verifiedLocal(inputDigest: expected, trainingFileCount: allKnownTrainingDigests.count)
            } else {
                .unknown(
                    reason: "Local training provenance could not be verified against the run’s recorded input digest; "
                        + "unseen holdout status is inconclusive."
                )
            }
        } else {
            .unknown(
                reason: "Training provenance is unknown (no verified local dataset digest for "
                    + "“\(spec.run.datasetRepo)”); unseen holdout status is inconclusive."
            )
        }
        return (references, provenance)
    }

    static func scanTrainingImageDigests(in imagesFolder: URL) -> Set<String> {
        guard FileManager.default.fileExists(atPath: imagesFolder.path),
              let listing = FileManager.default.enumerator(
                  at: imagesFolder,
                  includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                  options: [.skipsHiddenFiles]
              ) else { return [] }
        var digests: Set<String> = []
        for case let file as URL in listing {
            guard !isSidecarFile(file.lastPathComponent),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let hash = try? RunArtifacts.sha256(of: file) else { continue }
            digests.insert(hash)
        }
        return digests
    }

    static func isSidecarFile(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let ext = (lower as NSString).pathExtension
        return ["txt", "json", "jsonl", "yaml", "yml"].contains(ext)
            || lower == "job.yaml" || lower == "metadata.jsonl"
    }

    static func buildBlindClips(
        spec: PlanSpec,
        checkpointDigest: String,
        arms: [Arm],
        planDigest: String
    ) throws -> [PlannedClip] {
        let promptWithTrigger = spec.promptWithTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptWithoutTrigger = spec.promptWithoutTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let shuffleKey = "\(planDigest):\(spec.blindShuffleSeed)"
        var rng = DeterministicPRNG(seedString: shuffleKey)
        let prefix = String(sha256Hex(Data(shuffleKey.utf8)).prefix(8))
        let total = spec.seeds.count * arms.count
        var codePool = (1 ... total).map { String(format: "%@-%02d", prefix, $0) }
        rng.shuffle(&codePool)

        let adapterInput = TakeInput(
            role: "adapter",
            slot: "adapter0",
            sourceID: "\(spec.run.runID)/\(spec.checkpointPath)",
            strength: spec.adapterStrength,
            socket: H3CockpitFieldAddress(node: "adapter0", input: "lora_name"),
            digest: checkpointDigest,
            retainedPath: spec.checkpointPath,
            checkpointVerified: true
        )

        var clips: [PlannedClip] = []
        for seed in spec.seeds {
            var order = Array(0 ..< arms.count)
            rng.shuffle(&order)
            for (armIndex, arm) in arms.enumerated() {
                let clipID = UUID()
                let prompt = arm.usesTrigger ? promptWithTrigger : promptWithoutTrigger
                let inputs = arm.usesAdapter ? [adapterInput] : []
                let graph = try LTXClip.graph(
                    id: clipID,
                    prompt: prompt,
                    seed: seed,
                    frames: spec.frames,
                    canvas: spec.canvas,
                    inputs: inputs
                )
                let graphJSON = JSONValue.object(graph).pythonDumpsData()
                let code = codePool.removeFirst()
                clips.append(PlannedClip(
                    id: clipID,
                    seed: seed,
                    arm: arm,
                    presentationCode: code,
                    displayIndex: order[armIndex],
                    prompt: prompt,
                    usesAdapter: arm.usesAdapter,
                    usesTrigger: arm.usesTrigger,
                    graphJSON: graphJSON,
                    graphDigest: sha256Hex(graphJSON)
                ))
            }
        }
        return clips
    }

    static func canonicalPlanDigest(
        spec: PlanSpec,
        checkpointDigest: String,
        arms: [Arm],
        heldOutDigests: [String]
    ) -> String {
        let payload: JSONObject = [
            "version": .int(currentVersion),
            "run_id": .string(spec.run.runID),
            "checkpoint_path": .string(spec.checkpointPath),
            "checkpoint_digest": .string(checkpointDigest),
            "trigger": .string(spec.trigger.trimmingCharacters(in: .whitespacesAndNewlines)),
            "prompt_with_trigger": .string(spec.promptWithTrigger.trimmingCharacters(in: .whitespacesAndNewlines)),
            "prompt_without_trigger": .string(
                spec.promptWithoutTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
            ),
            "seeds": .array(spec.seeds.map(JSONValue.int)),
            "frames": .int(spec.frames),
            "width": .int(spec.canvas.width),
            "height": .int(spec.canvas.height),
            "adapter_strength": .double(spec.adapterStrength),
            "arms": .array(arms.map { .string($0.rawValue) }),
            "held_out_digests": .array(heldOutDigests.sorted().map(JSONValue.string)),
        ]
        return sha256Hex(JSONValue.object(payload).pythonDumpsData())
    }

    func normalizedGraph(_ graph: JSONObject, stripAdapter: Bool, stripPrompt: Bool) -> JSONObject {
        var copy = graph
        if var saveNode = copy["71"]?.objectValue, var inputs = saveNode["inputs"]?.objectValue {
            inputs["filename_prefix"] = .string("")
            saveNode["inputs"] = .object(inputs)
            copy["71"] = .object(saveNode)
        }
        if stripAdapter {
            copy.removeValue(forKey: "adapter0")
            if var guider = copy["guider"]?.objectValue, var inputs = guider["inputs"]?.objectValue {
                inputs["model"] = .array([.string("model"), .int(0)])
                guider["inputs"] = .object(inputs)
                copy["guider"] = .object(guider)
            }
        }
        if stripPrompt {
            if var promptNode = copy["prompt"]?.objectValue, var inputs = promptNode["inputs"]?.objectValue {
                inputs["text"] = .string("")
                promptNode["inputs"] = .object(inputs)
                copy["prompt"] = .object(promptNode)
            }
        }
        return copy
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private struct DeterministicPRNG {
    private var state: UInt64

    init(seedString: String) {
        let digest = SHA256.hash(data: Data(seedString.utf8))
        var value: UInt64 = 0
        for byte in digest.prefix(8) {
            value = (value << 8) | UInt64(byte)
        }
        state = value == 0 ? 0x9E37_79B9_7F4A_7C15 : value
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func shuffle(_ items: inout [some Any]) {
        guard items.count > 1 else { return }
        for index in stride(from: items.count - 1, through: 1, by: -1) {
            let swapIndex = Int(next() % UInt64(index + 1))
            if swapIndex != index { items.swapAt(index, swapIndex) }
        }
    }
}
