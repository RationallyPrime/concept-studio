/// Account setup is distinct from validating the shot and authorising a paid job.
/// An existing rental or cached result can satisfy a build without a new account.
public struct FilmSetup: Equatable, Sendable {
    public enum Operation: Equatable, Sendable {
        /// `privateInputs`: the worker needs RefPacks, adapters or staged media from Hugging Face.
        case take(publish: Bool, long: Bool, privateInputs: Bool = false)
        case refPack(needsWorker: Bool)
        case training(gated: Bool, publishedDataset: Bool)
        case prompt
        case picture
    }

    public enum Requirement: CaseIterable, Sendable {
        case runPod, modelAccess, publishing, readToken, prompt, picture
    }

    public enum State: Equatable, Sendable {
        case met, missing, checking, unknown(String)
    }

    /// Whether the render model downloads without an account. Read from Hugging Face, never assumed.
    public enum ModelGate: Equatable, Sendable {
        case unchecked, open, gated
    }

    public static func needsPublisher(localPacks: Bool, repositories: String) -> Bool {
        localPacks && repositories.allSatisfy { $0.isWhitespace || $0 == "," }
    }

    public var states: [Requirement: State] = [:]
    public var modelGate = ModelGate.unchecked
    /// A read token typed into an earlier version still does everything a worker needs.
    public var usesPastedToken = false

    public init() {}

    public func requirements(for operation: Operation) -> [Requirement] {
        switch operation {
        case let .take(publish, long, privateInputs):
            var required: [Requirement] = [.runPod]
            if publish || (privateInputs && !usesPastedToken) { required.append(.publishing) }
            if modelGate == .gated || (usesPastedToken && (publish || privateInputs)) { required.append(.readToken) }
            if modelGate != .open || states[.modelAccess] != .met { required.append(.modelAccess) }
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
