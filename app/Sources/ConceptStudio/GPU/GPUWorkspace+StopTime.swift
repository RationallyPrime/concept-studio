import ConceptCore
import Foundation

/// Who ends a training rental: the spending limit and the idle limit belong to the watchdog on the GPU and to
/// Studio's own checks. Time belongs to RunPod's stop time. It is the one that needs neither Studio nor the GPU's
/// software, so it also covers a sleeping Mac and Community Cloud, which never gets the key to stop itself.
/// Studio's pod check moves it; nothing here runs a timer.
@MainActor
extension GPUWorkspace {
    // MARK: Before renting

    /// The next run's length on the GPU that is rented or selected.
    func nextRunEstimate(items: Int, on offer: GPUOffer? = nil) -> TrainingTimeEstimate? {
        let row = effectiveModelRow
        guard row.recipe.lengthUnit == .steps || items > 0 else { return nil }
        let media = nextTrainingMedia
        return TrainingTimeEstimate(
            row: row,
            params: trainingParams(
                dataset: "estimate",
                inputFacts: (profile, triggerWords, media.containsVideo),
                items: items
            ),
            media: media, gpuID: offer?.gpuID ?? (hasRunningPod ? pod?.gpu.id : selectedOffer?.gpuID)
        )
    }

    var selectedOffer: GPUOffer? {
        offers.first { $0.id == selectedGPU }
    }

    /// What a new or restarted rental is for.
    var plannedNeed: RentalNeed {
        if keepsRunningWhenIdle { return .untilSpendingLimit }
        guard !rentsCaptionServer, let estimate = nextRunEstimate(items: datasetItemCount) else { return .attended }
        return .training(estimate.needed, measured: false)
    }

    /// The stop time of a rental for the next run alone, when no spending limit ends it first.
    func trainingStopTime(on offer: GPUOffer) -> RentalStopTime? {
        nextRunEstimate(items: datasetItemCount, on: offer).map {
            RentalStopTime(
                need: .training($0.needed, measured: false), now: billingDate(), spendingLeft: .infinity,
                hourlyRate: offer.price * Double(gpuCount)
            )
        }
    }

    /// The stop time to rent with, shown before renting and sent in the same request.
    func plannedStopTime(spendingLeft: Double, hourlyRate: Double) -> RentalStopTime {
        RentalStopTime(need: plannedNeed, now: billingDate(), spendingLeft: spendingLeft, hourlyRate: hourlyRate)
    }

    func stopTimeReason(_ stop: RentalStopTime) -> String {
        let timed = nextRunEstimate(items: datasetItemCount)?.measuredRange != nil
        let length = stop.endsAtSpendingLimit ? "Your spending limit ends it then. "
            : plannedNeed == .attended ? ""
            : "That covers the run with half as much time again to spare. "
            + (timed ? "" : "Nobody has timed a run like this yet, so the time is a careful guess. ")
        return length + "RunPod stops it even with Studio closed or this Mac asleep. Studio moves the time later if "
            + "the work needs it, never past your limit. Saved storage is billed separately."
    }

    /// Nil when the limit covers the run as estimated; otherwise what is likely to happen.
    func spendingLimitWarning(hourlyRate: Double, limit: Double, items: Int) -> String? {
        guard !rentsCaptionServer, hourlyRate > 0, limit > 0, let estimate = nextRunEstimate(items: items),
              estimate.expected > limit / hourlyRate * 3600 else { return nil }
        return "Your limit pays for about \(Self.hours(limit / hourlyRate * 3600)). This run may need about "
            + "\(Self.hours(estimate.expected)), so the GPU could stop before training ends. "
            + (nextTrainingMedia.containsVideo
                ? "Clips take the most time. Raise the limit, train fewer steps or use shorter clips."
                : "Raise the limit or train fewer steps.")
    }

    static func hours(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 90 { return "\(minutes) minutes" }
        return (seconds / 3600).formatted(.number.precision(.fractionLength(0 ... 1))) + " hours"
    }

    // MARK: While it runs

