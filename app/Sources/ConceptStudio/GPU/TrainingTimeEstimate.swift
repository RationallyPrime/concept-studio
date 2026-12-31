import ConceptCore
import Foundation

/// How long a training run takes, from the values the run is sent and the speeds in the model table.
struct TrainingTimeEstimate: Equatable {
    /// Nobody has timed these, so they are slow on purpose.
    static let unmeasuredImageSeconds = 5.0
    static let unmeasuredClipSeconds = 15.0
    /// A measurement from another GPU, or one whose GPU was not written down.
    static let otherGPUFactor = 2.0
    /// A clip longer than any timed one: up to this much slower for each frame.
    static let longerClipFactor = 2.0
    /// Renting, starting the image and uploading the pictures.
    static let startSeconds = 20.0 * 60
    static let downloadGBPerSecond = 0.05
    static let sampleSeconds = 60.0
    /// Writing the last checkpoint and copying the adapter off the GPU.
    static let savingSeconds = 20.0 * 60
    static let room = 1.5

    let steps: Int
    /// Cautious seconds for one step at this batch size and picture size: the average over the set's pictures and
    /// clips, since a step on a clip takes many times longer.
    let secondsPerStep: Double
    /// The steps in which every picture and clip has had its turn; 0 for pictures alone, whose steps are all alike.
    let stepsPerPass: Double
    /// The measured range, for the price shown; nil without a measurement of such pictures and clips.
    let measuredRange: ClosedRange<Double>?
    /// Before the first step: starting, downloading the model and drawing class pictures.
    let setup: TimeInterval
    let sampling: TimeInterval

    init(row: ModelRow, params: JSONObject, media: TrainingMedia, gpuID: String?) {
        steps = max(0, params["steps"]?.intValue ?? 0)
        let batch = max(1, params["batch_size"]?.intValue ?? 1)
            * max(1, params["gradient_accumulation"]?.intValue ?? 1)
        let sizes = params["resolution"]?.arrayValue?.compactMap(\.intValue)
            ?? [params["resolution"]?.intValue].compactMap(\.self)
        let largest = Double(sizes.max() ?? 0), usual = Double(row.resolution.defaults.max() ?? 1)
        let work = Double(batch) * max(1, largest * largest / (usual * usual))
        // Class pictures take every other step, so clips are in at most half of them.
        let turns = params["regularization"]?.objectValue == nil ? 1.0 : 2.0
        let pace = Pace(row: row, media: media, clipTurns: 1 / turns, gpuID: gpuID)
        secondsPerStep = pace.cautious * work
        measuredRange = pace.measured.map { $0.lowerBound * work ... $0.upperBound * work }
        let pass = turns * Double(media.count * max(1, sizes.count)) / Double(batch)
        stepsPerPass = media.containsVideo ? pass : 0
        let classPictures = params["regularization"]?.objectValue?["images"]?.intValue ?? 0
        setup = Self.startSeconds + row.source.firstDownloadGB / Self.downloadGBPerSecond
            + Double(classPictures) * (row.regularization?.secondsPerImage ?? Self.sampleSeconds)
        let every = params["sample_every"]?.intValue ?? 0
        let prompts = params["sample_prompts"]?.arrayValue?.count ?? 0
        sampling = every > 0 ? Double((steps / every + 1) * prompts) * Self.sampleSeconds : 0
    }

    /// The whole run, without room to spare.
    var expected: TimeInterval {
        setup + Double(steps) * secondsPerStep + sampling + Self.savingSeconds
    }

    /// What the stop time covers.
    var needed: TimeInterval {
        expected * Self.room
    }

    /// What a run still needs after `step`, at the speed it really shows.
    func needed(after step: Int, secondsPerStep real: Double) -> TimeInterval {
        let left = Double(max(0, steps - step))
        let samplesLeft = steps > 0 ? sampling * left / Double(steps) : 0
        return (left * real + samplesLeft + Self.savingSeconds) * Self.room
    }

    /// The speed to go by after `step` steps. A few steps can miss the clips, so until each picture and clip has had
    /// its turn a quick start doesn't bring the stop time forward.
    func trusted(_ real: Double, after step: Int) -> Double {
        Double(step) < stepsPerPass ? max(real, secondsPerStep) : real
    }

    /// The run's real seconds per step, from when its measurements were made: the slower of the whole attempt and
    /// its last stretch. Nil until enough steps have passed to tell.
    static func observedSpeed(_ points: [TrainingPoint], since start: Date) -> Double? {
        let timed = points.filter { ($0.wallTime ?? 0) >= start.timeIntervalSince1970 }
        func pace(_ points: some BidirectionalCollection<TrainingPoint>) -> Double? {
            guard let first = points.first, let last = points.last, let began = first.wallTime,
                  let ended = last.wallTime, last.step - first.step >= 10, ended > began else { return nil }
            return (ended - began) / Double(last.step - first.step)
        }
        guard let whole = pace(timed) else { return nil }
        return max(whole, pace(timed.suffix(50)) ?? 0)
    }
}

/// Seconds for one step at batch 1, averaged over a set's pictures and clips.
private struct Pace {
    var cautious = 0.0
    /// Nil once any part of the set is unlike what was timed.
    var measured: ClosedRange<Double>?

