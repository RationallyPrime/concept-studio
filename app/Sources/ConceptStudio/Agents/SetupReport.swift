import ConceptCore
import Foundation

/// What still stands between a person and a first take, as the open window knows it, for an AI app that is helping
/// with setup. It carries no key, address or path.
struct SetupReport: Codable, Equatable {
    struct Step: Codable, Equatable {
        enum State: String, Codable {
            case done, missing, problem
            /// Studio can't tell.
            case unknown
        }

        let step: String
        let state: State
        /// What to do about it. Nil once it is done.
        var todo: String?
    }

    var version = StudioVersion.marketing
    var forAFirstTake: [Step] = []
    var onlyForSomeWork: [Step] = []
    var rule = "The person does what todo says, in ConceptStudio or their browser. Never ask them for a key, a "
        + "password or a code."

    /// Only a window that is open knows the rest.
    static let closed = SetupReport(forAFirstTake: [.init(
        step: "Open ConceptStudio", state: .missing,
        todo: "You can do this yourself with “open -a ConceptStudio”. Then ask again."
    )])
}

extension StudioSession {
    /// The checks of Set up filmmaking, run now and put in words. Nothing is checked or sent before the person has
    /// accepted the terms.
    func setupReport() async -> SetupReport {
        if demoMode {
            return SetupReport(forAFirstTake: [.init(
                step: "Close the demo project", state: .missing, todo: "Choose File, then Close project."
            )])
        }
        let accepted = telemetry.hasAcceptedTerms
        var report = SetupReport(forAFirstTake: [.init(
            step: "Accept Studio’s terms", state: accepted ? .done : .missing,
            todo: accepted ? nil : "Studio shows Before you start when it opens. Read it and choose Continue."
        )])
        guard accepted else { return report }
        let route = ServerlessRenderRoute.fl2va
        let take = FilmSetup.Operation.take(publish: false, long: false)
        await loadFilmConnections(take, all: true)
        await filmAccounts.refresh(self, route: route, transport: filmAccounts.web)
        let setup = filmSetup(for: route)
        report.forAFirstTake += setup.requirements(for: take).map { Self.step($0, setup) }
        report.forAFirstTake += [
            .init(
                step: "Money on RunPod", state: .unknown,
                todo: "Studio can’t see the balance. Add money at \(RunPodProvider.billingURL.absoluteString)"
            ),
            licenceStep(route),
            .init(
                step: "Open a film", state: production == nil ? .missing : .done,
                todo: production == nil
                    ? "Choose New film… in Studio and pick its folder, or open a film you already have." : nil
            ),
        ]
        report.onlyForSomeWork = [.publishing, .prompt, .picture].map { Self.step($0, setup) }
        return report
    }

    private func licenceStep(_ route: ServerlessRenderRoute) -> SetupReport.Step {
        let waiting = gpu.unacceptedLicence(for: route) != nil
        return .init(
            step: "Accept the video model’s licence", state: waiting ? .missing : .done,
            todo: waiting ? "Studio shows it at the first Render. Read it and choose Accept." : nil
        )
    }

    private static func step(_ item: FilmSetup.Requirement, _ setup: FilmSetup) -> SetupReport.Step {
        switch setup.states[item] ?? .missing {
        case .met: .init(step: item.title, state: .done)
        case .missing: .init(step: item.title, state: .missing, todo: item.todo)
        case .checking: .init(step: item.title, state: .unknown, todo: "Still checking. Ask again in a moment.")
        case let .unknown(reason):
            .init(step: item.title, state: .problem, todo: AgentWords.withoutPaths(
                ShotPromptWriter.withoutSecrets(FailureExplanation.summary(reason)), film: nil
            ) + " " + item.todo)
        }
    }
}

private extension FilmSetup.Requirement {
    var todo: String {
        let setup = "Open Settings (Command-comma) and choose Set up filmmaking."
        return switch self {
        case .runPod:
            "\(setup) Under RunPod, type your email address, then the six-digit code RunPod emails you. RunPod "
                + "gives Studio the key. If your account can’t use a code, paste a key there instead."
        case .modelAccess:
            "\(setup) Open Access to the render model, then accept the terms on Hugging Face’s page."
        case .readToken:
            "\(setup) Choose Approve read access and approve in your browser."
        case .publishing:
            "Needed for takes with your own references, adapters or large clips, and to publish. \(setup) Choose "
                + "Sign in with Hugging Face and approve in your browser."
        case .prompt:
            "Needed for AI writing and takes over 15 seconds. In Settings, connect a model account."
        case .picture:
            "Needed to make pictures. \(setup) Open Make and edit pictures and add a key."
        }
    }
}
