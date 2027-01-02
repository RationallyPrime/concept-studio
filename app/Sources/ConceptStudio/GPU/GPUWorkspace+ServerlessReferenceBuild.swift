import ConceptCore
import CryptoKit
import Foundation

/// One input file of a reference build, under the name the build script receives it by.
struct StagedReferenceInput: Equatable {
    let source: URL
    let stagedName: String
    let sampleID: String
    let isAudio: Bool
}

extension GPUWorkspace {
    /// The staged names and manifest both build routes send: `s0001.ext`… for pictures and clips, `a0001.ext`
    /// for the voice.
    nonisolated static func stagedReferenceInputs(
        _ request: ReferenceAssetBuildRequest
    ) -> (files: [StagedReferenceInput], manifest: ReferenceAssetManifest) {
        var files: [StagedReferenceInput] = []
        var sources: [ReferenceAssetManifestSource] = []
        for (index, input) in request.visualInputs.enumerated() {
            let name = String(format: "s%04d.%@", index + 1, input.fileURL.pathExtension.lowercased())
            files.append(StagedReferenceInput(
                source: input.fileURL,
                stagedName: name,
                sampleID: input.sampleID,
                isAudio: false
            ))
            sources.append(ReferenceAssetManifestSource(
                filename: name, kind: input.kind, originalName: input.sampleID
            ))
        }
        if let audio = request.audioInput {
            let name = "a0001.\(audio.fileURL.pathExtension.lowercased())"
            files.append(StagedReferenceInput(
                source: audio.fileURL,
                stagedName: name,
                sampleID: audio.sampleID,
                isAudio: true
            ))
            sources.append(ReferenceAssetManifestSource(
                filename: name, kind: .audio, originalName: audio.sampleID
            ))
        }
        let manifest = ReferenceAssetManifest(
            slug: request.slug, name: request.name, trigger: request.trigger,
            role: request.config.role, conceptType: request.config.role.conceptType,
            description: request.config.referenceDescription,
            referenceMegapixels: request.config.referenceMegapixels,
            videoFramePolicy: request.config.videoFramePolicy,
            sources: sources
        )
        return (files, manifest)
    }

    /// On RunPod a RefPack builds on a serverless endpoint on the user's Runpod account.
    var canBuildReferenceServerless: Bool {
        !demoMode && hasProvider && provider is RunPodProvider && serverlessWorkerImage != nil
    }

    private var refPackEndpointKey: String {
        "ConceptStudio.refpackEndpoint.\(runpodKeyFingerprint)"
    }

    var savedRefPackEndpoint: RunPodServerless.Endpoint? {
        preferences.data(forKey: refPackEndpointKey)
            .flatMap { try? JSONDecoder().decode(RunPodServerless.Endpoint.self, from: $0) }
    }

    /// The person's yes to creating the endpoint, kept until it is removed.
    private var refPackEndpointAcceptedKey: String {
        refPackEndpointKey + ".accepted"
    }

    var mayUseRefPackEndpoint: Bool {
        savedRefPackEndpoint != nil || preferences.bool(forKey: refPackEndpointAcceptedKey)
    }

    /// Asks once for each RunPod account.
    func reviewRefPackEndpoint() async -> Bool {
        guard !mayUseRefPackEndpoint, let present = compute?.presentRefPackEndpointNotice else { return true }
        guard await present(), !Task.isCancelled else { return false }
        preferences.set(true, forKey: refPackEndpointAcceptedKey)
        return true
    }

    /// The most one build can cost. The build buttons show it, and an AI app's build is held at it.
    func refPackBuildPrice() async throws -> ServerlessPost.Price? {
        guard canBuildReferenceServerless, let runpod = provider as? RunPodProvider else { return nil }
        return try await RunPodServerless(key: runpod.key, transport: runpod.transport)
            .buildPrice(account: runpodKeyFingerprint)
    }

    /// Deletes the build endpoint and its template from the user's Runpod account.
    func removeRefPackEndpoint() async throws {
        guard let endpoint = savedRefPackEndpoint, let runpod = provider as? RunPodProvider else { return }
        try await RunPodServerless(key: runpod.key, transport: runpod.transport).remove(endpoint)
        preferences.removeObject(forKey: refPackEndpointKey)
        preferences.removeObject(forKey: refPackEndpointAcceptedKey)
    }