    /// `clipTurns` is the share of steps that look at the set itself; the others look at class pictures. Clips count
    /// as often as pictures. MiniMax H3 shows pictures once for each size and clips once, so this errs on the slow
    /// side.
    init(row: ModelRow, media: TrainingMedia, clipTurns: Double, gpuID: String?) {
        let picture = Self.picture(row: row, gpuID: gpuID)
        let each = clipTurns / Double(max(1, media.count))
        let pictureShare = 1 - each * Double(media.clipFrames.count)
        cautious = picture.cautious * pictureShare
        var low = 0.0, high = 0.0, known = pictureShare <= 0 || picture.measured != nil
        if let range = picture.measured {
            low = range.lowerBound * pictureShare
            high = range.upperBound * pictureShare
        }
        for frames in media.clipFrames {
            let clip = Self.clip(frames: frames, row: row, gpuID: gpuID)
            // A clip is never quicker than a picture.
            cautious += max(clip.cautious, picture.cautious) * each
            guard let range = clip.measured else { known = false; continue }
            low += max(range.lowerBound, picture.measured?.lowerBound ?? 0) * each
            high += max(range.upperBound, picture.measured?.upperBound ?? 0) * each
        }
        measured = known ? low ... max(low, high) : nil
    }

    private init(cautious: Double, measured: ClosedRange<Double>?) {
        self.cautious = cautious
        self.measured = measured
    }

    private static func gpuFactor(_ speed: ModelRow.Speed, gpuID: String?) -> Double {
        let same = speed.gpu.map { gpuID?.contains($0) == true } ?? false
        return same ? 1 : TrainingTimeEstimate.otherGPUFactor
    }

    private static func picture(row: ModelRow, gpuID: String?) -> Pace {
        guard let speed = row.gpu.speed(clips: false) else {
            return Pace(cautious: TrainingTimeEstimate.unmeasuredImageSeconds, measured: nil)
        }
        return Pace(cautious: speed.high * gpuFactor(speed, gpuID: gpuID), measured: speed.low ... speed.high)
    }

    /// Time grows with the frames in a clip. Past the longest timed clip each frame costs more too, because the model
    /// compares every frame with all the others.
    private static func clip(frames: Int?, row: ModelRow, gpuID: String?) -> Pace {
        let longest = VideoTrainingFormat(row: row)?.maximumFrames(available: MediaEditor.maximumVideoFrames)
        let length = Double(frames ?? longest ?? MediaEditor.maximumVideoFrames)
        let speed = row.gpu.speed(clips: true)
        let usual = row.video?.initialFrames ?? MediaEditor.maximumVideoFrames
        let timed = speed?.frames ?? usual ... usual
        let shortest = Double(timed.lowerBound), last = Double(timed.upperBound)
        let growth = min(TrainingTimeEstimate.longerClipFactor, max(1, length / last))
        guard let speed else {
            return Pace(cautious: TrainingTimeEstimate.unmeasuredClipSeconds * length / last * growth, measured: nil)
        }
        let slowest = max(speed.low / shortest, speed.high / last) * length
        let quickest = speed.low / last * length
        return Pace(
            cautious: slowest * growth * gpuFactor(speed, gpuID: gpuID),
            measured: frames != nil && length <= last ? quickest ... slowest : nil
        )
    }
}

/// The price of the training steps themselves, shown only where the table holds a measurement.
struct MeasuredRunCostEstimate: Equatable {
    let lowUSD: Double
    let highUSD: Double

    @MainActor
    static func estimate(for workspace: GPUWorkspace, hourlyRate: Double, itemCount: Int) -> Self? {
        guard !workspace.rentsCaptionServer,
              hourlyRate.isFinite, hourlyRate > 0,
              workspace.gpuCount <= 2,
              workspace.exactModelRow?.recipeStatus == .verified,
              let estimate = workspace.nextRunEstimate(items: itemCount), estimate.steps > 0,
              let range = estimate.measuredRange else { return nil }
        let hours = Double(estimate.steps) / 3600
        let low = max(0.01, hours * range.lowerBound * hourlyRate)
        return Self(lowUSD: low, highUSD: max(low, hours * range.upperBound * hourlyRate))
    }

    var summary: String {
        let lowText = StudioMoney.format(lowUSD)
        let highText = StudioMoney.format(highUSD)
        let range = lowText == highText ? "~\(highText)" : "\(lowText)–\(highText)"
        return "Estimated training compute \(range) · excludes setup, class-image generation and storage"
    }
}

extension ModelRow {
    /// Seconds for one step at batch 1, as a range over the measured runs.
    struct Speed: Sendable, Equatable {
        let clips: Bool
        let low: Double
        let high: Double
        /// Part of RunPod's GPU id, or nil when the GPU was not written down.
        let gpu: String?
        /// The shortest and longest clip timed, or nil when their length was not written down.
        let frames: ClosedRange<Int>?

        init(_ entry: TableObject) throws {
            let media = try entry.string("media")
            low = try entry.double("low")
            high = try entry.double("high")
            gpu = try entry.optionalString("gpu")
            clips = media == "clips"
            guard clips || media == "images", low > 0, high >= low else {
                throw ModelTableError("\(entry.path) needs images or clips and a range above zero")
            }
            guard let lengths = try entry.optionalInts("frames") else { frames = nil; return }
            guard clips, lengths.count == 2, lengths[0] > 0, lengths[1] >= lengths[0] else {
                throw ModelTableError("\(entry.path).frames needs the shortest and longest clip timed")
            }
            frames = lengths[0] ... lengths[1]
        }
    }
}
