import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
@Suite("Compute job admission and delivery")
struct ComputeJobTests {
    /// macOS grants come from a native folder panel. These tests inject a reversible grant
    /// and exercise the same resolve, remote transport, and destination write paths.
    static func withGrants(records: [ComputeJob] = []) -> ComputeJobList {
        let list = ComputeJobList(records: records)
        list.makeBookmark = { Data($0.path.utf8) }
        list
            .resolveBookmark = {
                try URL(fileURLWithPath: #require(String(data: $0, encoding: .utf8)), isDirectory: true)
            }
        return list
    }

    @Test func uncertainJobHoldsItsPlaceAfterRelaunch() throws {
        let source = temporaryTestDirectory("compute-queue")
        let list = Self.withGrants()
        var disk = Data()
        list.save = { disk = try JSONEncoder().encode($0) }
        let build = try list.enqueue(ComputeJob(kind: .referenceBuild, origin: source), in: source)
        let render = try list.enqueue(ComputeJob(kind: .render, origin: source), in: source)
        try list.dispatch(build.id, podID: "training", ceiling: 3, spend: 1)
        try list.update(build.id, state: .unknown, remoteID: "reference-1")
        let recovered = try Self.withGrants(records: JSONDecoder().decode([ComputeJob].self, from: disk))
        #expect(throws: StudioError.self) { try recovered.dispatch(render.id, podID: "h3", ceiling: 3, spend: 1) }
        try recovered.confirmStopped(podID: "unrelated")
        #expect(throws: StudioError.self) { try recovered.dispatch(render.id, podID: "h3", ceiling: 3, spend: 1) }
        try recovered.update(build.id, state: .done, detail: "Reference saved.", spend: 1.5)
        try recovered.dispatch(render.id, podID: "h3", ceiling: 3, spend: 0)
        #expect(recovered.records.map(\.podID) == ["training", "h3"])
        #expect(recovered.records[0].cost == 0.5)
    }

    @Test func failedSaveOrLostFolderGrantCannotAuthorizeSubmission() throws {
        let source = temporaryTestDirectory("compute-grants")
        let list = Self.withGrants()
        let job = try list.enqueue(ComputeJob(kind: .upscale, origin: source), in: source)
        list.resolveBookmark = { _ in throw StudioError.message("Folder access expired.") }
        #expect(throws: StudioError.self) { try list.dispatch(job.id, podID: "pod", ceiling: 3, spend: 0) }
        list.resolveBookmark = { _ in source }
        list.save = { _ in throw StudioError.message("Disk full.") }
        #expect(throws: StudioError.self) { try list.dispatch(job.id, podID: "pod", ceiling: 3, spend: 0) }
        #expect(list.records.first?.state == .waiting)
    }

    @Test func onlyInterruptedPreparationCanReturnToTheQueue() throws {
        let origin = temporaryTestDirectory("compute-preparation")
        let list = Self.withGrants()
        let job = try list.enqueue(ComputeJob(kind: .training, origin: origin), in: origin)
        list.permitsDispatch = { _, _ in false }
        #expect(throws: StudioError.self) { try list.dispatch(job.id, podID: "trainer", ceiling: 1, spend: 0) }
        list.permitsDispatch = { _, _ in true }
        try list.dispatch(job.id, podID: "trainer", ceiling: 1, spend: 0)
        let preparation = try #require(list.records.first)
        #expect(try !list.recoverPreparation(preparation))
        let relaunched = Self.withGrants(records: list.records)
        #expect(try relaunched.recoverPreparation(preparation))
        #expect(relaunched.records.first?.state == .waiting)
        try list.update(job.id, state: .unknown, remoteID: "run")
        let unresolved = Self.withGrants(records: list.records)
        #expect(try !unresolved.recoverPreparation(#require(unresolved.records.first)))
    }

    @Test func movingAnAdapterRebasesVerifiedUpscaleInputsAndOutputTogether() async throws {
        let root = temporaryTestDirectory("compute-relocation")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("A", isDirectory: true)
        let moved = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let file = original.appendingPathComponent("source.png")
        try Data("original".utf8).write(to: file)
        let request = ComputeJobRequest.upscale(
            inputs: [.init(sampleID: "source.png", file: file)],
            model: .standard,
            target: .init(shortSide: 512),
            output: original.appendingPathComponent("results/upscale")
        )
        let list = Self.withGrants()
        var job = ComputeJob(kind: .upscale, origin: original)
        job.request = request
        job.inputDigests = try await request.inputDigests(in: original)
        job = try list.enqueue(job, in: original)
        try FileManager.default.moveItem(at: original, to: moved)
        let relocated = try await list.resolve(job, in: moved, forDispatch: true)
        guard case let .upscale(inputs, _, _, output) = relocated.request
        else { Issue.record("Missing request"); return }
        #expect(inputs.first?.file.path == moved.appendingPathComponent("source.png").path)
        #expect(output.path == moved.appendingPathComponent("results/upscale").path)
        try Data("changed".utf8).write(to: moved.appendingPathComponent("source.png"))
        await #expect(throws: StudioError.self) { _ = try await list.resolve(relocated, in: moved, forDispatch: true) }
        #expect(list.records.first?.state == .waiting)
    }

    @Test func trainingResultGoesToTheAdapterThatStartedIt() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = temporaryTestDirectory("compute-training")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("Original", isDirectory: true)
        let second = root.appendingPathComponent("Other", isDirectory: true)
        let downloader = FakeDownloader([:])
        let (workspace, transport, _) = try await rentWatchdogPod(
            .secure,
            watchdogPodKey: true,
            preferences: preferences,
            downloader: downloader
        )
        workspace.projectFolder = try await captionedUploadProject(at: first).directory
        let list = Self.withGrants()
        workspace.computeJobs = list
        let planned = try list.planTraining(in: first)
        await workspace.train(datasetRepo: "")
        let id = workspace.runID
        #expect(list.trainingJobs(in: first, selectedRun: id).map(\.id) == [planned.id])
        #expect(list.records.first?.state == .running)
        let weights = Data("weights".utf8)
        let filename = id + ".safetensors"
        await transport.files([RunFile(path: filename, size: weights.count, sha256: sha256(weights))])
        await downloader.serve([filename: weights])
        workspace.projectFolder = second
        await transport.finish("trainer-aitoolkit", state: "exited")
        await workspace.refresh()
        try await waitUntil { list.records.first?.state == .done }
        let folder = first.appendingPathComponent("results/\(id)")
        #expect(try Data(contentsOf: folder.appendingPathComponent(filename)) == weights)
        #expect(ProjectTrainingRecord.load(from: first).results.last?.savedFolder == folder.path)
        #expect(!FileManager.default.fileExists(atPath: second.appendingPathComponent("results").path))
        #expect(list.trainingJobs(in: second, selectedRun: id).isEmpty)
        await workspace.stopEverything()
    }
}
