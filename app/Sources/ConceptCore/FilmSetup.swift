/// Account setup is distinct from validating the shot and authorising a paid job.
/// An existing rental or cached result can satisfy a build without a new account.
public struct FilmSetup: Equatable, Sendable {
    public enum Operation: Equatable, Sendable {
        case take(publish: Bool, long: Bool)
        case refPack(needsWorker: Bool)
        case training(gated: Bool, publishedDataset: Bool)
        case prompt
        case picture
    }

    public enum Requirement: CaseIterable, Sendable {
        case runPod, readToken, modelAccess, publishing, prompt, picture
    }

    public enum State: Equatable, Sendable {
        case met, missing, checking, unknown(String)
    }

    public static func needsPublisher(localPacks: Bool, repositories: String) -> Bool {
        localPacks && repositories.allSatisfy { $0.isWhitespace || $0 == "," }
    }

    public var states: [Requirement: State] = [:]

    public init() {}

    public func requirements(for operation: Operation) -> [Requirement] {
        switch operation {
        case let .take(publish, long):
            var required: [Requirement] = [.runPod, .readToken, .modelAccess]
            if publish { required.append(.publishing) }
            if long { required.append(.prompt) }
            return required
        case let .training(gated, publishedDataset):
            if gated { return [.runPod, .publishing, .modelAccess] }
            return publishedDataset ? [.runPod, .publishing] : [.runPod]
        case let .refPack(needsWorker): return needsWorker ? [.runPod] : []
        case .prompt: return [.prompt]
        case .picture: return [.picture]
        }
    }

    public func outstanding(for operation: Operation) -> [Requirement] {
        requirements(for: operation).filter { states[$0] != .met }
    }
}
