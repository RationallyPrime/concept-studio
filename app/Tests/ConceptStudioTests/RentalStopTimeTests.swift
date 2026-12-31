import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization
import Testing

struct RentalStopTimeArithmeticTests {
    let now = watchdogBillingDate

    @Test func aStopTimeCoversTheWorkButNeverMoreThanTheMoneyLeft() {
        let covered = RentalStopTime(
            need: .training(3 * 3600, measured: false), now: now, spendingLeft: 10, hourlyRate: 2
        )
        #expect(covered.date == now.addingTimeInterval(3 * 3600))
        #expect(covered.mostUSD == 6 && !covered.endsAtSpendingLimit)
        let short = RentalStopTime(need: .training(3 * 3600, measured: false), now: now, spendingLeft: 4, hourlyRate: 2)
        #expect(short.date == now.addingTimeInterval(2 * 3600))
        #expect(short.mostUSD == 4 && short.endsAtSpendingLimit)
        let kept = RentalStopTime(need: .untilSpendingLimit, now: now, spendingLeft: 10, hourlyRate: 2)
        #expect(kept.date == now.addingTimeInterval(5 * 3600))
        // RunPod refuses a time that has passed, so spent money still leaves one it accepts.
        let spent = RentalStopTime(need: .attended, now: now, spendingLeft: -1, hourlyRate: 2)
        #expect(spent.date > now && spent.mostUSD == 0)
    }

    @Test func aStopTimeMovesEarlierOnlyForARunWithAKnownSpeed() {
        func change(_ need: RentalNeed, from hours: Double) -> Date? {
            RentalStopTime(need: need, now: now, spendingLeft: 100, hourlyRate: 1)
                .change(from: now.addingTimeInterval(hours * 3600), need: need)
        }
        #expect(change(.attended, from: 5) == nil)
        #expect(change(.training(3600, measured: false), from: 5) == nil)
        #expect(change(.training(3600, measured: true), from: 5) == now.addingTimeInterval(3600))
        #expect(change(.training(3600, measured: true), from: 1.5) == nil)
        #expect(change(.attended, from: 1.95) == nil)
        #expect(change(.attended, from: 1) == now.addingTimeInterval(2 * 3600))
        // Half an hour of money ends the GPU in half an hour, whatever the work needs.
        for need in [RentalNeed.attended, .training(3600, measured: false), .untilSpendingLimit] {
            let stop = RentalStopTime(need: need, now: now, spendingLeft: 0.5, hourlyRate: 1)
            #expect(stop.change(from: now.addingTimeInterval(7200), need: need) == now.addingTimeInterval(1800))
            #expect(stop.change(from: now.addingTimeInterval(1830), need: need) == nil)
        }
    }

    private func estimate(
        _ model: String, _ changes: [String: JSONValue] = [:], video: Bool = false, gpu: String? = nil
    ) throws -> TrainingTimeEstimate {
        var params: JSONObject = ["steps": .int(1000), "batch_size": .int(1), "gradient_accumulation": .int(1)]
        for (key, value) in changes {
            params[key] = value
        }
        let row = try #require(ModelTable.shared.row(id: model))
        return TrainingTimeEstimate(row: row, params: params, containsVideo: video, gpuID: gpu)
    }

