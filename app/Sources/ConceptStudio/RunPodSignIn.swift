import ConceptCore
import SwiftUI

/// Connecting RunPod with a code sent by email. The verifier and an unsaved key stay in memory here and
/// reach nothing but RunPod and the Keychain.
@MainActor @Observable
final class RunPodSignIn {
    enum Step: Equatable {
        case email, code
        /// RunPod gave the key, but this Mac has not saved it yet.
        case unsaved
        case connected
    }

    private(set) var step = Step.email
    private(set) var busy = false
    private(set) var email = ""
    private(set) var problem: String?
    /// What the key could read, once it is saved.
    private(set) var finding: String?
    private(set) var resendAfter = Date.distantPast
    @ObservationIgnored private var request: RunPodSignUp.Request?
    @ObservationIgnored private var attempt: RunPodSignUp.Attempt?
    @ObservationIgnored private var key: String?
    @ObservationIgnored private var wrongCodes = 0
    @ObservationIgnored private var lostAnswer = false
    @ObservationIgnored private let transport: any HTTPTransport

    init(transport: any HTTPTransport = RunPodSignUp.liveTransport) {
        self.transport = transport
    }

    private var service: RunPodSignUp {
        RunPodSignUp(transport: transport)
    }

    func sendCode(to address: String, for session: StudioSession) async {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, step == .email, !address.isEmpty else { return }
        if let reason = session.runPodKeyChangeBlocked { problem = reason; return }
        busy = true
        defer { busy = false }
        problem = nil
        do {
            // A lost connection leaves the request in place, so trying again sends no second email.
            let current = try request.flatMap { $0.email == address ? $0 : nil } ?? .init(email: address)
            request = current
            email = address
            let started = try await service.start(current)
            attempt = started
            resendAfter = started.resendAfter
            wrongCodes = 0
            lostAnswer = false
            step = .code
        } catch {
            if error as? RunPodSignUp.Failure != .offline { request = nil }
            problem = StudioSession.describe(error)
        }
    }

    func resend() async {
        guard !busy, step == .code, let request, let attempt else { return }
        busy = true
        defer { busy = false }
        problem = nil
        do {
            let renewed = try await service.resend(attempt, request)
            self.attempt = renewed
            resendAfter = renewed.resendAfter
        } catch { settle(error) }
    }

    func confirm(_ code: String, for session: StudioSession) async {
        guard !busy, step == .code, let request, let attempt else { return }
        let digits = String(code.filter { !$0.isWhitespace && $0 != "-" })
        guard digits.wholeMatch(of: /[0-9]{6}/) != nil else {
            problem = "Type the six digits from RunPod’s email."
            return
        }
        if let reason = session.runPodKeyChangeBlocked { problem = reason; return }
        busy = true
        defer { busy = false }
        problem = nil
        do {
            key = try await service.verify(attempt, request, code: digits)
            self.request = nil
            self.attempt = nil
            await save(for: session)
        } catch { settle(error) }
    }

    func saveAgain(for session: StudioSession) async {
        guard !busy, step == .unsaved else { return }
        busy = true
        defer { busy = false }
        await save(for: session)
    }

    func checkAgain(for session: StudioSession) async {
        guard !busy, step == .connected else { return }
        busy = true
        defer { busy = false }
        await check(session)
    }

    /// Back to the address. An unsaved key is never dropped this way.
    func startOver() {
        guard !busy, step != .unsaved else { return }
        reset()
        problem = nil
        finding = nil
    }

    /// Called when the screen appears again, possibly long after the email.
    func dropExpiredCode(now: Date = Date()) {
        guard !busy, step == .code, let attempt, attempt.expires <= now else { return }
        reset()
        problem = RunPodSignUp.Failure.ended.errorDescription
    }

    private func save(for session: StudioSession) async {
        guard let key else { return }
        do {
            if let reason = session.runPodKeyChangeBlocked { throw StudioError.message(reason) }
            try await session.keepRunPodKey(key)
            self.key = nil
            problem = nil
            step = .connected
        } catch {
            step = .unsaved
            problem = StudioSession.describe(error)
                + " RunPod shows a key only once. Keep Studio open and press Save key."
            return
        }
        await check(session)
    }

    private func check(_ session: StudioSession) async {
        guard let provider = session.gpu.provider as? RunPodProvider else {
            reset()
            finding = nil
            return
        }
        finding = "Checking what your key can do…"
        finding = await RunPodKeyCheck(key: provider.key, transport: transport).summary()
    }

