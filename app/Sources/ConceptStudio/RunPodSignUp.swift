import ConceptCore
import CryptoKit
import Foundation

/// RunPod's email sign-up, for a new or an existing account.
/// https://docs.runpod.io/api-reference-v2/signup/start-an-authentication-attempt
///
/// Every failure is worded here. RunPod's own error text is never shown or kept, because it could repeat
/// the address. The transport stays out of developer tracing for the same reason.
struct RunPodSignUp {
    /// The secret that ties a code to this Mac. It lives only in memory.
    struct Request {
        let email: String
        let verifier: String
        /// Sending the same request again after a lost connection does not send a second email.
        let id = UUID().uuidString

        init(email: String) throws {
            self.email = email
            verifier = try ChatGPTAuth.randomValue(bytes: 64)
        }

        var challenge: String {
            ChatGPTAuth.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
        }
    }

    struct Attempt: Equatable {
        let id: String
        let expires: Date
        let resendAfter: Date
    }

    enum Failure: LocalizedError, Equatable {
        case badEmail, wrongCode, ended, needsConsole, offline
        case wait(seconds: Int?)
        case refused(status: Int)

        var errorDescription: String? {
            switch self {
            case .badEmail: "RunPod did not accept this email address. Check it and try again."
            case .wrongCode: "That code is not right. Check the latest email from RunPod."
            case .ended:
                "This code no longer works. It expired, was already used or had too many wrong tries. "
                    + "Ask for a new one."
            case .needsConsole:
                "RunPod does not give keys by email to accounts with two-factor sign-in, a company sign-in or "
                    + "an organisation. Create an API key on RunPod’s site and paste it below."
            case .offline: "Studio could not reach RunPod. Check your internet connection and try again."
            case let .wait(seconds):
                if let seconds {
                    "RunPod asks you to wait \(seconds) second\(seconds == 1 ? "" : "s") before trying again."
                } else {
                    "RunPod asks you to wait a moment before trying again."
                }
            case let .refused(status):
                "RunPod could not complete this (HTTP \(status)). Try again, or paste an API key below."
            }
        }
    }

    static let keyName = "ConceptStudio"
    static let wrongCodeLimit = 5

    /// Cookies and caches stay off, because the answer to the last call is the key.
    static var liveTransport: any HTTPTransport {
        URLSessionTransport(session: URLSession(configuration: .ephemeral), timeout: 30, observed: false)
    }

    let transport: any HTTPTransport
    private let origin = URL(string: "https://api.runpod.io/v2/signup/authentication-attempts")!

    init(transport: any HTTPTransport) {
        self.transport = transport.refusingRedirects()
    }

    func start(_ request: Request) async throws -> Attempt {
        let reply = try await send(origin, [
            "email": .string(request.email), "keyName": .string(Self.keyName),
            "codeChallenge": .string(request.challenge),
        ], idempotency: request.id)
        if [400, 422].contains(reply.status) { throw Failure.badEmail }
        return try Self.attempt(reply)
    }

    func resend(_ attempt: Attempt, _ request: Request) async throws -> Attempt {
        let reply = try await send(
            origin.appendingPathComponent(attempt.id).appendingPathComponent("resend"),
            ["codeVerifier": .string(request.verifier)]
        )
        if reply.status == 404 { throw Failure.ended }
        return try Self.attempt(reply)
    }

    /// The key is returned once.
    func verify(_ attempt: Attempt, _ request: Request, code: String) async throws -> String {
        let reply = try await send(
            origin.appendingPathComponent(attempt.id).appendingPathComponent("verify"),
            ["code": .string(code), "codeVerifier": .string(request.verifier)]
        )
        switch reply.status {
        case 403: throw Failure.needsConsole
        case 404: throw Failure.ended
        case 422: throw Failure.wrongCode
        default: break
        }
        guard reply.status == 200,
              let key = (try? JSONValue(parsing: reply.body))?.objectValue?["credential"]?.objectValue?["apiKey"]?
                  .stringValue, !key.isEmpty else { throw Failure.refused(status: reply.status) }
        return key
    }

    private static func attempt(_ reply: HTTPResponse) throws -> Attempt {
        guard (200 ..< 300).contains(reply.status),
              let row = (try? JSONValue(parsing: reply.body))?.objectValue,
              let id = row["attemptId"]?.stringValue, id.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil,
              let expires = date(row["expiresAt"]) else { throw Failure.refused(status: reply.status) }
        return Attempt(id: id, expires: expires, resendAfter: date(row["resendAfter"]) ?? Date())
    }

    private static func date(_ value: JSONValue?) -> Date? {
        guard let text = value?.stringValue else { return nil }
        return (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    private func send(_ url: URL, _ body: JSONObject, idempotency: String? = nil) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let idempotency { request.setValue(idempotency, forHTTPHeaderField: "Idempotency-Key") }
        request.httpBody = JSONValue.object(body).pythonDumpsData()
        let reply: HTTPResponse
        do { reply = try await transport.send(request) } catch is CancellationError {
            throw CancellationError()
        } catch { throw Failure.offline }
        if reply.status == 429 { throw Failure.wait(seconds: reply.headers["retry-after"].flatMap(Int.init)) }
        return reply
    }
}

/// What a key can do, as far as reading shows. RunPod does not say what a key made by email may do.
struct RunPodKeyCheck {
    let key: String
    let transport: any HTTPTransport

    /// Reads only. Making a queue or renting a GPU cannot be tried without changing the account.
    private var reads: [(what: String, url: String, query: String?)] {
        [
            ("your render queues", "https://api.runpod.io/v2/serverless?limit=1", nil),
            ("the settings Studio saves for a queue", "https://api.runpod.io/v2/templates?limit=1", nil),
            ("saved secrets", "https://api.runpod.io/v2/account/secrets", nil),
            ("rented GPUs", "https://api.runpod.io/v2/pods?limit=1", nil),
            ("the service that creates queues", "https://api.runpod.io/graphql", "query { myself { id } }"),
        ]
    }

    /// A sentence for the person. It never claims more than was read.
    func summary() async -> String {
        var refused = [String](), unread = [String]()
        for read in reads {
            var request = URLRequest(url: URL(string: read.url)!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            if let query = read.query {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = JSONValue.object(["query": .string(query)]).pythonDumpsData()
            }
            guard let reply = try? await transport.refusingRedirects().send(request) else {
                unread.append(read.what)
                continue
            }
            let root = (try? JSONValue(parsing: reply.body))?.objectValue
            let answered = read.query == nil || root?["data"]?.objectValue?["myself"]?.objectValue != nil
            if [401, 403].contains(reply.status) || ((200 ..< 300).contains(reply.status) && !answered) {
                refused.append(read.what)
            } else if !(200 ..< 300).contains(reply.status) {
                unread.append(read.what)
            }
        }
        if !refused.isEmpty {
            return "Your key is saved, but RunPod does not let it open \(refused.formatted(.list(type: .or))). "
                + "Studio needs that. Create a key with full access on RunPod’s site and paste it below."
        }
        if !unread.isEmpty {
            return "Your key is saved. Studio could not check \(unread.formatted(.list(type: .or))) just now. "
                + "Press Check key again."
        }
        return "RunPod is connected, and your key can read what Studio needs. "
            + "Only your first render shows whether it can also make a queue."
    }
}
