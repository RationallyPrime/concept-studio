import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// Local checks only. Account and worker observations describe a delivery path, never the shot itself.
struct ShotRequirements {
    var setup: [String] = []
    var cast: [String] = []
    var staging: [String] = []

    var problems: [String] {
        setup + cast + staging
    }
}

extension ShotPlan {
    func keyframeIssue(for shot: Shot) -> String? {
        guard shot.model == .ltx25, source(for: .last) != .none else { return nil }
        if ltxDraftOnly == true { return LTXClip.draftHasNoLast }
        return source(for: .first) == .none ? LTXClip.lastNeedsFirst : nil
    }

    var h3Variant: H3VideoVariant {
        if controls["41.unet_name"] == .string(Self.referenceCheckpoint) { return .ref2va }
        return H3VideoVariant(hasRefPack: routes.contains { $0.method == .refpack })
    }

    func recipeDescription(for shot: Shot) -> String {
        if shot.model == .h3 { return "\(h3Variant.title) · \(recipe(for: shot).title)" }
        if source(for: .last) != .none,
           source(for: .first) == .none { return "LTX-2.5 distilled · Last frame only (unsupported)" }
        if ltxDraftOnly == true {
            return ltxKeyframeMode == .none ? "LTX-2.5 draft · Text to video" : "LTX-2.5 draft · First frame"
        }
        switch ltxKeyframeMode {
        case .none: return "LTX-2.5 distilled · Text to video"
        case .first: return "LTX-2.5 distilled · First frame"
        case .firstAndLast: return "LTX-2.5 distilled · First and last frames"
        }
    }
}

extension ProductionProject {
    func shotRequirements(
        scene: PrevisScene, shot: Shot, plan: ShotPlan, edit: SceneEdit,
        adapterFolder: (UUID) throws -> URL
    ) -> ShotRequirements {
        var result = ShotRequirements()
        if !plan.hasValidDuration(for: shot) { result.setup.append(ShotPlan.durationError(for: shot)) }
        do { _ = try ShotFrame(shot: shot, plan: plan).resolution() } catch {
            result.setup.append(error.localizedDescription)
        }
        if plan.h3BeatStarts != nil, plan.hasValidDuration(for: shot), plan.recipe(for: shot) == .longTake {
            do { _ = try plan.promptTiming(for: shot) } catch { result.setup.append(error.localizedDescription) }
        }
        if plan.hasShotText(for: shot), shot.model == .ltx25 {
            result.setup += ShotPromptCompiler.ltxProblems(in: plan.shotText(for: shot))
        }
        result.cast = castIssues(scene: scene, shot: shot, plan: plan, adapterFolder: adapterFolder)
        if shot.model == .h3, let guide = plan.timedGuide {
            do {
                try guide.check(in: shot, plan: plan)
            } catch { result.staging.append(error.localizedDescription) }
        }
        if let problem = plan.keyframeIssue(for: shot) { result.staging.append(problem) }
        for endpoint in ShotFrameEndpoint.allCases {
            switch plan.source(for: endpoint) {
            case .none, .blockout: break
            case .previousShot:
                if let reason = PreviousShotFrame(scene: scene, shotID: shot.id, edit: edit).unavailableReason {
                    result.staging.append(reason)
                }
            case let .picture(path):
                if ReferenceAssetPaths.confinedURL(relativePath: path, in: directory) == nil {
                    result.staging.append("Replace the missing picture for \(endpoint.rawValue.lowercased()).")
                }
            }
        }
        return result
    }
}

struct ShotRequirementsView: View {
    let session: StudioSession
    let project: ProductionProject
    let shot: Shot
    let plan: ShotPlan
    let requirements: ShotRequirements

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.advancedUser {
                Text(plan.recipeDescription(for: shot)).fontWeight(.medium)
                Text("\(shot.frameCount) frames at 24 fps").foregroundStyle(.secondary)
            }
            if !plan.hasShotText(for: shot) { Text(ShotPlan.emptyShotMessage) }
            ForEach(requirements.setup.indices, id: \.self) { Text(requirements.setup[$0]) }
            corrections(requirements.cast, at: .cast)
            corrections(requirements.staging, at: .staging)
            if !session.demoMode {
                Divider()
                if shot.model == .ltx25 {
                    let rental = session.compute.rental
                    let usesPod = rental.mayBeBilling || !plan.supportsLTXQueue || ServerlessRenderRoute.ltxImage == nil
                    if ServerlessRenderRoute.ltxImage == nil {
                        Text(ServerlessRenderRoute.unavailable)
                    } else {
                        ShotAccountSummary(session: session, project: project, shot: shot, plan: plan, details: true)
                    }
                    if usesPod {
                        if session.advancedUser, !(session.gpu.provider is RunPodProvider) {
                            SettingsLink { Text("Set up RunPod") }
                        }
                        if let policy = rental.receipt?.protection, rental.mayBeBilling {
                            if !policy.resolvedProfile.includesLTX {
                                Text("The current rental was started without LTX weights.")
                            } else if rental.readyURL == nil {
                                Text("Waiting for the rental to confirm readiness.")
                            }
                        } else if session.advancedUser {
                            Text("Template access to LTX weights is unverified. Check the read secret before renting.")
                        }
                        Button("Review Compute") { session.workspace = .compute }
                    }
                } else {
                    ShotAccountSummary(session: session, project: project, shot: shot, plan: plan, details: true)
                }
            }
        }
        .font(.callout)
        .buttonStyle(.link)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func corrections(_ reasons: [String], at step: ShotStep) -> some View {
        if !reasons.isEmpty {
            ForEach(reasons.indices, id: \.self) { Text(reasons[$0]) }
            Button("Open \(step.title)") { session.showShotStep(step) }
        }
    }
}

struct ShotAccountSummary: View {
    let session: StudioSession
    let project: ProductionProject
    let shot: Shot
    let plan: ShotPlan
    var details = false
    @AppStorage("ConceptStudio.renderHubRepositories") private var renderRepos = ""

    var body: some View {
        let route = NativeH3Shot(shot: shot, plan: plan, project: project) == nil
            ? ServerlessRenderRoute(model: shot.model, plan: plan) : .nativeH3
        let publish = FilmSetup.needsPublisher(
            localPacks: plan.h3Variant == .ref2va && !project.refPacksPendingPublication(for: plan.routes).isEmpty,
            repositories: renderRepos
        )
        let operation = FilmSetup.Operation.take(publish: publish, long: plan.recipe(for: shot) == .longTake)
        let setup = session.filmSetup(for: route)
        let remaining = setup.outstanding(for: operation)
        if session.advancedUser, !details, shot.model == .h3 { ShotSpeedAdvice(plan: plan) }
        if details, session.advancedUser {
            ForEach(remaining, id: \.self) { item in
                let state = setup.states[item]
                Text(item.title)
                switch state {
                case .checking: Text("Checking…").foregroundStyle(.secondary)
                case let .unknown(reason): Text(reason).foregroundStyle(.secondary)
                case nil: Text("Not checked yet.").foregroundStyle(.secondary)
                default: EmptyView()
                }
            }
        }
        FilmSetupButton(
            session: session, operation: operation, route: route,
            label: remaining.isEmpty ? "Accounts ready" : "Finish setup (\(remaining.count))…"
        )
        .task(id: operation) { await session.loadFilmConnections(operation) }
        .task(id: route.rawValue + session.gpu.runpodKeyFingerprint + String(session.providerCredentialRevision)) {
            await session.filmAccounts.refresh(session, route: route)
        }
    }
}