    @Test func aRunsLengthFollowsItsStepsBatchPictureSizeAndGPU() throws {
        let measured = try estimate("minimax-h3", gpu: CockpitRentalWire.proGPU)
        #expect(measured.secondsPerStep == 0.65)
        #expect(try estimate("minimax-h3", gpu: "NVIDIA H200").secondsPerStep == 1.3)
        let heavier = try estimate("minimax-h3", [
            "batch_size": .int(2), "gradient_accumulation": .int(3),
        ], gpu: CockpitRentalWire.proGPU)
        #expect(abs(heavier.secondsPerStep - 3.9) < 0.0001)
        let larger = try estimate("minimax-h3-image", ["resolution": .array([.int(1024), .int(2048)])])
        #expect(larger.measuredRange == nil)
        #expect(larger.secondsPerStep == 4 * TrainingTimeEstimate.unmeasuredImageSeconds)
        // A speed measured on pictures says nothing about clips.
        let clips = try estimate("qwen-image-2.1", video: true)
        #expect(clips.measuredRange == nil && clips.secondsPerStep == TrainingTimeEstimate.unmeasuredClipSeconds)
        let samples = try estimate("minimax-h3", [
            "sample_every": .int(250), "sample_prompts": .array([.string("a"), .string("b")]),
        ])
        #expect(samples.sampling == 10 * TrainingTimeEstimate.sampleSeconds)
        #expect(measured.needed > measured.expected && measured.expected > 1000 * 0.65)
    }

    @Test func realSpeedComesFromTheSlowerOfTheWholeRunAndItsLastStretch() {
        func points(_ seconds: (Int) -> Double) -> [TrainingPoint] {
            var at = 1000.0
            return (0 ... 120).map { step in
                at += seconds(step)
                return TrainingPoint(step: step, loss: 1, wallTime: at)
            }
        }
        let start = Date(timeIntervalSince1970: 1000)
        let slowing = TrainingTimeEstimate.observedSpeed(points { $0 > 60 ? 4 : 1 }, since: start)
        #expect(slowing == 4)
        let quicker = TrainingTimeEstimate.observedSpeed(points { $0 > 60 ? 1 : 4 }, since: start)
        #expect((quicker ?? 0) > 2)
        #expect(TrainingTimeEstimate.observedSpeed(Array(points { _ in 1 }.prefix(5)), since: start) == nil)
        // Points from before this rental, and points without a time, say nothing.
        #expect(TrainingTimeEstimate.observedSpeed(points { _ in 1 }, since: .distantFuture) == nil)
        #expect(TrainingTimeEstimate.observedSpeed([.init(step: 1, loss: 1), .init(step: 99, loss: 1)], since: start)
            == nil)
    }
}

@MainActor
private final class RentalFixture {
    let transport = UnreachableAgentTransport(agentAvailable: true)
    let preferences = IsolatedDefaults()
    var now = watchdogBillingDate
    private(set) var workspace: GPUWorkspace!

    init(volume: String = "", budget: Double = 10, hubToken: String = "") async throws {
        workspace = makeWorkspace(transport, preferences.defaults, billingDate: { [unowned self] in
            MainActor.assumeIsolated { self.now }
        })
        try workspace.configure(runpodKey: "synthetic-key", hubToken: hubToken, imageName: "")
        workspace.chooseTrainingModel(ungatedModel)
        workspace.budget = budget
        workspace.datasetItemCount = 20
        await workspace.refreshOffers()
        workspace.chooseStorage(volume)
        workspace.selectAvailableOffer()
    }

    func rent() async {
        await workspace.rent()
        await endMonitor()
    }

    func endMonitor() async {
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
    }

    func providerStopTime() async -> Date? {
        await RunPodTime.date(transport.stopAt.stringValue)
    }
}

/// A stand-in RunPod keeps the stop time as the real one does: create, start and PATCH set it, a stop clears it.
@MainActor
struct RentalStopTimeTests {
    @Test func rentingSendsTheStopTimeThatWasShown() async throws {
        let fixture = try await RentalFixture()
        let gpu = try #require(fixture.workspace)
        let shown = gpu.plannedStopTime(spendingLeft: gpu.budget, hourlyRate: gpu.quotedHourlyRate)
        #expect(!shown.endsAtSpendingLimit && shown.mostUSD < gpu.budget)
        await fixture.rent()
        let body = try #require(await fixture.transport.createBodies.last)
        #expect(RunPodTime.date(body["stopAt"]?.stringValue) == shown.date)
        #expect(gpu.pod?.stopDate == shown.date)
        #expect(await fixture.transport.stopTimeBodies.isEmpty)
        #expect(gpu.stopTimeSummary != nil)
    }

