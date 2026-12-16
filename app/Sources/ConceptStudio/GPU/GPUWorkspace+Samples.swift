import ConceptCore
import Foundation

/// The checkpoint sample grid: reading it from the cloud GPU, keeping a checkpoint, and stopping
/// with one kept. Nothing here is stored on the Mac except the pictures: the grid is read again from
/// the run's files, so a reconnect or relaunch shows the same rows.
extension GPUWorkspace {
    /// Whether the chosen model's trainer draws sample pictures at all.
    var samplesSupported: Bool {
        effectiveModelRow.preview.trainingSamples
    }

    var drawsSamples: Bool {
        samplesEnabled && samplesSupported
    }

    var sampleOverhead: String {
        let total = trainerSteps(items: datasetItemCount)
        let pictures = SampleGridPlan.pictures(steps: total, every: checkpointInterval(steps: total), trainer: trainer)
        guard pictures > 0, pictures < Int.max else {
            return "Check the training length and checkpoint interval to estimate sample pictures."
        }
        let columns = SampleGridPlan.columns.count
        let count = "Adds \(pictures) pictures, including \(columns) before training. "
        guard matchesTimedFitting else {
            return count + "Drawing them adds billed GPU time. No time estimate for this configuration."
        }
        // Matched samples on/off after dataset caching (APP-STATUS.md). The first row includes
        // preparation that doesn't recur. Each later row includes the pause around drawing.
        let seconds = 46 + 19 * Double(pictures / columns - 1)
        let minutes = (seconds / 60).formatted(.number.precision(.fractionLength(0 ... 1)))
        let cost = regularizationHourlyRate.map { " (\(StudioMoney.format(seconds * $0 / 3600)))" } ?? ""
        return count + "Allow about \(minutes) min of extra GPU time\(cost) for samples, based on one short "
            + "1024 px fitting. Training, model setup and storage are separate."
    }

    private var matchesTimedFitting: Bool {
        guard drawsSamples, fittingDigest != nil, fittingTrainingIssue == nil, repeatSourceRunID.isEmpty,
              rank == 16, alpha == 16, trainingResolutions == [768, 1024], accumulation == 1, !guidanceLoss,
              triggerList.count == 1, !triggerWords.contains("--") else { return false }
        let card = "NVIDIA RTX PRO 6000 Blackwell Server Edition"
        if hasRunningPod { return pod?.gpu.count == 1 && pod?.gpu.id == card }
        return gpuCount == 1 && availableOffers.contains { $0.id == selectedGPU && $0.gpuID == card }
    }

    var currentSampleSource: SampleGrid.Source? {
        guard let id = monitoredRunID, let pod, hasRunningPod, agent != nil,
              monitoredRun.map({ $0.volumeID == currentVolumeID }) ?? true else { return nil }
        return .init(runID: id, volumeID: currentVolumeID, podID: pod.id, agentRevision: agentStartRevision)
    }

    /// An earlier run may share a volume and be kept, but cannot stop another run.
    var sampleStopTarget: SampleGrid.Source? {
        guard let source = currentSampleSource, source == sampleGridSource, sampleGrid?.runID == source.runID,
              monitoringCurrentRun, isTraining, result?.state == .training, result?.runID == source.runID,
              result?.volumeID == source.volumeID else { return nil }
        return source
    }

    /// Reads the grid again. Calls run one after another, never side by side: two at once would
    /// share picture downloads and could undo each other's finished files.
    func refreshSampleGrid() async {
        let earlier = sampleRefresh
        let task = Task {
            await earlier?.value
            await self.readSampleGridOnce()
        }
        sampleRefresh = task
        await task.value
    }

