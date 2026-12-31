import AppKit
import SwiftUI

/// A confirmation the session needs from the person. The window presents it as a SwiftUI alert;
/// `StudioSession.ask(_:)` suspends until it is answered. Nothing here blocks the app modally.
struct StudioPrompt: Identifiable {
    struct RunningWork {
        let hasRunningPod: Bool
        let hourlyRate: Double?
        let spent: Double
        var offerKeepRunning: Bool
        let purpose: StudioClosePurpose
        var podWatchdogProtects = false
        var keepsRunningWhenIdle = false
        var spendIncludesReserve = false
        var retainedStorage: String?
        var serverlessNotice: String?
        /// Set when stopping deletes the files; says where the newest checkpoint is.
        var temporaryStorage: String?
    }

    enum Kind {
        case discardCaptionDrafts(warning: String)
        case checkRefPackStop(String)
        case stageRenderFiles(String)
        case stopWork(RunningWork)
        case stopCockpitPod(purpose: StudioClosePurpose, hourlyRate: Double?, protection: String)
        /// Stop everything while a trained result has been neither pushed nor saved.
        /// `losing` names what a temporary cloud GPU would delete; empty when its disk keeps everything.
        case stopWithPendingResult(losing: [String])
        /// `stop` is the button: what this stop covers.
        case stopWithPendingRenders(String, stop: String)
        /// Raise the spending limit of a running computer.
        case raiseBudget(from: Double, to: Double, hourlyRate: Double?)
    }

    let id = UUID()
    let kind: Kind
    let reply: StudioPromptReply

    var title: String {
        switch kind {
        case .stageRenderFiles: "Upload these files privately for this render?"
        case .checkRefPackStop: "Have you checked the RefPack job in RunPod?"
        case .discardCaptionDrafts: "Discard unsaved caption edits?"
        case let .stopWork(work):
            work.serverlessNotice != nil
                ? "Stop \(work.hasRunningPod ? "the cloud GPU and " : "")serverless work before \(work.purpose.verb)?"
                : work.hasRunningPod
                ? "Stop the cloud GPU before \(work.purpose.verb)?"
                : "Cancel the current work before \(work.purpose.verb)?"
        case let .stopCockpitPod(purpose, _, _): "Stop H3 Lab before \(purpose.verb)?"
        case .stopWithPendingRenders: "Stop and lose uncollected renders?"
        case .stopWithPendingResult: "Training outputs still need attention"
        case let .raiseBudget(_, to, _): "Raise the spending limit to \(StudioMoney.format(to))?"
        }
    }

    var message: String {
        switch kind {
        case let .stageRenderFiles(warning), let .checkRefPackStop(warning), let .discardCaptionDrafts(warning),
             let .stopWithPendingRenders(warning, _): return warning
        case let .stopWork(work): return Self.stopMessage(work)
        case let .stopCockpitPod(_, rate, protection):
            let price = rate.map { " H3 Lab can keep billing at \(StudioMoney.perHour($0))." } ?? ""
            return "Stopping interrupts any take still in progress." + price
                + " " + protection
        case let .stopWithPendingResult(losing) where !losing.isEmpty:
            return "This cloud GPU uses temporary storage, so stopping it deletes " + losing.joined(separator: ", ")
                + ". Save first, or stop now and lose that. The cloud GPU bills until it stops."
        case .stopWithPendingResult:
            return "Some training outputs still need to be saved to your Mac or published to the Hub. "
                + "Collect them now or stop and keep them on the cloud GPU disk for later. "
                + "Removing a cloud GPU deletes the files on its disk."
        case let .raiseBudget(from, to, rate):
            let hours = rate.map { $0 > 0 ? " That is about \(Self.hours((to - from) / $0)) more at this price." : "" }
                ?? ""
            return "The new spending limit is \(StudioMoney.format(to)) "
                + "instead of \(StudioMoney.format(from))." + hours
        }
    }

    var confirmTitle: String {
        switch kind {
        case .stageRenderFiles: "Upload and render"
        case .checkRefPackStop: "I checked RunPod"
        case .discardCaptionDrafts: "Discard edits"
        case let .stopWork(work):
            work.hasRunningPod ? "Stop and \(work.purpose.shortVerb)" : "Cancel work and \(work.purpose.shortVerb)"
        case .stopCockpitPod: "Stop H3 Lab"
        case let .stopWithPendingRenders(_, stop): stop
        case .stopWithPendingResult: "Collect pending outputs"
        case .raiseBudget: "Raise limit"
        }
    }