    @Test func aSmallSpendingLimitEndsTheRentalFirstAndSaysSoBeforehand() async throws {
        let fixture = try await RentalFixture(budget: 0.5)
        let gpu = try #require(fixture.workspace)
        #expect(gpu.spendingLimitWarning(hourlyRate: 1, limit: 0.5, items: 20) != nil)
        #expect(gpu.spendingLimitWarning(hourlyRate: 1, limit: 100, items: 20) == nil)
        await fixture.rent()
        #expect(await fixture.providerStopTime() == fixture.now.addingTimeInterval(1800))
        // Raising the limit gives the GPU the time its work needs.
        gpu.raiseBudget(to: 10)
        await gpu.refresh()
        #expect(await fixture.providerStopTime() == fixture.now.addingTimeInterval(2 * 3600))
    }

    @Test func aCaptioningRentalGetsAShortTimeThatStudioKeepsAhead() async throws {
        let fixture = try await RentalFixture()
        let gpu = try #require(fixture.workspace)
        gpu.rentsCaptionServer = true
        gpu.selectAvailableOffer()
        await fixture.rent()
        #expect(await fixture.providerStopTime() == fixture.now.addingTimeInterval(2 * 3600))
        fixture.now.addTimeInterval(3600)
        await gpu.refresh()
        #expect(await fixture.providerStopTime() == fixture.now.addingTimeInterval(2 * 3600))
    }

    @Test func startingAStoppedGPUBringsANewStopTime() async throws {
        let fixture = try await RentalFixture(volume: "test")
        let gpu = try #require(fixture.workspace)
        await fixture.rent()
        await gpu.stopEverything()
        #expect(!gpu.hasRunningPod)
        #expect(await fixture.providerStopTime() == nil)
        fixture.now.addTimeInterval(3 * 24 * 3600)
        await gpu.startStoppedComputer()
        await fixture.endMonitor()
        #expect(gpu.hasRunningPod)
        let start = try #require(await fixture.transport.startBodies.last)
        let stop = try #require(RunPodTime.date(start["stopAt"]?.stringValue))
        #expect(stop > fixture.now)
    }

    @Test func aRentalWithoutAStopTimeGetsOneAndARefusalIsShownWithoutHammering() async throws {
        let fixture = try await RentalFixture()
        let gpu = try #require(fixture.workspace)
        await fixture.rent()
        await fixture.transport.dropStopTime()
        await fixture.transport.answerStopTime(409)
        await gpu.refresh()
        await gpu.refresh()
        #expect(await fixture.transport.stopTimeBodies.count == 1)
        #expect(gpu.hasRunningPod && gpu.stopTimeSummary == nil)
        #expect(gpu.stopTimeAttempt.problem?.contains("no stop time") == true)
        await fixture.transport.answerStopTime(200)
        fixture.now.addTimeInterval(61)
        await gpu.refresh()
        #expect(await fixture.providerStopTime() != nil)
        #expect(gpu.stopTimeAttempt.problem == nil)
    }

