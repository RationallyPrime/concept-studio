import ConceptCore
import Foundation

enum ProviderCredentialValidator {
    static func checkHuggingFace(
        token: String,
        transport: any HTTPTransport = URLSessionTransport()
    ) async throws {
        var request = URLRequest(url: HubClient.defaultEndpoint.appendingPathComponent("api/whoami-v2"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try await ProviderModelCatalog.responseData(request, provider: "Hugging Face", transport: transport)
    }

    static func checkRunPod(
        key: String,
        transport: any HTTPTransport = URLSessionTransport()
    ) async throws {
        var components = URLComponents(string: "https://api.runpod.io/v2/pods")!
        components.queryItems = [URLQueryItem(name: "limit", value: "1")]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        _ = try await ProviderModelCatalog.responseData(request, provider: "RunPod", transport: transport)
    }
}