    var confirmIsDestructive: Bool {
        if case .stopWithPendingRenders = kind { return true }
        if case .discardCaptionDrafts = kind { return true }
        return false
    }

    /// Return answers with the confirm button only where confirming is the safe choice: stopping a billing
    /// computer (the owner's decision) and retrieving a trained model. Discarding edits and spending more
    /// leave Return on the cancel button.
    var confirmIsDefault: Bool {
        switch kind {
        case .stopWork, .stopCockpitPod, .stopWithPendingResult: true
        case .stageRenderFiles, .checkRefPackStop, .discardCaptionDrafts, .raiseBudget, .stopWithPendingRenders: false
        }
    }

    var alternateTitle: String? {
        switch kind {
        case let .stopWork(work) where work.offerKeepRunning:
            work.serverlessNotice == nil ? "Keep the cloud GPU running"
                : work.hasRunningPod ? "Leave both running" : "Leave and check RunPod"
        case .stopCockpitPod: "Keep H3 Lab running"
        case let .stopWithPendingResult(losing): losing.isEmpty ? "Stop anyway" : "Stop and delete"
        default: nil
        }
    }

    var cancelTitle: String {
        if case .discardCaptionDrafts = kind { return "Keep editing" }
        return "Cancel"
    }
}

enum StudioPromptChoice {
    case confirm, alternate, cancel
}

enum StudioClosePurpose {
    case closeProject, closeWindow, quit

    var verb: String {
        switch self {
        case .closeProject: "closing the project"
        case .closeWindow: "closing"
        case .quit: "quitting"
        }
    }

    var shortVerb: String {
        switch self {
        case .closeProject, .closeWindow: "close"
        case .quit: "quit"
        }
    }
}

enum StudioCloseDecision: Equatable {
    /// Cancel local work and stop the rented computer. `discardingPendingResult` is set when the person chose
    /// to stop although a trained model has not been collected.
    case stop(discardingPendingResult: Bool)
    /// Cancel local work but leave the rented computer billing; the app shows it again on next launch.
    case keepRunning
}

struct H3CloseIdentity: Equatable {
    let controller: ObjectIdentifier
    let name: String?
}

struct StudioWindowQuitApproval {
    let keptH3: H3CloseIdentity?
    var keptTrainingPodID: String?
    var keptRenders: [UUID: String?] = [:]
    var automatic = false
}

/// Resumes the awaiting `ask(_:)` exactly once.
@MainActor
final class StudioPromptReply {
    fileprivate var continuation: CheckedContinuation<StudioPromptChoice, Never>?
    /// Set by the first answer; later answers are ignored.
    private(set) var isAnswered = false

    func resolve(_ choice: StudioPromptChoice) {
        isAnswered = true
        continuation?.resume(returning: choice)
        continuation = nil
    }
}

