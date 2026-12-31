import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("failures in plain words")
@MainActor
struct FailureExplanationTests {
    @Test func theRealMessagesAreKnown() {
        let studio: [(any Error, FailureCharge?, String)] = [
            (CockpitPodRejection(status: 402), .refused, "Your RunPod balance is too low."),
            (RunPodServerless.NoWorkerPlace(limit: 5), .notSent, "RunPod has no free worker place for this job."),
            (RenderModelGated(repo: "maker/model"), .notSent, "Your Hugging Face account can’t open this model yet."),
            (
                ModelError.http(status: 401, body: #"{"error":{"message":"bad"}}"#),
                .refused,
                "The model service did not accept your key."
            ),
            (
                ModelError.http(status: 429, body: "slow down"),
                .refused,
                "The model service is busy, or is limiting how fast you can ask."
            ),
            (ModelError.http(status: 500, body: "oops"), .unsure, "The service had a problem."),
            (
                StudioError.message("Private render submission returned HTTP 422."),
                .refused,
                "RunPod did not accept the job."
            ),
            // RunPod may have taken the job, so this must not read as an invitation to pay twice.
            (
                StudioError.message("Private render submission returned HTTP 408."),
                .stillBilling,
                "RunPod did not say whether it took the job."
            ),
            (HubError.http(status: 401, body: "no"), nil, "Hugging Face refused the request."),
            (
                ModelError.transport("The request timed out."),
                .unsure,
                "The connection dropped before an answer arrived."
            ),
        ]
        for (error, charge, what) in studio {
            let failure = FailureExplanation.of(StudioSession.describe(error))
            #expect(failure?.what == what, "\(StudioSession.describe(error))")
            #expect(failure?.charge == charge, "\(StudioSession.describe(error))")
            #expect(failure?.isUnknown == false)
        }
        let worker = [
            "Comfy failed to render the take at KSampler: torch.OutOfMemoryError: CUDA out of memory.",
            "Missing or incomplete cached model owner/model.",
            "Staging exhausted the render time limit.",
            StoppedRender(status: .timedOut).localizedDescription,
        ]
        for text in worker {
            let failure = FailureExplanation.of(text, from: .worker)
            #expect(failure?.isUnknown == false, "\(text)")
            #expect(failure?.charge == .workerTime, "\(text)")
            #expect(failure?.details == text)
        }
    }

    /// Studio's own warnings look like a service's. Rewording them would lose what they say about money.
    @Test func aWarningAboutARunningGPUIsNeverCalledFree() {
        let running = "This cloud GPU is running, but no RunPod API key is saved to reach it. "
            + "Add the key under RunPod in Settings."
        #expect(FailureExplanation.of(running) == nil)
        #expect(FailureExplanation.of("The GPU did not confirm the stop request.") == nil)
        let missing = ModelError.missingKey(.anthropic).localizedDescription
        #expect(FailureExplanation.of(missing)?.charge == .notSent)
    }

    @Test func aGatedModelOpensItsOwnPage() {
        let text = RenderModelGated(repo: "maker/model").localizedDescription
        guard case let .link(_, url) = FailureExplanation.of(text)?.fix else {
            Issue.record("No link")
            return
        }
        #expect(url.absoluteString == "https://huggingface.co/maker/model")
    }

    @Test func anUnknownFailureSaysSoAndGuessesNothingAboutMoney() {
        let mac = FailureExplanation.of("Error Domain=Example Code=7")
        #expect(mac?.isUnknown == true)
        #expect(mac?.charge == nil)
        let worker = FailureExplanation.of("KeyError: 'frames'", from: .worker)
        #expect(worker?.isUnknown == true)
        #expect(worker?.charge == .unsure)
        #expect(worker?.details == "KeyError: 'frames'")
    }

    /// A worker's 401 is about the worker's download, never about the person's model key.
    @Test func aWorkerRefusalIsNotAModelKeyProblem() {
        let failure = FailureExplanation.of("requests.HTTPError: 401 Client Error: Unauthorized", from: .worker)
        #expect(failure?.what == "Hugging Face refused the request.")
        #expect(failure?.charge == .workerTime)
    }

    @Test func studiosOwnSentencesAreShownAsWritten() {
        for text in [
            "Add a concept before opening GPU training controls.",
            "The shot changed. Review the LTX frames again.",
            "Restore the original picture from this batch.",
        ] {
            #expect(FailureExplanation.of(text) == nil, "\(text)")
        }
        let job = FailureExplanation.of("Preparation ended before submission.", from: .worker, cost: 0.4)
        #expect(job?.what == "Preparation ended before submission.")
        #expect(job?.isUnknown == false)
    }
}

/// What a failure may say about money is only what its text proves.
@Suite("failures and money")
@MainActor
struct FailureMoneyTests {
    private struct Reply: HTTPTransport {
        let status: Int
        var body = "{}"