    @Test func aRunSlowerThanEstimatedKeepsItsGPUUpToTheSpendingLimit() async throws {
        let fixture = try await RentalFixture(budget: 30, hubToken: "fixture-hub")
        let gpu = try #require(fixture.workspace)
        await fixture.rent()
        gpu.runBudget = 30
        await gpu.train(datasetRepo: "synthetic/pictures")
        await fixture.endMonitor()
        #expect(gpu.failure == nil && gpu.isTraining)
        let agreed = try #require(await fixture.providerStopTime())
        let steps = try #require(gpu.runHistory.last).targetSteps

        func report(secondsPerStep: Double) {
            let began = fixture.now.timeIntervalSince1970
            gpu.points = (0 ... 20).map {
                TrainingPoint(step: $0, loss: 1, wallTime: began + Double($0) * secondsPerStep)
            }
        }
        let limitEnds = fixture.now.addingTimeInterval(30 * 3600)
        report(secondsPerStep: 2 * agreed.timeIntervalSince(fixture.now) / Double(steps))
        try await gpu.keepStopTime(provider: #require(gpu.provider))
        let extended = try #require(await fixture.providerStopTime())
        #expect(extended > agreed && extended < limitEnds)

        report(secondsPerStep: 100_000)
        try await gpu.keepStopTime(provider: #require(gpu.provider))
        #expect(await fixture.providerStopTime() == limitEnds)
    }

    @Test func aRunWithASmallerLimitOfItsOwnStopsTheGPUSooner() async throws {
        let fixture = try await RentalFixture(budget: 10, hubToken: "fixture-hub")
        let gpu = try #require(fixture.workspace)
        await fixture.rent()
        let agreed = try #require(await fixture.providerStopTime())
        gpu.runBudget = 0.5
        await gpu.train(datasetRepo: "synthetic/pictures")
        await fixture.endMonitor()
        #expect(gpu.failure == nil && gpu.isTraining)
        let limited = fixture.now.addingTimeInterval(1800)
        #expect(await fixture.providerStopTime() == limited && limited < agreed)
        // The next check must not hand the time back.
        try await gpu.keepStopTime(provider: #require(gpu.provider))
        #expect(await fixture.providerStopTime() == limited)
    }

    @Test func trainingWaitsForAStopTimeRunPodHasConfirmed() async throws {
        let fixture = try await RentalFixture(hubToken: "fixture-hub")
        let gpu = try #require(fixture.workspace)
        await fixture.rent()
        await fixture.transport.dropStopTime()
        await fixture.transport.answerStopTime(503)
        gpu.pod?.stopAt = nil
        await gpu.train(datasetRepo: "synthetic/pictures")
        await fixture.endMonitor()
        #expect(gpu.failure?.contains("Training did not start") == true)
        #expect(await fixture.transport.starts.isEmpty)
        #expect(gpu.runHistory.isEmpty && gpu.hasRunningPod)
    }

    @Test func aGPUFoundStoppedAfterItsStopTimeIsNotChargedForTheTimeSince() async throws {
        let fixture = try await RentalFixture()
        let gpu = try #require(fixture.workspace)
        await fixture.rent()
        let stop = try #require(gpu.pod?.stopDate)
        let hours = stop.timeIntervalSince(fixture.now) / 3600
        await fixture.transport.stopOutside()
        fixture.now.addTimeInterval(48 * 3600)
        await gpu.refresh()
        #expect(!gpu.hasRunningPod && gpu.message.contains("at its stop time"))
        #expect(gpu.elapsedCost >= hours && gpu.elapsedCost < hours + 0.1)
    }

    @Test func aRenderRentalIsRentedRenewedAndRestartedWithAStopTime() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let now = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let wire = CockpitRentalWire()
        let rental = CockpitPodRentalTests.model(preferences.defaults, wire: wire, clock: { now.withLock { $0 } })
        rental.spendingLimit = 50
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        await rental.rent(rental.quote(offer))
        func stopTime() async -> Date? {
            await RunPodTime.date(wire.stopAt.stringValue)
        }
        let lease = RentalNeed.rendering.seconds
        #expect(await stopTime() == now.withLock { $0 }.addingTimeInterval(lease))
        now.withLock { $0.addTimeInterval(1800) }
        await rental.refresh()
        #expect(await stopTime() == now.withLock { $0 }.addingTimeInterval(lease))
        #expect(await rental.stop())
        #expect(await stopTime() == nil)
        await rental.resume(rental.quote(offer))
        #expect(await stopTime() == now.withLock { $0 }.addingTimeInterval(lease))
    }
}
