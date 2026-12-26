import Foundation

package extension HubClient {
    /// The worker can stage bytes. Only Studio can commit a pointer to the private dataset.
    func workerUploadTicket(repo: RepoID) async throws -> JSONObject {
        try await requirePrivateDataset(repo)
        let path = "/api/datasets/\(Self.encodePath(repo.id))/xet-write-token/main"
        let query = try await request("GET", url(path))
        let response = try await transport.refusingRedirects().send(query)
        guard response.status == 200,
              response.headers["x-xet-cas-url"] == "https://cas-server.xethub.hf.co",
              let ticket = response.headers["x-xet-access-token"], !ticket.isEmpty, !ticket.hasPrefix("hf_"),
              let expiry = response.headers["x-xet-token-expiration"].flatMap(Int.init),
              Double(expiry) > Date().timeIntervalSince1970 else {
            throw ConfigurationError("Hugging Face could not issue a temporary private upload ticket.")
        }
        return ["token": .string(ticket), "expires": .int(expiry)]
    }

    func workerFile(repo: RepoID, path: String, revision: String) async throws -> HubFile? {
        guard Self.isCommitSHA(revision) else { throw ConfigurationError("Missing worker file revision.") }
        let endpoint = try url("/api/datasets/\(Self.encodePath(repo.id))/paths-info/\(revision)")
        let query = try await jsonRequest("POST", endpoint, body: ["paths": .array([.string(path)])])
        let response = try await send(query)
        guard let rows = try parseJSON(response.body).arrayValue, rows.count <= 1 else {
            throw ConfigurationError("Invalid worker file listing.")
        }
        guard let item = rows.first else { return nil }
        guard let file = try HubFile(treeItem: item), file.path == path, file.isLFS else {
            throw ConfigurationError("Unexpected worker file.")
        }
        return file
    }
}