        func send(_: URLRequest) async throws -> HTTPResponse {
            HTTPResponse(status: status, headers: [:], body: Data(body.utf8))
        }
    }

    private let offline = "The Internet connection appears to be offline."
    private let sources: [FailureSource] = [.studio, .worker, .training]

    private func refusal(_ status: Int, _ body: String = "{}", of call: (RunPodProvider) async throws -> Void) async
        -> String {
        do {
            try await call(RunPodProvider(key: "test", transport: Reply(status: status, body: body)))
            return ""
        } catch {
            return StudioSession.describe(error)
        }
    }

    /// A GPU or a job may be billing while the Mac is offline.
    @Test func losingTheConnectionNeverSaysNothingWasSent() {
        for source in sources {
            for text in [offline, "Could not reach the model provider: " + offline] {
                let failure = FailureExplanation.of(text, from: source)
                #expect(failure?.what == "Studio could not connect. Your Mac may be offline.")
                #expect(failure?.charge == nil)
                #expect(failure?.next.contains("may still be billing") == true)
            }
        }
    }

    @Test func onlyRentingOrStartingSaysNoGPUStarted() async {
        let offer = GPUOffer(gpuID: "test-gpu", name: "Test GPU", memory: 96, price: 1, maxCount: 1)
        let creation = PodCreation(
            name: "ConceptStudio", offer: offer, count: 1, templateID: "t", minCudaVersion: "12.8", volume: nil,
            env: [:]
        )
        for status in [409, 429, 503] {
            let renting = await [
                refusal(status) { _ = try await $0.create(creation) },
                refusal(status) { _ = try await $0.start(id: "p", stopAt: Date(timeIntervalSince1970: 4_000_000_000)) },
            ]
            for text in renting {
                #expect(FailureExplanation.of(text)?.charge == .noGPU, "\(status): \(text)")
            }
            let asking = await [
                refusal(status) { _ = try await $0.status(id: "p") },
                refusal(status) { try await $0.stop(id: "p") },
                refusal(status) { try await $0.terminate(id: "p") },
            ]
            for text in asking {
                #expect(text.contains("may still be running"), "\(status): \(text)")
                #expect(FailureExplanation.of(text)?.charge != .noGPU, "\(status): \(text)")
            }
        }
    }

    @Test func onlyRunPodItselfCanSayThereIsNoFreeGPU() {
        let full = "RunPod (500): There are not enough free GPUs on the host machine to start this pod."
        #expect(FailureExplanation.of(full)?.charge == .noGPU)
        for source in sources {
            let memory = FailureExplanation.of("RuntimeError: not enough free GPU memory", from: source)
            #expect(memory?.charge != .noGPU)
        }
    }