@MainActor
extension StudioSession {
    /// Presents a confirmation in the window and waits for the answer. A newer prompt cancels an older one,
    /// and cancelling the waiting task answers `.cancel` and withdraws the prompt.
    func ask(_ kind: StudioPrompt.Kind) async -> StudioPromptChoice {
        pendingPrompt?.reply.resolve(.cancel)
        let prompt = StudioPrompt(kind: kind, reply: StudioPromptReply())
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .cancel) }
                prompt.reply.continuation = continuation
                pendingPrompt = prompt
            }
        } onCancel: {
            Task { @MainActor in self.answer(prompt, .cancel) }
        }
    }

    func answer(_ prompt: StudioPrompt, _ choice: StudioPromptChoice) {
        if pendingPrompt?.id == prompt.id { pendingPrompt = nil }
        prompt.reply.resolve(choice)
    }

    func runningWork(for purpose: StudioClosePurpose) -> StudioPrompt.RunningWork {
        var work = StudioPrompt.RunningWork(
            hasRunningPod: gpu.hasRunningPod || compute.hasRecoveryWork,
            hourlyRate: compute.recoveryHourlyRate ?? gpu.pod.map(\.cost).flatMap { $0 > 0 ? $0 : nil },
            spent: gpu.elapsedCost,
            offerKeepRunning: purpose != .closeProject && (gpu.hasRunningPod || compute.hasRecoveryWork) && !compute
                .isStarting && !gpu.isBusy && !gpu.isStopping,
            purpose: purpose,
            podWatchdogProtects: gpu.podWatchdogProtectsOffline,
            keepsRunningWhenIdle: gpu.keepsRunningWhenIdle,
            spendIncludesReserve: gpu.unconfirmedSpendReserve > 0, retainedStorage: gpu.saved
                .flatMap { $0.temporaryStorage == true ? nil : gpu.keptStorageCost($0) }
        )
        if gpu.hasRunningPod, gpu.usesTemporaryStorage { work.temporaryStorage = gpu.temporaryStorageExplanation }
        if !demoMode, compute.hasServerlessWork {
            let saved = compute.savedRendersForClose
            let podCanStay = !work.hasRunningPod || (work.offerKeepRunning && !compute.hasRecoveryWork)
            work.offerKeepRunning = saved?.isEmpty == false && purpose != .closeProject && podCanStay
            if compute.buildingServerless {
                work.serverlessNotice = "A RefPack is building. Closing will request a stop. "
                    + "This build cannot be collected after closing. RunPod may charge for processing."
            } else if compute.hasUnidentifiedServerlessRender {
                work.serverlessNotice = "No job ID. RunPod may still bill you. Check the queue before retrying. "
                    + "Leaving keeps the submission record but cannot recover an unidentified result."
            } else if saved != nil {
                let jobs = compute.jobs.records.filter { $0.isServerlessRender && $0.state.occupiesGPU }
                let preparing = jobs.filter {
                    $0.state == .preparing || gpu.receiptEndpoint($0.externalEndpoint, route: .h3Encoder) != nil
                }
                var notice = "RunPod may keep billing. Reopen soon. Results expire 30 minutes after completion."
                if preparing.count < jobs.count { notice += " Studio will collect submitted movies." }
                if !preparing.isEmpty {
                    notice += " Preparation alone produces no movie. Studio checks for saved inputs on reopening. "
                        + "Review the shot again to start rendering."
                }
                work.serverlessNotice = notice
            } else {
                work.serverlessNotice = "RunPod may still be billing. Check the job in the original account."
            }
        }
        return work
    }

    /// Asks what to do with unsaved edits and running work. `nil` means keep the project open.
    func decideClose(
        _ purpose: StudioClosePurpose, onKeepingH3: ((H3CloseIdentity) -> Void)? = nil
    ) async -> StudioCloseDecision? {
        if let warning = captionDiscardWarning {
            guard await ask(.discardCaptionDrafts(warning: warning)) == .confirm else { return nil }
        }
        if !demoMode, let row = compute.interruptedBuild, await !acknowledgeInterruptedBuild(row) { return nil }
        var decision = StudioCloseDecision.stop(discardingPendingResult: false)
        if gpu.hasRunningPod || compute
            .hasRecoveryWork || (compute.isStarting && h3CloseIdentity == nil) || busy || editing || chatGPT
            .isBusy || openRouter.isBusy || huggingFace.isBusy || gpu
            .isBusy || (!demoMode && compute.hasServerlessWork) {
            switch await ask(.stopWork(runningWork(for: purpose))) {
            case .confirm: break
            case .alternate: decision = .keepRunning
            case .cancel: return nil
            }
        }
        if decision != .keepRunning, gpu.stopNeedsDecision {
            switch await ask(.stopWithPendingResult(losing: gpu.outputsLostByStopping)) {
            case .confirm:
                await gpu.retrieveResult()
                guard !gpu.stopNeedsDecision else { return nil }
            case .alternate: decision = .stop(discardingPendingResult: true)
            case .cancel: return nil
            }
        }
        guard await confirmCockpitClose(purpose, onKeepingH3: onKeepingH3) else { return nil }
        // Only releaseProject clears drafts, so an unconfirmed stop keeps them.
        return decision
    }

    private func confirmCockpitClose(
        _ purpose: StudioClosePurpose, onKeepingH3: ((H3CloseIdentity) -> Void)?
    ) async -> Bool {
        guard let cockpitPodRental, let identity = h3CloseIdentity else { return true }
        let spend = cockpitPodRental.receipt?.observedSpendUSD
            .map { " Estimated GPU spend: " + StudioMoney.format($0) + "." } ?? ""
        let protection = cockpitPodRental.protectionSummary + spend + " " + cockpitPodRental.stopImpact
        let choice = await ask(.stopCockpitPod(
            purpose: purpose, hourlyRate: cockpitPodRental.hourlyRate, protection: protection
        ))
        guard choice != .cancel else { return false }
        guard let current = h3CloseIdentity else { return true }
        guard current == identity else {
            errorMessage = "The H3 rental changed while closing. Review the current rental and try again."
            return false
        }
        switch choice {
        case .confirm:
            if await cockpitPodRental.stop() { return true }
            errorMessage = cockpitPodRental.problem ?? "Wait for the H3 rental action to finish, then try again."
            return false
        case .alternate:
            onKeepingH3?(identity)
            return true
        case .cancel: return false
        }
    }

    var h3CloseIdentity: H3CloseIdentity? {
        guard let cockpitPodRental, cockpitPodRental.mayBeBilling else { return nil }
        return H3CloseIdentity(
            controller: ObjectIdentifier(cockpitPodRental),
            name: cockpitPodRental.receipt?.name ?? cockpitPodRental.startingName
        )
    }

    func consumeAutomaticWindowQuit() -> Bool {
        let approval = windowQuitApproval
        windowQuitApproval = nil
        guard !compute.isStarting, !compute.hasRecoveryWork, let approval, approval.automatic,
              let current = compute.savedRendersForClose,
              current.allSatisfy({ approval.keptRenders[$0.key] == $0.value }) else { return false }
        return (h3CloseIdentity == nil || h3CloseIdentity == approval.keptH3)
            && (!gpu.hasRunningPod || gpu.pod?.id == approval.keptTrainingPodID)
    }

    /// Carries out a close decision. Returns false when the computer could not be confirmed stopped,
    /// in which case the project stays open and the alert explains why.
    func carryOut(_ decision: StudioCloseDecision) async -> Bool {
        guard flushShots() else { return false }
        switch decision {
        case let .stop(discardingPendingResult):
            guard !compute.isStarting else {
                errorMessage = "Wait for the rental request to finish, then stop it in Compute."
                return false
            }
            if !demoMode, compute.hasServerlessWork {
                await stopServerlessWork()
                if compute.hasServerlessWork {
                    // The project stays open to check the take. A training GPU still gets its stop request.
                    if gpu.hasRunningPod { await stopTrainingWork(discardingPendingResult: discardingPendingResult) }
                    return false
                }
            }
            await compute.stopRecoveryPods()
            guard !compute.hasRecoveryWork else {
                // Unresolved recovery work, such as a failed compute.json write, keeps the project open, but the
                // identified training GPU still gets its stop request.
                await stopTrainingWork(discardingPendingResult: discardingPendingResult)
                errorMessage = compute.problem ?? gpu.message
                return false
            }
            if discardingPendingResult {
                await leaveComputerRunning()
                await gpu.stopEverything(discardingPendingResult: true)
            }
            await closeProject()
            return !gpu.hasRunningPod && !hasOpenFolder
        case .keepRunning:
            compute.leaveServerlessRendering = true
            defer { compute.leaveServerlessRendering = false }
            await leaveComputerRunning()
            return true
        }
    }

    /// Cancels local work but leaves the rented computer billing. Its saved record brings it back on next launch.
    func leaveComputerRunning() async {
        chatGPTWorkGeneration += 1
        await chatGPT.cancelAndWait()
        await openRouter.cancelAndWait()
        await huggingFace.cancelAndWait()
        task?.cancel()
        editTask?.cancel()
        stopImageAnalysis()
        await task?.value
        await editTask?.value
    }

    func requestClose() {
        Task {
            guard let decision = await decideClose(.closeProject) else { return }
            _ = await carryOut(decision)
        }
    }
}