    func buildReferenceAssetServerless(
        _ request: ReferenceAssetBuildRequest,
        in projectDirectory: URL,
        runID: String,
        build: inout ComputeJob,
        record: @MainActor (ReferenceAssetBuildOutcome) throws -> Void,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> ReferenceAssetBuildOutcome {
        guard let image = serverlessWorkerImage, let runpod = provider as? RunPodProvider, !demoMode else {
            throw StudioError.message("Rent a cloud GPU before building.")
        }
        let (rawFiles, rawManifest) = Self.stagedReferenceInputs(request)
        progress("Preparing reference media for serverless…")
        let prepared = try await ServerlessReferenceMediaPrep.prepare(files: rawFiles, manifest: rawManifest)
        defer { prepared.cleanup() }
        let built = try await IncrementalRefPackBuild.build(
            prepared, in: projectDirectory, image: image
        ) { files, manifest in
            let input = try Self.serverlessJobInput(files: files, manifest: manifest)
            return try await runServerlessReferenceBuild(
                input, fileCount: files.count, image: image, runpod: runpod, build: &build, progress: progress
            )
        }
        try Task.checkCancellation()
        progress("Saving the RefPack…")
        let outcome = try publishServerlessReferenceBuild(
            built, runID: runID, slug: request.slug, projectDirectory: projectDirectory
        )
        try record(outcome)
        return outcome
    }

    func runServerlessReferenceBuild(
        _ input: JSONObject, fileCount: Int, image: String, runpod: RunPodProvider, build: inout ComputeJob,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> [IncrementalRefPackBuild.Output] {
        let saved = savedRefPackEndpoint
        guard await reviewRefPackEndpoint() else { throw CancellationError() }
        let client = RunPodServerless(key: runpod.key, transport: runpod.transport)
        let key = refPackEndpointKey
        guard let compute, !compute.buildingServerless else {
            throw StudioError.message("Open Compute to check the previous build.")
        }
        if let row = compute.interruptedBuild {
            guard let confirm = compute.confirmRefPackStop, await confirm(row.detail), !Task.isCancelled
            else { throw CancellationError() }
            try compute.acknowledgeBuild(row)
        }
        compute.buildingServerless = true
        defer { compute.buildingServerless = false }
        progress(saved == nil ? "Creating the build endpoint on your Runpod account…" : "Checking the build endpoint…")
        guard key == refPackEndpointKey, (provider as? RunPodProvider)?.key == runpod.key else {
            throw Self.changedAccount
        }
        let endpoint = try await readyQueue(client, key: key, image: image)
        defer { releaseQueue(endpoint) }
        try Task.checkCancellation()
        progress("Sending \(fileCount) reference \(fileCount == 1 ? "file" : "files") to Runpod…")
        try Task.checkCancellation()
        build.remoteID = nil
        build.externalEndpoint = endpoint.queueURL
        build.startedAt = Date()
        try compute.jobs.beginReferenceBuild(&build)
        let job: String
        do {
            job = try await Task { try await client.submit(input, to: endpoint) }.value
        } catch let refusal as RunPodServerless.SubmissionRejected {
            throw refusal
        } catch {
            build.state = .unknown
            throw StudioError.message(build.detail)
        }
        build.remoteID = job
        var items: [JSONValue] = []
        do {
            try compute.jobs.update(
                build.id, state: .submitted, remoteID: job,
                detail: "Check RefPack job \(job) in the original account. An interrupted stream cannot resume."
            )
            try await Self.awaitServerlessBuild(job, on: endpoint, client: client, items: &items, progress: progress)
        } catch {
            let cancelled = Task.isCancelled
            // A build has no resumable stream. If collection breaks, settle the original job before retry.
            let status = await Task<RunPodServerless.Job?, Never> {
                if !cancelled, let observed = try? await client.status(of: job, on: endpoint),
                   observed.isTerminal { return observed }
                _ = try? await client.cancel(job, on: endpoint)
                return try? await client.status(of: job, on: endpoint)
            }.value
            build.cost = await Task { await Self.buildCost(items, status: status, client: client) }.value
            if status?.isTerminal != true {
                let warning = "RunPod did not confirm the RefPack stop. Check job \(job) in the original account."
                build.state = .unknown
                try compute.jobs.update(
                    build.id,
                    state: .unknown,
                    remoteID: job,
                    detail: warning,
                    executionCost: build.cost
                )
                if !cancelled { throw StudioError.message(warning) }
            } else {
                try compute.jobs.finishReferenceBuild(build, state: .failed, detail: error.localizedDescription)
            }
            if !cancelled,
               let reason = status?.error { throw StudioError.message("The serverless build failed: \(reason)") }
            throw error
        }
        let status = try? await client.status(of: job, on: endpoint)
        build.cost = await Self.buildCost(items, status: status, client: client)
        return try Self.decodedServerlessOutputs(items)
    }

    private static func buildCost(
        _ items: [JSONValue], status: RunPodServerless.Job?, client: RunPodServerless
    ) async -> Double? {
        guard let status,
              let gpu = items.lazy.compactMap({ $0.objectValue?["stats"]?.objectValue?["gpu"]?.stringValue }).first
        else { return nil }
        let rate = try? await client.buildRate(device: gpu)
        return status.executionCost(hourlyRate: rate)
    }

    /// The job input: the manifest and every staged file inline, refused when it would pass Runpod's request cap.
    nonisolated static func serverlessJobInput(
        files: [StagedReferenceInput],
        manifest: ReferenceAssetManifest,
        maxRequestBytes: Int = RunPodServerless.maxRequestBytes
    ) throws -> JSONObject {
        // Sizes come from file metadata first, so an oversized clip is refused without reading it into memory.
        let manifestData = try JSONEncoder().encode(manifest)
        var total = manifestData.count
        var largest: (sampleID: String, encodedBytes: Int)?
        for file in files {
            let size = try file.source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let encodedBytes = (size + 2) / 3 * 4
            total += encodedBytes
            if largest == nil || encodedBytes > largest!.encodedBytes {
                largest = (file.sampleID, encodedBytes)
            }
        }
        guard total <= maxRequestBytes else {
            let totalText = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
            let limitText = ByteCountFormatter.string(fromByteCount: Int64(maxRequestBytes), countStyle: .file)
            if let largest {
                let largestText = ByteCountFormatter.string(
                    fromByteCount: Int64(largest.encodedBytes), countStyle: .file
                )
                if largest.encodedBytes > maxRequestBytes {
                    throw StudioError.message(
                        "‘\(largest.sampleID)’ is still too large after preparing for serverless "
                            + "(\(largestText) encoded, limit \(limitText)). "
                            + "Trim or remove ‘\(largest.sampleID)’, or lower reference megapixels."
                    )
                }
                throw StudioError.message(
                    "These references are still too large after preparing for serverless "
                        + "(\(totalText) encoded, limit \(limitText)). "
                        + "Largest file: ‘\(largest.sampleID)’ (\(largestText)). "
                        + "Trim or remove ‘\(largest.sampleID)’, or use fewer files."
                )
            }
            throw StudioError.message(
                "These references are too large for one Serverless request "
                    + "(\(totalText) encoded, limit \(limitText)). "
                    + "Use fewer or smaller pictures or clips."
            )
        }
        var encoded = JSONObject()
        for file in files {
            encoded[file.stagedName] = try .string(Data(contentsOf: file.source).base64EncodedString())
        }
        return try ["manifest": JSONValue(parsing: manifestData), "files": .object(encoded)]
    }

    /// Reads the worker's stream until the job ends. A built pack is tens of MB, past the 10 MB result cap,
    /// so the worker streams it in chunks rather than returning it.
    @MainActor private static func awaitServerlessBuild(
        _ job: String, on endpoint: RunPodServerless.Endpoint, client: RunPodServerless,
        items: inout [JSONValue], progress: @escaping @MainActor (String) -> Void
    ) async throws {
        var announced: RunPodServerless.JobState?
        while true {
            try Task.checkCancellation()
            let read = try await client.stream(of: job, on: endpoint)
            items += read.items
            if let error = items.lazy.compactMap({ $0.objectValue?["error"]?.stringValue }).first {
                throw StudioError.message("The build was refused: \(error)")
            }
            if read.state != announced || !read.items.isEmpty {
                announced = read.state
                switch read.state {
                case .unknown: progress("Waiting for RunPod to confirm the build status…")
                case .queued: progress("Waiting for a serverless GPU on Runpod…")
                case .running:
                    let parts = items.count(where: { $0.objectValue?["chunk"] != nil })
                    progress(parts == 0 ? "Building on Runpod serverless…" : "Receiving the RefPack (\(parts) parts)…")
                default: break
                }
            }
            switch read.state {
            case .completed:
                // A last read collects anything streamed after the read that saw the job finish.
                items += try await client.stream(of: job, on: endpoint).items
                return
            case .failed:
                throw StudioError.message("The serverless build failed.")
            case .timedOut:
                throw StudioError.message("The serverless build ran past its time limit and was stopped.")
            case .cancelled:
                throw CancellationError()
            case .queued, .running, .unknown:
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            }
        }
    }

    /// Reassembles the streamed chunks into files, inflates the deflated ones, and checks each against the size
    /// and SHA-256 the worker listed.
    nonisolated static func decodedServerlessOutputs(_ items: [JSONValue]) throws -> [(file: RunFile, data: Data)] {
        var parts: [String: [Int: Data]] = [:]
        var counts: [String: Int] = [:]
        for item in items {
            guard let object = item.objectValue, let index = object["chunk"]?.intValue else { continue }
            guard let path = object["path"]?.stringValue, let count = object["chunks"]?.intValue,
                  let encoded = object["data"]?.stringValue, let data = Data(base64Encoded: encoded) else {
                throw StudioError.message("The serverless build streamed a malformed part.")
            }
            parts[path, default: [:]][index] = data
            counts[path] = count
        }
        guard let listed = items.lazy.compactMap({ $0.objectValue?["files"]?.arrayValue }).first, !listed.isEmpty
        else { throw StudioError.message("The serverless build finished without listing its files.") }
        return try listed.map { entry in
            guard let object = entry.objectValue, let path = object["path"]?.stringValue,
                  let size = object["size"]?.intValue, let sha256 = object["sha256"]?.stringValue else {
                throw StudioError.message("The serverless build listed a malformed file.")
            }
            let received = parts[path] ?? [:]
            let count = counts[path] ?? 0
            guard count > 0, received.count == count, (0 ..< count).allSatisfy({ received[$0] != nil }) else {
                throw StudioError.message("Part of \(path) was lost on the way back. Build again.")
            }
            let sent = (0 ..< count).reduce(into: Data()) { $0.append(received[$1]!) }
            let data: Data
            switch object["encoding"]?.stringValue {
            case nil:
                data = sent
            case "deflate":
                guard let inflated = try? (sent as NSData).decompressed(using: .zlib) as Data else {
                    throw StudioError.message("\(path) arrived damaged from the serverless build.")
                }
                data = inflated
            case let other?:
                throw StudioError.message("The serverless build sent \(path) in an unknown encoding (\(other)).")
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == size, digest == sha256.lowercased() else {
                throw StudioError.message("\(path) arrived damaged from the serverless build.")
            }
            return (RunFile(path: path, size: size, sha256: sha256), data)
        }
    }

    /// Writes the files into a hidden folder, checks the receipt against them, then publishes with one rename,
    /// exactly as a pod build is collected.
    func publishServerlessReferenceBuild(
        _ built: [(file: RunFile, data: Data)], runID: String, slug: String, projectDirectory: URL
    ) throws -> ReferenceAssetBuildOutcome {
        let files = built.map(\.file)
        guard files.contains(where: { $0.path == "receipt.json" }) else {
            throw StudioError.message("Reference asset build \(runID) did not produce receipt.json.")
        }
        let destination = ReferenceAssetPaths.buildFolder(slug: slug, buildID: runID, in: projectDirectory)
        let manager = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        for (file, data) in built {
            guard let url = ReferenceAssetPaths.confinedURL(
                relativePath: file.path, in: staging, requireExisting: false
            ) else { throw StudioError.message("The serverless build listed an invalid file: \(file.path).") }
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        let receipt = try verifiedReferenceReceipt(in: staging, runID: runID, files: files, checkLocalSizes: true)
        try manager.moveItem(at: staging, to: destination)
        return ReferenceAssetBuildOutcome(
            buildID: runID, slug: slug,
            relativeDirectory: ReferenceAssetPaths.relativeBuildDirectory(slug: slug, buildID: runID),
            outputDirectory: destination, receipt: receipt
        )
    }
}