    /// Each of these carries the cause at its end, and that cause has a rule of its own.
    @Test func aWarningAboutAStopTimeKeepsWhatItSaysAboutMoney() async {
        let causes = await [
            offline,
            refusal(503) { try await $0.stop(id: "p") },
            refusal(503, #"{"detail":"Service unavailable"}"#) { try await $0.stop(id: "p") },
            refusal(500) { try await $0.stop(id: "p") },
            refusal(500, #"{"detail":"internal error"}"#) { try await $0.stop(id: "p") },
            "This cloud GPU is not available now. Refresh the list or choose another.",
        ]
        let warnings = [
            "Training did not start, because RunPod could not set a stop time that covers it. "
                + "Without one this GPU could stop too early or keep billing. Try again. ",
            "This GPU has no stop time at RunPod yet. Keep Studio open and this Mac awake. "
                + "Studio tries again every minute. ",
            "RunPod still stops this GPU at 14:00, but Studio could not move that time. "
                + "Studio tries again every minute. ",
        ]
        for cause in causes {
            for warning in warnings {
                let text = warning + cause
                for source in sources {
                    let failure = FailureExplanation.of(text, from: source, cost: 0.4)
                    #expect(failure?.what == text)
                    #expect(failure?.charge == .stillBilling, "\(source): \(text)")
                    #expect(failure?.fix == .compute)
                }
            }
        }
    }

    @Test func aRefusalThatProvesNoChargeIsNotReadIntoOtherWords() {
        for text in ["RunPod (403): Insufficient permissions", "Runpod serverless: load balancer error"] {
            #expect(FailureExplanation.of(text)?.what != "Your RunPod balance is too low.", "\(text)")
        }
        #expect(FailureExplanation.of("RunPod (400): Your balance is too low")?.charge == .refused)
        let timedOut = StudioSession.describe(ModelError.http(status: 408, body: "slow"))
        #expect(FailureExplanation.of(timedOut)?.charge == .unsure)
        let hub = "Could not read maker/model from Hugging Face (HTTP 413). Try again."
        #expect(FailureExplanation.of(hub)?.charge != .refused)
    }

    /// The first take of a pair may already have run.
    @Test func anInterruptedPairDoesNotSayNothingWasSent() {
        let pair = "Interrupted before submitting. Review the remaining fitting take."
        let failure = FailureExplanation.of(pair, from: .worker)
        #expect(failure?.what == pair)
        #expect(failure?.charge == nil)
        let one = FailureExplanation.of("Interrupted before submitting the take.", from: .worker)
        #expect(one?.charge == .notSent)
    }

    /// The words of `check_adapter` in the still worker, inside the two envelopes RunPod puts them in.
    @Test func anAdapterRefusalKeepsTheWorkersSentence() {
        let sentences = [
            "This adapter was trained on sdxl_1.0, not H3 Image.",
            "H3 Image has no layer for this adapter's diffusion_model.blocks.0.attn.q.",
            "This adapter has a missing or broken weight pair for diffusion_model.blocks.0.attn.q.",
            "This adapter's diffusion_model.blocks.0.attn.q is [64, 128]. H3 Image needs [64, 256].",
            "This adapter changes blocks.0.attn.q twice.",
            "H3 Image can't use this adapter's blocks.0.attn.q.dora_scale.",
            "This adapter has no LoRA weights for H3 Image.",
        ]
        for sentence in sentences {
            let streamed = "handler: \(sentence) \ntraceback: Traceback (most recent call last):"
            let whole = #"{"error_type": "<class 'ValueError'>", "error_message": "\#(sentence)", "hostname": "x"}"#
            for text in [streamed, whole] {
                let failure = FailureExplanation.of(text, from: .worker)
                #expect(failure?.what == sentence, "\(text)")
                #expect(failure?.charge == .workerTime)
                #expect(failure?.details == text)
            }
        }
    }
}

@Suite("notifications")
@MainActor
struct StudioNotificationsTests {
    final class Delivered: NotificationDelivery {
        var shown: [(id: String, title: String, body: String)] = []
        var asked = 0
        var clicked: (String) -> Void = { _ in }

        func askPermission() async {
            asked += 1
        }

        func isRefused() async -> Bool {
            false
        }

        func deliver(id: String, title: String, body: String) {
            shown.append((id, title, body))
        }
    }

    private let origin = URL(fileURLWithPath: "/tmp/Private Film Title")

    private func take(_ state: ComputeJob.State, at id: UUID = UUID(), shot: String = "s1") -> ComputeJob {
        var job = ComputeJob(id: id, kind: .render, origin: origin, state: state)
        job.request = .productionTake(sceneID: "scene", shotID: shot)
        job.detail = "Private detail about the story"
        return job
    }

    @Test func saysNothingInFrontOrWhenTurnedOffAndNeverNamesAnything() {
        let delivery = Delivered()
        var front = true
        let notifications = StudioNotifications(
            delivery: delivery, preferences: isolatedPreferences(), isFront: { front }
        )
        let job = take(.done)
        let event = WorkEvent(kind: .takeReady, target: .job(job))
        notifications.post(event)
        front = false
        notifications.enabled = false
        notifications.post(event)
        #expect(delivery.shown.isEmpty)
        notifications.enabled = true
        notifications.post(event)
        #expect(delivery.shown.count == 1)
        let shown = delivery.shown[0]
        #expect(!(shown.title + shown.body).contains("Private"))
        #expect(notifications.target(of: shown.id) == .job(job))
    }

    @Test func aClickBringsTheStudioWindowBack() {
        let delivery = Delivered()
        let delegate = StudioAppDelegate()
        delegate.notifications = StudioNotifications(
            delivery: delivery, preferences: isolatedPreferences(), isFront: { false }
        )
        var shown = 0
        delegate.showStudioWindow = { shown += 1 }
        let session = makeTestSession()
        delegate.attach(session)
        delegate.notifications.post(WorkEvent(kind: .rentalStopping))
        delivery.clicked(delivery.shown[0].id)
        #expect(shown == 1)
        #expect(session.workspace == .compute)
        // "Open Compute" in Settings may be all that is left on screen too.
        StudioNavigator.shared.showCompute()
        #expect(shown == 2)
    }

    @Test func oneNotificationForEachEndAndNoneForWhatWasAlreadyThere() {
        var ledger = JobLedger()
        let running = take(.running)
        #expect(ledger.events(from: [running, take(.done), take(.failed)]).isEmpty)
        var done = running
        done.state = .done
        #expect(ledger.events(from: [done]).map(\.kind) == [.takeReady])
        #expect(ledger.events(from: [done]).isEmpty)
    }

    @Test func aStopThePersonAskedForIsNotAnnounced() {
        var ledger = JobLedger()
        var job = take(.running)
        _ = ledger.events(from: [job])
        job.state = .failed
        job.stopRequested = true
        #expect(ledger.events(from: [job]).isEmpty)
    }

    @Test func aSequenceIsAnnouncedOnceButAFailureAtOnce() {
        var ledger = JobLedger()
        var first = take(.running)
        var second = take(.waiting, shot: "s2")
        _ = ledger.events(from: [first, second])
        first.state = .done
        #expect(ledger.events(from: [first, second]).isEmpty)
        second.state = .running
        _ = ledger.events(from: [first, second])
        second.state = .done
        #expect(ledger.events(from: [first, second]).map(\.kind) == [.sequenceReady])

        var failing = take(.running)
        let waiting = take(.waiting, shot: "s2")
        var other = JobLedger()
        _ = other.events(from: [failing, waiting])
        failing.state = .failed
        #expect(other.events(from: [failing, waiting]).map(\.kind) == [.takeFailed])
    }

    @Test func aRentalStopsAtWhicheverLimitComesFirst() {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        // $1 left at $6 an hour is ten minutes; idle for 12 of 15 minutes leaves three.
        #expect(RentalStop.date(
            idleSince: now.addingTimeInterval(-720), idleMinutes: 15, spent: 4, limit: 5, hourlyRate: 6,
            stopTime: nil, now: now
        ) == now.addingTimeInterval(180))
        #expect(RentalStop.date(
            idleSince: nil, idleMinutes: 15, spent: 4, limit: 5, hourlyRate: 6,
            stopTime: nil, now: now
        ) == now.addingTimeInterval(600))
        // RunPod's own stop time can come before both.
        #expect(RentalStop.date(
            idleSince: nil, idleMinutes: 15, spent: 4, limit: 5, hourlyRate: 6,
            stopTime: now.addingTimeInterval(240), now: now
        ) == now.addingTimeInterval(240))
    }
}

@Suite("help for each screen")
struct ScreenHelpTests {
    /// Renaming a manual heading must not leave a Help control pointing nowhere.
    @Test func everyScreenOpensAHeadingTheManualHas() throws {
        let manual = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/manual/Manual.md")
        let anchors = try Set(String(contentsOf: manual, encoding: .utf8).split(separator: "\n")
            .filter { $0.hasPrefix("#") }
            .map { line in
                String(line.drop { $0 == "#" }.drop { $0 == " " }).lowercased()
                    .filter { $0.isLetter || $0.isNumber || "-_. ".contains($0) }
                    .replacingOccurrences(of: " ", with: "-")
            })
        for screen in ScreenHelp.allCases {
            #expect(anchors.contains(screen.anchor), "\(screen) points at #\(screen.anchor)")
        }
    }
}
