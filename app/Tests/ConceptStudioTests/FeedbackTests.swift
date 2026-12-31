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

@Suite("notifications")
@MainActor
struct StudioNotificationsTests {
    final class Delivered: NotificationDelivery {
        var shown: [(id: String, title: String, body: String)] = []
        var asked = 0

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
            idleSince: now.addingTimeInterval(-720), idleMinutes: 15, spent: 4, limit: 5, hourlyRate: 6, now: now
        ) == now.addingTimeInterval(180))
        #expect(RentalStop.date(
            idleSince: nil, idleMinutes: 15, spent: 4, limit: 5, hourlyRate: 6, now: now
        ) == now.addingTimeInterval(600))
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
