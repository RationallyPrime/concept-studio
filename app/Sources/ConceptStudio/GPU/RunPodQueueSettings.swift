import ConceptCore
import Foundation

/// Keeps a saved queue on the settings this build needs, and checks them before anything is sent.
extension RunPodServerless {
    /// A queue made for a take that needed no Hugging Face account gets the token's reference when a later
    /// take needs it. Without a token on this Mac the reference goes away, because Hugging Face refuses even
    /// open files to a worker that sends an old token. It stays while an earlier job may still need it.
    func environmentChange(_ endpointID: String, _ config: JSONObject) async -> JSONObject {
        guard let render, let saved = config["env"]?.objectValue else { return [:] }
        let addsToken = saved["HF_TOKEN"] == nil && readsHub
        let dropsToken = saved["HF_TOKEN"] != nil && !readsHub
        let limit = "RENDER_TIMEOUT_SECONDS"
        let isShort = Self.seconds(saved[limit]) < Self.seconds(render.environment[limit])
        guard addsToken || dropsToken || isShort else { return [:] }
        if !addsToken { guard await (try? hasNoWork(endpointID)) == true else { return [:] } }
        var env = render.environment(readsHub: readsHub)
        if let host = saved[Self.linkHost] { env[Self.linkHost] = host }
        return ["env": .object(env)]
    }

    private static func seconds(_ value: JSONValue?) -> Int {
        value?.stringValue.flatMap(Int.init) ?? .max
    }

    /// Queues made by earlier builds stop a long take too soon. A queue that is working keeps its limit for now.
    func raiseTimeLimit(_ endpointID: String, _ config: JSONObject) async throws {
        guard let render, let limit = config["timeout"]?.intValue, limit < Int(render.queueTimeout * 1000),
              await (try? hasNoWork(endpointID)) == true else { return }
        _ = try await call(
            control.appendingPathComponent("serverless/\(endpointID)"), method: "PATCH",
            body: ["timeout": .int(Int(render.queueTimeout * 1000))]
        )
    }

    func verifyRenderEndpoint(
        _ endpoint: Endpoint, route: ServerlessRenderRoute, ltxImage: String? = ServerlessRenderRoute.ltxImage
    ) async throws {
        let image = try route.image(ltxImage: ltxImage)
        let reply = try await call(control.appendingPathComponent("serverless/\(endpoint.endpointID)"))
        let config = try JSONValue(parsing: reply.body).objectValue
        let workers = config?["workers"]?.objectValue
        let gpu = config?["gpu"]?.objectValue
        guard endpoint.image == image, config?["image"]?.stringValue == image,
              !route.isNative || config?["env"]?.objectValue?["H3_ROLE"] == route.environment["H3_ROLE"],
              !readsHub || config?["env"]?.objectValue?["HF_TOKEN"] == ServerlessRenderRoute.hubToken,
              route.environment.pairs.allSatisfy({ key, value in
                  let current = config?["env"]?.objectValue?[key]
                  guard key == "RENDER_TIMEOUT_SECONDS" else { return current == value }
                  return current?.stringValue.flatMap(Int.init).map { $0 >= Int(executionLimit) - 80 } == true
              }),
              config?["timeout"]?.intValue ?? 0 >= Int(executionLimit * 1000),
              // How long a worker waits for the next job, and how many there are, is the account owner's business.
              workers?["min"]?.intValue == 0, workers?["max"]?.intValue ?? 0 >= 1, gpu?["count"]?.intValue == 1,
              gpu?["pools"]?.arrayValue == [.string(route.pool)],
              !route.usesStudioLocations ||
              Set(config?["dataCenterIds"]?.arrayValue?.compactMap(\.stringValue) ?? [])
              == Set(NativeH3Shot.locations) else {
            throw StudioError
                .message("The render endpoint settings changed. Check this queue in RunPod before rendering.")
        }
    }
}