    /// What the running rental needs now.
    var currentNeed: RentalNeed {
        if keepsRunningWhenIdle { return .untilSpendingLimit }
        if let run = activeBudgetedRun, activeReportRunID == nil {
            let estimate = TrainingTimeEstimate(
                row: run.effectiveModelRow(in: modelTable), params: run.params,
                media: run.trainingMedia, gpuID: pod?.gpu.id
            )
            if runID == run.runID, let last = points.last, let saved,
               let speed = TrainingTimeEstimate.observedSpeed(points, since: saved.started) {
                let started = saved.started.timeIntervalSince1970
                let first = points.first { ($0.wallTime ?? 0) >= started } ?? last
                let trusted = estimate.trusted(speed, after: last.step - first.step)
                return .training(estimate.needed(after: last.step, secondsPerStep: trusted), measured: true)
            }
            return .training(estimate.needed, measured: false)
        }
        let worksAlone = isProductionLease || activeReportRunID != nil
            || serviceInventory?.contains { $0.hasGPUWork && $0.name != "vllm" } == true
        return worksAlone ? .rendering : .attended
    }

    /// Part of every pod check: gives a rental without a stop time one, and moves the time when the work needs it.
    func keepStopTime(provider: any GPUProvider) async {
        guard hasRunningPod, !isStopping, saved?.stopAwaitingReadback != true, let pod,
              let policy = desiredWatchdogPolicy else { return }
        let now = billingDate(), need = currentNeed
        let wanted = RentalStopTime(
            need: need, now: now, spendingLeft: policy.budgetUSD - estimatedPodCost(at: now),
            hourlyRate: max(pod.cost, policy.hourlyRateUSD)
        )
        guard let date = wanted.change(from: pod.stopDate, need: need), stopTimeAttempt.mayAsk(at: now) else { return }
        try? await setStopTime(date, on: pod, provider: provider)
    }

    /// Training starts only on a GPU whose stop time RunPod has confirmed for this run.
    func requireStopTime(params: JSONObject, media: TrainingMedia, budget: (
        cap: Double,
        baseline: Double
    )) async throws {
        guard !demoMode, let provider, let pod, let saved else { return }
        let estimate = TrainingTimeEstimate(
            row: effectiveModelRow, params: params, media: media, gpuID: pod.gpu.id
        )
        let need = keepsRunningWhenIdle ? RentalNeed.untilSpendingLimit : .training(estimate.needed, measured: false)
        let now = billingDate()
        let wanted = RentalStopTime(
            need: need, now: now,
            spendingLeft: min(saved.budget, budget.baseline + budget.cap) - estimatedPodCost(at: now),
            hourlyRate: max(pod.cost, saved.hourlyRate)
        )
        guard let date = wanted.change(from: pod.stopDate, need: need) else { return }
        message = "Setting the time RunPod stops this GPU."
        do { try await setStopTime(date, on: pod, provider: provider) } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StudioError.message(
                "Training did not start, because RunPod could not set a stop time that covers it. "
                    + "Without one this GPU could stop too early or keep billing. Try again. "
                    + error.localizedDescription
            )
        }
    }

    private func setStopTime(_ date: Date, on pod: RentedPod, provider: any GPUProvider) async throws {
        let account = runpodKeyFingerprint
        do {
            let updated = try await provider.confirmStopTime(id: pod.id, at: date)
            guard self.pod?.id == pod.id, account == runpodKeyFingerprint else { throw CancellationError() }
            self.pod?.stopAt = updated.stopAt
            stopTimeAttempt.succeeded()
            persist()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard self.pod?.id == pod.id else { throw CancellationError() }
            stopTimeAttempt.failed(error, stop: pod.stopDate, at: billingDate())
            throw error
        }
    }

    /// One plain sentence on when the running GPU ends at the latest.
    var stopTimeSummary: String? {
        guard hasRunningPod, !demoMode, let stop = pod?.stopDate else { return nil }
        return "RunPod stops this GPU at \(RunPodTime.clock(stop, now: billingDate())) at the latest, even with Studio "
            + "closed or this Mac asleep. While Studio is open it moves that time if the work needs longer, "
            + "but never past your spending limit."
    }
}
