import Foundation

extension CockpitPodProtection {
    /// A render rental finishes what it was sent without Studio, so it gets longer than one Studio drives.
    var need: RentalNeed {
        keepsRunningWhenIdle == true ? .untilSpendingLimit : .rendering
    }

    func stopTime(at now: Date, spent: Double? = nil) -> RentalStopTime {
        RentalStopTime(
            need: need, now: now, spendingLeft: spendingLimitUSD - (spent ?? minimumSpentUSD),
            hourlyRate: hourlyRateUSD
        )
    }
}

extension CockpitPodRental {
    /// Part of every rental check: RunPod's stop time stays ahead of the work while Studio is open. When Studio
    /// closes or the Mac sleeps, nothing moves it any more and RunPod ends the rental.
    func keepStopTime(
        _ current: RentedPod, provider: RunPodProvider, policy: CockpitPodProtection, spent: Double
    ) async {
        let now = clock()
        // A rental out of money is about to be stopped by the spending check.
        guard spent < policy.spendingLimitUSD,
              let date = policy.stopTime(at: now, spent: spent).change(from: current.stopDate, need: policy.need),
              stopTimeAttempt.mayAsk(at: now) else { return }
        do {
            let updated = try await provider.confirmStopTime(id: current.id, at: date)
            recordStopTime(updated.stopAt, of: current.id)
            stopTimeAttempt.succeeded()
        } catch is CancellationError {} catch {
            stopTimeAttempt.failed(error, stop: current.stopDate, at: now)
        }
    }
}
