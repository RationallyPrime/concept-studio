import ConceptCore
import Foundation

/// How long a training run takes, from the values the run is sent and the speeds in the model table.
struct TrainingTimeEstimate: Equatable {
    /// Nobody has timed these, so they are slow on purpose.
    static let unmeasuredImageSeconds = 5.0
    static let unmeasuredClipSeconds = 15.0
    /// A measurement from another GPU, or one whose GPU was not written down.
    static let otherGPUFactor = 2.0
    /// Renting, starting the image and uploading the pictures.
    static let startSeconds = 20.0 * 60
    static let downloadGBPerSecond = 0.05
    static let sampleSeconds = 60.0
    /// Writing the last checkpoint and copying the adapter off the GPU.
    static let savingSeconds = 20.0 * 60
    static let room = 1.5

    let steps: Int
    /// Cautious seconds for one step at this batch size and picture size.
    let secondsPerStep: Double
    /// The measured range on this GPU, for the price shown; nil without a measurement.
    let measuredRange: ClosedRange<Double>?
    /// Before the first step: starting, downloading the model and drawing class pictures.
    let setup: TimeInterval
    let sampling: TimeInterval

    init(row: ModelRow, params: JSONObject, containsVideo: Bool, gpuID: String?) {
        steps = max(0, params["steps"]?.intValue ?? 0)
        let batch = max(1, params["batch_size"]?.intValue ?? 1)
            * max(1, params["gradient_accumulation"]?.intValue ?? 1)
        let sizes = params["resolution"]?.arrayValue?.compactMap(\.intValue)
            ?? [params["resolution"]?.intValue].compactMap(\.self)
        let largest = Double(sizes.max() ?? 0), usual = Double(row.resolution.defaults.max() ?? 1)
        let work = Double(batch) * max(1, largest * largest / (usual * usual))
        if let speed = row.gpu.speed(containsVideo: containsVideo) {
            measuredRange = speed.low * work ... speed.high * work
            let sameGPU = speed.gpu.map { gpuID?.contains($0) == true } ?? false
            secondsPerStep = speed.high * work * (sameGPU ? 1 : Self.otherGPUFactor)
        } else {
            measuredRange = nil
            secondsPerStep = work * (containsVideo ? Self.unmeasuredClipSeconds : Self.unmeasuredImageSeconds)
        }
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

        init(_ entry: TableObject) throws {
            let media = try entry.string("media")
            low = try entry.double("low")
            high = try entry.double("high")
            gpu = try entry.optionalString("gpu")
            clips = media == "clips"
            guard clips || media == "images", low > 0, high >= low else {
                throw ModelTableError("\(entry.path) needs images or clips and a range above zero")
            }
        }
    }
}