    private func settle(_ error: any Error) {
        let failure = error as? RunPodSignUp.Failure
        problem = StudioSession.describe(error)
        switch failure {
        case .wrongCode:
            wrongCodes += 1
            let left = RunPodSignUp.wrongCodeLimit - wrongCodes
            if left > 0 {
                problem? += left == 1 ? " One try left." : " \(left) tries left."
            } else {
                reset()
                problem = "That was the last try for this code. Ask for a new one."
            }
        case .ended:
            if lostAnswer {
                problem? += " If RunPod made a key that Studio never received, you can delete it under API keys "
                    + "on RunPod’s site."
            }
            reset()
        case .needsConsole: reset()
        case .offline: lostAnswer = true
        case .badEmail, .wait, .refused, nil: break
        }
    }

    private func reset() {
        step = .email
        request = nil
        attempt = nil
        wrongCodes = 0
        lostAnswer = false
        resendAfter = .distantPast
    }
}

extension StudioSession {
    /// A new key must not strand work that only the old one can stop.
    var runPodKeyChangeBlocked: String? {
        if demoMode { return "Close the demo project before connecting RunPod." }
        if hasStoppableCloudWork { return "Finish or stop the work running on RunPod before changing the key." }
        return busy ? "Wait for the current action to finish." : nil
    }
}

/// Email code first, the referral link beside it. The host shows the field for pasting a key below.
struct RunPodConnectView: View {
    let session: StudioSession
    var connected: () -> Void = {}
    @State private var address = ""
    @State private var code = ""

    private var signIn: RunPodSignIn {
        session.runPodSignIn
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch signIn.step {
            case .email:
                if session.gpu.provider is RunPodProvider {
                    DisclosureGroup("Connect with another email address") { emailForm.padding(.top, 6) }
                } else {
                    HStack(alignment: .top, spacing: 18) {
                        emailForm.frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .leading, spacing: 6) {
                            RunPodSignUpLink()
                            Text(RunPodProvider.signUpBonus).font(.callout).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            case .code: codeForm
            case .unsaved:
                Button("Save key") { Task { await signIn.saveAgain(for: session); finish() } }
                    .disabled(signIn.busy)
            case .connected:
                if let finding = signIn.finding { Text(finding) }
                HStack(spacing: 16) {
                    Button("Check key again") { Task { await signIn.checkAgain(for: session) } }
                    Button("Use another email address") { signIn.startOver() }.buttonStyle(.link)
                }.disabled(signIn.busy)
            }
            if let problem = signIn.problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            signIn.dropExpiredCode()
            if signIn.step == .connected, !(session.gpu.provider is RunPodProvider) { signIn.startOver() }
            address = signIn.email
        }
    }

    private var emailForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Type your email address and RunPod sends you a six-digit code. "
                + "It works for a new or an existing account.")
            TextField("Email address", text: $address).textContentType(.emailAddress).onSubmit(send)
            HStack(spacing: 12) {
                Button(signIn.busy ? "Sending…" : "Email me a code", action: send)
                    .disabled(signIn.busy || session.runPodKeyChangeBlocked != nil
                        || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("RunPod’s terms", destination: RunPodProvider.termsURL).font(.callout)
            }
        }
    }

    private var codeForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("RunPod sent a code to \(signIn.email). You can leave this window to read your email.")
            HStack(spacing: 12) {
                TextField("Six-digit code", text: $code).textContentType(.oneTimeCode)
                    .frame(width: 140).onSubmit(confirm)
                Button(signIn.busy ? "Connecting…" : "Connect", action: confirm)
                    .disabled(signIn.busy || session.runPodKeyChangeBlocked != nil || code.isEmpty)
            }
            HStack(spacing: 16) {
                TimelineView(.periodic(from: .now, by: 1)) { time in
                    let wait = Int(signIn.resendAfter.timeIntervalSince(time.date).rounded(.up))
                    Button(wait > 0 ? "Send a new code in \(wait) s" : "Send a new code") {
                        code = ""
                        Task { await signIn.resend() }
                    }.disabled(signIn.busy || wait > 0)
                }
                Button("Use another email address") {
                    code = ""
                    signIn.startOver()
                }.disabled(signIn.busy)
            }.buttonStyle(.link)
        }
    }

    private func send() {
        Task { await signIn.sendCode(to: address, for: session) }
    }

    /// Not tied to this view, so closing the sheet cannot lose a key that RunPod has already made.
    private func confirm() {
        let typed = code
        Task {
            await signIn.confirm(typed, for: session)
            code = ""
            finish()
        }
    }

    private func finish() {
        if signIn.step == .connected { connected() }
    }
}
