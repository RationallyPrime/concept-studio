import ConceptCore
import Foundation
import ShotsMedia

@MainActor extension StudioSession {
    /// A new RefPack from the pictures or clip an appearance has now, as Build RefPack makes one.
    func refPackJob(_ work: AgentWork, film: ProductionProject, quoteOnly: Bool) async throws -> PreparedAgentJob {
        let id = try AgentWork.worldItem(work.at)
        guard let asset = film.assets.first(where: { $0.id == id }) else {
            throw StudioError.message("Cast & World has nothing at this address.")
        }
        try film.requireWritable()
        guard let price = try await gpu.refPackBuildPrice() else {
            throw missingAccounts([FilmSetup.Requirement.runPod.title])
        }
        let job = UUID()
        let agentJob = AgentJob(
            id: job, kind: .refPack, title: "RefPack of \(asset.title)", most: MostItCanCost(serverless: [price])
        )
        if quoteOnly {
            return PreparedAgentJob(
                job: agentJob, needs: "A GPU with at least 24 GB. RunPod picks one, and Studio has no choice for it.",
                run: { nil }
            )
        }
        guard asset.picturesNeedingCut.isEmpty else {
            throw StudioError.message(
                "\(asset.picturesNeedingCut.count) of \(asset.title)’s pictures still need the director’s eye: they "
                    + "choose the cut-out or the original on its page in Cast & World. Nothing was started."
            )
        }
        let inputs = try asset.buildInputs(in: film.directory)
        let request = ReferenceAssetBuildRequest(
            slug: asset.slug, name: asset.name, trigger: nil,
            config: ProjectReferenceEditor.initialConfig(productionAsset: asset, restoration: nil),
            visualInputs: inputs.filter { $0.kind != .audio }, audioInput: inputs.first { $0.kind == .audio }
        )
        try GPUWorkspace.validateReferenceAssetRequest(request, in: film.directory)
        try requireAcceptedLicence(for: .referenceBuild, model: gpu.modelTable.nativeRecipeRow(.minimaxH3))
        try requireNoInterruptedBuild()
        try requireRefPackEndpoint()
        // Studio writes the RefPack's text only when it has none. After a no, it builds without.
        if asset.description.isBlank { try await requireAnswerAboutLabs([.describeReference], film: film) }
        return PreparedAgentJob(job: agentJob, result: "world/\(asset.id.uuidString)") { [self] in
            _ = try await makeReferenceAsset(request, in: film.directory, job: job)
            return nil
        }
    }
}