/// Presents `session.pendingPrompt` as a window-attached alert. The default button is always the safe choice
/// (see `StudioPrompt.confirmIsDefault`).
///
/// Only the buttons answer a prompt; Escape runs the cancel button. The dismissal setter never answers and
/// never touches an unanswered prompt, so it cannot cancel the next prompt in a chain (discard, then stop,
/// then pending result) whatever order SwiftUI calls it in relative to the button action.
struct StudioPromptPresenter: ViewModifier {
    @Bindable var session: StudioSession

    func body(content: Content) -> some View {
        content.alert(
            session.pendingPrompt?.title ?? "",
            isPresented: Binding(
                get: { session.pendingPrompt != nil },
                set: { presented in
                    if !presented, let prompt = session.pendingPrompt, prompt.reply.isAnswered {
                        session.pendingPrompt = nil
                    }
                }
            ),
            presenting: session.pendingPrompt
        ) { prompt in
            Button(prompt.confirmTitle, role: prompt.confirmIsDestructive ? .destructive : nil) {
                session.answer(prompt, .confirm)
            }
            .keyboardShortcut(prompt.confirmIsDefault ? .defaultAction : nil)
            if let alternate = prompt.alternateTitle {
                Button(alternate) { session.answer(prompt, .alternate) }
            }
            Button(prompt.cancelTitle, role: .cancel) { session.answer(prompt, .cancel) }
                .keyboardShortcut(prompt.confirmIsDefault ? nil : .defaultAction)
        } message: { prompt in
            Text(prompt.message)
        }
    }
}

