import ConceptCore
import Foundation

extension GPUWorkspace {
    /// A pasted read token belongs to the person's Hugging Face account, so changing RunPod keeps it.
    var renderTokenKey: String {
        H3VideoVariant.secret
    }

    /// Versions 1.0 to 1.3 filed the token under the RunPod key it was typed beside.
    func keepRenderToken() {
        let earlier = "\(H3VideoVariant.secret).\(runpodKeyFingerprint)"
        guard !runpodKeyFingerprint.isEmpty, let token = try? secrets.read(earlier), !token.isEmpty else { return }
        do {
            if try secrets.read(renderTokenKey)?.isEmpty != false {
                try secrets.save(token, account: renderTokenKey)
            }
            try secrets.save("", account: earlier)
        } catch { /* The earlier entry stays, and the next launch tries again. */ }
    }
}

extension StudioSession {
    var pastedReadToken: String {
        ((try? secrets.read(gpu.renderTokenKey)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What a render job may read. A pasted token does all of it. Without one, the sign-ins on this Mac do.
    func renderHub(token: String, transport: any HTTPTransport) -> RenderHub {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.isEmpty else { return RenderHub(token: token, transport: transport) }
        let person = huggingFace, reader = modelReader
        return RenderHub(token: "", transport: transport, account: .init(
            token: { try await person.optionalAccessToken() },
            modelToken: { try await reader.optionalAccessToken(lasting: $0) }
        ))
    }

    /// Gives the worker its read access as a RunPod secret. Nothing that can write goes this way.
    func storeRenderToken(_ token: String, provider: RunPodProvider) async throws {
        guard !token.isEmpty else { return }
        try await provider.storeSecret(name: H3VideoVariant.secret, value: token)
    }

    /// Lets a worker download models that ask for an account. The browser shows what the approval covers.
    func approveModelReading() async {
        guard !demoMode, !busy, await modelReader.signIn(), !demoMode, !Task.isCancelled else { return }
        dropPastedToken(from: modelReader)
        providerCredentialsDidChange()
    }

    func removeModelReading() async {
        guard !demoMode, !busy else { return }
        await modelReader.signOut()
        if !demoMode, !Task.isCancelled { providerCredentialsDidChange() }
    }

    /// A sign-in takes over from a token typed into an earlier version.
    func dropPastedToken(from connection: HuggingFaceConnection) {
        guard !pastedReadToken.isEmpty else { return }
        do {
            try secrets.save("", account: gpu.renderTokenKey)
            connection.message += " Studio removed the read token you pasted before from this Mac. "
                + "You can delete it on Hugging Face too."
        } catch { connection.errorMessage = Self.describe(error) }
    }
}
