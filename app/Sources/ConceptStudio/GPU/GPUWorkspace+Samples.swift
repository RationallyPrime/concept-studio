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

    /// What switching samples on adds to this run, in pictures; the time each takes is not measured.
    var sampleOverhead: String {
        let row = effectiveModelRow
        let total = trainerSteps(items: datasetItemCount)
        let every = row.recipe.checkpoints.editable ? checkpointEvery : min(row.recipe.checkpoints.every, total)
        let pictures = SampleGridPlan.pictures(steps: total, every: every)
        return "Adds \(pictures) pictures to this run: \(SampleGridPlan.columns.count) before training and "
            + "\(SampleGridPlan.columns.count) at each of \(total / max(every, 1)) checkpoints. Training pauses "
            + "while each is drawn, and the cloud GPU bills for that time. How long a picture takes on this "
            + "model has not been measured."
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
        if sampleGrid?.runID != monitoredRunID {
            sampleGrid = nil
            samplePictures = [:]
            sampleReading = nil
            sampleReadingNote = ""
            sampleGridNote = ""
        }
        guard let id = monitoredRunID, let agent, hasRunningPod else {
            if sampleGrid == nil {
                sampleGridNote = "Sample pictures are read from the run's cloud GPU while it is running."
            }
            return
        }
        do {
            let grid = try await agent.sampleGrid(runID: id)
            guard monitoredRunID == id else { return }
            sampleGrid = grid
            sampleGridNote = ""
            let folder = samplePictureFolder.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for path in grid.rows.flatMap(\.cells).compactMap(\.path) where samplePictures[path] == nil {
                let file = folder.appendingPathComponent(path.replacingOccurrences(of: "/", with: "__"))
                // A picture counts only once it has arrived whole.
                let arriving = folder.appendingPathComponent(UUID().uuidString + ".part")
                defer { try? FileManager.default.removeItem(at: arriving) }
                try await agent.download(runID: id, path: path, to: arriving)
                guard monitoredRunID == id else { return }
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: arriving, to: file)
                samplePictures[path] = file
            }
        } catch {
            sampleGridNote = error.localizedDescription
        }
    }

    /// Asks the assistant where the training first shows and where it first gets worse. The
    /// reading is shown beside the grid; it selects and stops nothing.
    func readSampleGrid(endpoint: ResolvedEndpoint) async {
        guard let grid = sampleGrid, !isReadingSamples else { return }
        isReadingSamples = true
        defer { isReadingSamples = false }
        do {
            sampleReading = try await SampleGridCritic(endpoint: endpoint).read(grid, pictures: samplePictures)
            sampleReadingNote = ""
        } catch {
            sampleReading = nil
            sampleReadingNote = error.localizedDescription
        }
    }

    /// Keeps a row's checkpoint from the trainer's pruning. Returns whether it is now kept.
    @discardableResult
    func keepCheckpoint(_ row: SampleGrid.Row) async -> Bool {
        // The row must belong to the run on screen: a checkpoint path of another run means nothing here.
        guard sampleGrid?.runID == monitoredRunID, sampleGrid?.rows.contains(row) == true else {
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
            await refreshSampleGrid()
            message = "\(row.title) is kept on this run's saved storage. The trainer will not remove it."
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    /// Keeps the chosen checkpoint, then stops the cloud GPU. Nothing is stopped unless the keep
    /// succeeded, and what the provider confirmed about the stop is reported as it is.
    func keepAndStop(_ row: SampleGrid.Row) async {
        guard await keepCheckpoint(row) else {
            message += " The cloud GPU was not stopped and is still billing."
            return
        }
        // Stopping now would leave a finished result unsaved. Agreeing to keep a checkpoint is not
        // agreeing to that, so the stop is left to Stop everything, which asks about it by name.
        guard !resultNeedsSaving else {
            message = "\(row.title) is kept on this run's saved storage. The cloud GPU was not stopped and is "
                + "still billing: this run has a finished result that is not saved yet. Save it first, or use "
                + "Stop everything to stop without it."
            return
        }
        await stopEverything()
        message = "\(row.title) is kept on this run's saved storage. " + message
    }
}
