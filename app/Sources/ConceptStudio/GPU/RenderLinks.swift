import ConceptCore
import Foundation

/// Private files reach a render worker as links that Hugging Face signs and that expire, so the worker never needs
/// the sign-in that can write. Links belong in the request to RunPod only. Saved takes and receipts keep the pinned
/// file.
struct RenderLinks {
    let payload: JSONObject
    /// The one storage address these links point at. The worker refuses any other.
    let host: String
    let expires: Date

    /// Time for the queue to start the job. Hugging Face gives an hour, so less means something changed.
    static let shortestUse: TimeInterval = 20 * 60
    /// A job that has not started by now would find its links expired.
    static let margin: TimeInterval = 2 * 60

    enum Problem: LocalizedError, Equatable {
        case unavailable, twoPlaces, needsToken

        var errorDescription: String? {
            switch self {
            case .unavailable:
                "Hugging Face did not give Studio a link to one of this take’s private files. Nothing was sent. "
                    + "Try again. If it happens again, paste a read token in Set up filmmaking."
            case .twoPlaces:
                "Hugging Face keeps this take’s private files in two places, and a render worker opens links to one. "
                    + "Nothing was sent. Paste a read token in Set up filmmaking to render this take."
            case .needsToken:
                "This model’s worker can read a private adapter only with a read token. Nothing was sent. "
                    + "Paste one in Set up filmmaking."
            }
        }
    }

    struct Expired: LocalizedError {
        var errorDescription: String? {
            "The take waited in RunPod’s queue until the links to its private files were about to expire. "
                + "Studio took it out before it started, so nothing was rendered. Render it again when you are ready."
        }
    }
}

extension RenderHub {
    /// Nil when the worker can open every file itself. `lasting` is how long the links must still work.
    func links(
        in payload: JSONObject, lasting: TimeInterval = RenderLinks.shortestUse, now: Date = Date()
    ) async throws -> RenderLinks? {
        guard account != nil else { return nil }
        var files = Set<String>(), fixed = Set<String>()
        for (key, value) in payload.pairs {
            // The worker takes a link for these. "run" is the saved run that a Cockpit job continues.
            // Anything else, such as an LTX adapter, has to be a pinned file on Hugging Face.
            if ["assets", "conditioning", "run"].contains(key) { files.formUnion(value.hubFiles) } else {
                fixed.formUnion(value.hubFiles)
            }
        }
        for file in fixed where try await !workerOpens(file) {
            // An add-on of the model, which its maker shares under terms of its own.
            if payload["ic_adapter"]?.hubFiles.contains(file) == true, let path = URL(string: file)?.pathComponents {
                throw RenderModelGated(repo: path.dropFirst().prefix(2).joined(separator: "/"))
            }
            throw RenderLinks.Problem.needsToken
        }
        var found = [String: (url: URL, expires: Date)]()
        for file in files where try await !workerOpens(file) {
            found[file] = try await link(to: file)
        }
        guard let first = found.values.first, let host = first.url.host() else { return nil }
        let expires = found.values.reduce(first.expires) { min($0, $1.expires) }
        guard found.values.allSatisfy({ $0.url.host() == host }) else { throw RenderLinks.Problem.twoPlaces }
        guard expires > now.addingTimeInterval(lasting) else { throw RenderLinks.Problem.unavailable }
        let linked = JSONValue.object(payload).replacingURLs(found.mapValues(\.url.absoluteString))
        return RenderLinks(payload: linked.objectValue ?? payload, host: host, expires: expires)
    }

    private func head(_ file: String, token: String?) async throws -> HTTPResponse {
        guard let url = URL(string: file) else { throw RenderLinks.Problem.unavailable }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return try await transport.refusingRedirects().send(request)
    }

    private func workerOpens(_ file: String) async throws -> Bool {
        let status = try await head(file, token: token).status
        if (200 ..< 400).contains(status) { return true }
        guard [401, 403, 404].contains(status) else { throw RenderLinks.Problem.unavailable }
        return false
    }

    /// Hugging Face answers a file request with a signed address. Only its storage may receive the worker.
    private func link(to file: String) async throws -> (url: URL, expires: Date) {
        let reply = try await head(file, token: account?.token())
        guard (300 ..< 400).contains(reply.status), let location = reply.headers["location"],
              let parts = URLComponents(string: location), let url = parts.url, parts.scheme == "https",
              parts.user == nil, parts.port == nil, parts.host?.hasSuffix(".hf.co") == true,
              let expires = Self.expiry(of: parts.queryItems ?? []) else { throw RenderLinks.Problem.unavailable }
        return (url, expires)
    }

    /// Hugging Face does not document how long a link lasts, so read it from the link.
    private static func expiry(of query: [URLQueryItem]) -> Date? {
        func value(_ name: String) -> String? {
            query.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        if let seconds = value("Expires").flatMap(TimeInterval.init) { return Date(timeIntervalSince1970: seconds) }
        guard let signed = value("X-Amz-Date"), let life = value("X-Amz-Expires").flatMap(TimeInterval.init),
              let start = try? Date(
                  signed,
                  strategy: .iso8601.year().month().day().time(includingFractionalSeconds: false)
                      .dateSeparator(.omitted).timeSeparator(.omitted)
              ) else { return nil }
        return start.addingTimeInterval(life)
    }
}

private extension JSONValue {
    var hubFiles: Set<String> {
        switch self {
        case let .object(object):
            object.pairs.reduce(into: []) { found, pair in
                if pair.key == "url", let url = pair.value.stringValue, url.hasPrefix("https://huggingface.co/") {
                    found.insert(url)
                } else { found.formUnion(pair.value.hubFiles) }
            }
        case let .array(items): items.reduce(into: []) { $0.formUnion($1.hubFiles) }
        default: []
        }
    }

    func replacingURLs(_ links: [String: String]) -> JSONValue {
        switch self {
        case let .object(object):
            .object(JSONObject(object.pairs.map { key, value in
                if key == "url", let link = value.stringValue.flatMap({ links[$0] }) { return (key, .string(link)) }
                return (key, value.replacingURLs(links))
            }))
        case let .array(items): .array(items.map { $0.replacingURLs(links) })
        default: self
        }
    }
}

extension RunPodServerless {
    static let linkHost = "RENDER_ASSET_HOST"

    /// The last step before a job is sent, so the links are as fresh as they can be. Studio takes a `watched` job out
    /// of the queue before its links expire. For any other, they have to outlast the time RunPod may keep it.
    func linked(
        _ payload: JSONObject, hub: RenderHub, on endpoint: Endpoint, watched: Bool
    ) async throws -> (JSONObject, Date?) {
        let lasting = watched ? RenderLinks.shortestUse : max(RenderLinks.shortestUse, lifetime)
        guard let links = try await hub.links(in: payload, lasting: lasting) else { return (payload, nil) }
        let reply = try await call(control.appendingPathComponent("serverless/\(endpoint.endpointID)"))
        guard var saved = try JSONValue(parsing: reply.body).objectValue?["env"]?.objectValue else {
            throw StudioError.message("RunPod did not return the settings of this queue. Nothing was sent. Try again.")
        }
        if saved[Self.linkHost] != .string(links.host) {
            guard try await hasNoWork(endpoint.endpointID) else {
                throw StudioError.message(
                    "Another job is using this queue. Nothing was sent. Render again when that job has finished."
                )
            }
            saved[Self.linkHost] = .string(links.host)
            _ = try await call(
                control.appendingPathComponent("templates/\(endpoint.templateID)"), method: "PATCH",
                body: ["env": .object(saved)]
            )
        }
        return (links.payload, links.expires)
    }
}