    private func readSampleGridOnce() async {
        // Pictures and checkpoints of another run must never sit under this one, even when
        // this run's own grid cannot be read.
        let origin = currentSampleSource
        if sampleGridSource != origin || sampleGrid?.runID != monitoredRunID {
            sampleGridSource = nil
            sampleGrid = nil
            samplePictures = [:]
            unavailableSamples = []
            sampleReading = nil
            sampleReadingNote = ""
            sampleGridNote = ""
        }
        guard let origin, let agent else {
            if sampleGrid == nil {
                sampleGridNote = "Sample pictures are read from the run's cloud GPU while it is running."
            }
            return
        }
        do {
            let id = origin.runID
            let grid = try await agent.sampleGrid(runID: id)
            guard currentSampleSource == origin, grid.runID == id else { return }
            sampleGridSource = origin
            sampleGrid = grid
            sampleGridNote = ""
            let folder = samplePictureFolder.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for cell in grid.rows.flatMap(\.cells) {
                guard let path = cell.path, samplePictures[path] == nil else { continue }
                guard currentSampleSource == origin else { return }
                let file = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(
                    (path as NSString).pathExtension
                )
                do {
                    try await agent.download(runID: id, path: path, to: file)
                    guard currentSampleSource == origin else { return }
                    let picture = try await cell.isMovie ? Self.firstSampleFrame(file) : file
                    guard currentSampleSource == origin else { return }
                    samplePictures[path] = picture
                    unavailableSamples.remove(path)
                } catch {
                    guard currentSampleSource == origin else { return }
                    unavailableSamples.insert(path)
                    sampleGridNote = error.localizedDescription
                }
            }
        } catch {
            guard currentSampleSource == origin else { return }
            sampleGridNote = error.localizedDescription
        }
    }

    /// Keep one picture per prompt for both the grid and the assistant.
    private static func firstSampleFrame(_ movie: URL) async throws -> URL {
        defer { try? FileManager.default.removeItem(at: movie) }
        let frame = try await MediaEditor.frame(url: movie, seconds: 0)
        let picture = movie.appendingPathExtension("png")
        try MediaEditor.png(frame.image).write(to: picture, options: .atomic)
        return picture
    }

    /// Asks the assistant where the training first shows and where it first gets worse. The
    /// reading is shown beside the grid; it selects and stops nothing.
    func readSampleGrid(endpoint: ResolvedEndpoint) async {
        guard let grid = sampleGrid, let origin = sampleGridSource, currentSampleSource == origin,
              !isReadingSamples else { return }
        isReadingSamples = true
        defer { isReadingSamples = false }
        do {
            let reading = try await SampleGridCritic(endpoint: endpoint).read(grid, pictures: samplePictures)
            guard currentSampleSource == origin else { return }
            sampleReading = reading
            sampleReadingNote = ""
        } catch {
            guard currentSampleSource == origin else { return }
            sampleReading = nil
            sampleReadingNote = error.localizedDescription
        }
    }

    private var keptPlace: String {
        usesTemporaryStorage ? "on the cloud GPU until it stops" : "on this run's saved storage"
    }

    /// Keeps a row's checkpoint from the trainer's pruning. Returns whether it is now kept.
    @discardableResult
    func keepCheckpoint(_ row: SampleGrid.Row, refresh: Bool = true) async -> Bool {
        // The row must belong to the run on screen: a checkpoint path of another run means nothing here.
        guard let origin = sampleGridSource, currentSampleSource == origin, sampleGrid?.runID == origin.runID,
              sampleGrid?.rows.contains(row) == true else {
            message = "These sample pictures are not from the run on screen. Refresh them, then keep a checkpoint."
            return false
        }
        guard let id = monitoredRunID, let agent, hasRunningPod, let checkpoint = row.checkpoint else {
            message = row.checkpoint == nil
                ? "\(row.title) has no saved checkpoint to keep: the trainer has already removed it."
                : "Connect this run's cloud GPU to keep a checkpoint."
            return false
        }
        do {
            _ = try await agent.keepCheckpoint(runID: id, path: checkpoint)
            if refresh { await refreshSampleGrid() }
            message = "\(row.title) is kept \(keptPlace). The trainer will not remove it."
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    /// Keeps the chosen checkpoint, then stops the cloud GPU. Nothing is stopped unless the keep
    /// succeeded, and what the provider confirmed about the stop is reported as it is.
    func keepAndStop(_ row: SampleGrid.Row, confirmed: SampleGrid.Source) async {
        guard confirmed == sampleStopTarget, !isStopping else {
            message = "Select the current training run before keeping a checkpoint and stopping its cloud GPU."
            return
        }
        guard await keepCheckpoint(row, refresh: false) else {
            message += " The cloud GPU was not stopped and is still billing."
            return
        }
        // Stopping now would leave a finished result unsaved. Agreeing to keep a checkpoint is not
        // agreeing to that, so the stop is left to Stop everything, which asks about it by name.
        guard !resultNeedsSaving else {
            message = "\(row.title) is kept \(keptPlace). The cloud GPU was not stopped and is "
                + "still billing: this run has a finished result that is not saved yet. Save it first, or use "
                + "Stop everything to stop without it."
            return
        }
        await stopEverything(forSample: confirmed)
        message = (usesTemporaryStorage ? "" : "\(row.title) is kept \(keptPlace). ") + message
    }
}