@MainActor
final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    private weak var session: StudioSession?
    private var pendingOpenURLs: [URL] = []
    var showStudioWindow: (() -> Void)?
    var notifications = StudioNotifications.shared

    func attach(_ session: StudioSession) {
        // A cold file-open event can arrive before the window. Recover billing state before
        // opening its project, so the existing running-GPU guard also applies at launch.
        session.restoreStartupComputer()
        session.restoreCockpitRental()
        self.session = session
        notifications.watch(session) { [weak self] in
            self?.showStudioWindow?()
            NSApp?.activate()
        }
        openPendingProject()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // The window may be hidden or minimised, or closed while Help is open.
        showStudioWindow?()
        pendingOpenURLs.append(contentsOf: urls)
        openPendingProject()
    }

    private func openPendingProject() {
        guard let session, !pendingOpenURLs.isEmpty else { return }
        let urls = pendingOpenURLs
        pendingOpenURLs.removeAll()
        guard urls.count == 1, let url = urls.first else {
            session.errorMessage = "Open one project folder at a time."
            return
        }
        session.openProject(url: url)
    }

    /// The first pass asks in the window and cancels; the answer re-sends terminate. A confirmed stop then
    /// replies later, once the provider confirms the computer stopped; if it cannot, the app stays open.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        let approvedWindowQuit = session.consumeAutomaticWindowQuit()
        guard session.flushShots() else {
            session.quitDecision = nil
            session.leavingFirstLaunch = false
            return .terminateCancel
        }
        if approvedWindowQuit { return .terminateNow }
        switch session.quitDecision {
        case .keepRunning:
            return .terminateNow
        case let .stop(discardingPendingResult)?:
            session.quitDecision = nil
            Task {
                let stopped = await session.carryOut(.stop(discardingPendingResult: discardingPendingResult))
                if !stopped { session.leavingFirstLaunch = false }
                sender.reply(toApplicationShouldTerminate: stopped)
            }
            return .terminateLater
        case nil:
            guard session.needsCloseConfirmation else { return .terminateNow }
            Task {
                guard let decision = await session.decideClose(.quit) else {
                    session.leavingFirstLaunch = false
                    return
                }
                if decision == .keepRunning { _ = await session.carryOut(.keepRunning) }
                session.quitDecision = decision
                sender.terminate(nil)
            }
            return .terminateCancel
        }
    }

    func applicationWillTerminate(_: Notification) {
        StudioTelemetry.shared.quit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        session?.windowQuitApproval?.automatic = true
        return true
    }
}

/// Guards closing the studio window. It inserts itself in front of SwiftUI's window delegate and forwards
/// everything else to it, so SwiftUI's own window handling keeps working.
struct WindowCloseGuard: NSViewRepresentable {
    let session: StudioSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeNSView(context: Context) -> NSView {
        let view = AttachmentView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.attach(to: view.window)
    }

    final class AttachmentView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.attach(to: window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        let session: StudioSession
        private var allowed = false
        private var closeApproval: StudioWindowQuitApproval?
        /// SwiftUI's delegate; every message this guard does not handle goes to it.
        private nonisolated(unsafe) var original: (any NSWindowDelegate)?

        init(session: StudioSession) {
            self.session = session
        }

        func attach(to window: NSWindow?) {
            guard let window, window.delegate !== self else { return }
            original = window.delegate
            window.delegate = self
        }

        override nonisolated func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || original?.responds(to: aSelector) == true
        }

        override nonisolated func forwardingTarget(for aSelector: Selector!) -> Any? {
            original?.responds(to: aSelector) == true ? original : super.forwardingTarget(for: aSelector)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard session.flushShots() else { return false }
            if allowed || !session.needsCloseConfirmation {
                let closes = original?.windowShouldClose?(sender) ?? true
                if !closes { closeApproval = nil; allowed = false }
                return closes
            }
            Task {
                var keptH3: H3CloseIdentity?
                guard let decision = await session.decideClose(.closeWindow, onKeepingH3: { keptH3 = $0 })
                else { return }
                let keptTrainingPodID = decision == .keepRunning ? session.gpu.pod?.id : nil
                let kept = decision == .keepRunning ? session.compute.savedRendersForClose : [:]
                guard let kept, await session.carryOut(decision) else { return }
                closeApproval = StudioWindowQuitApproval(
                    keptH3: keptH3, keptTrainingPodID: keptTrainingPodID, keptRenders: kept
                )
                allowed = true
                sender.performClose(nil)
            }
            return false
        }

        func windowWillClose(_ notification: Notification) {
            session.windowQuitApproval = closeApproval
            closeApproval = nil
            original?.windowWillClose?(notification)
        }
    }
}
