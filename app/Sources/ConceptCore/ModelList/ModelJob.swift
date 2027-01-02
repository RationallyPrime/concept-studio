import Foundation

/// Everything Studio asks a model to do. A new button that calls a model gets a case here and an entry in
/// `ModelList.json`, so it is chosen, shaped and offered in the menu like the others. Give the entry its facts and
/// limit, and add `JobInstructions/<case>.md`, and `ModelBrief` gathers, asks and checks for it.
public enum ModelJob: String, CaseIterable, Codable, Sendable {
    /// Captions and training
    /// Caption a picture or clip, also for Compare, regularisation pictures and the connection test.
    case caption
    /// The optional second model that checks a caption.
    case captionReview
    case datasetAdvice, draftBoundary, assignConcepts
    /// Write the description of a RefPack.
    case describeReference
    /// Read the sample pictures of a training run.
    case compareCheckpoints
    /// Explain one Cockpit control.
    case explainControl

    /// Help: answer “how do I…” from the manual, and say what a failure Studio doesn't know means.
    case answerHelp, explainFailure

    // Film
    /// Shot prompts for H3 and LTX, from a shot page, Blockout or Cockpit.
    case writeShotPrompt
    case checkWording, directReveal
    /// Place people in Blockout from a written row.
    case stageScene
    case nameTake, reviewCut, directorNote, improvePicturePrompt

    // These keep a setting of their own, so the list has no pick for them.
    /// The writer on the user's own ComfyUI server, chosen in Cockpit.
    case cockpitWriter
    case makePicture, speakLines
    /// The self-hosted judge of a training report.
    case judgeReport

    public var isChosenFromList: Bool {
        switch self {
        case .cockpitWriter, .makePicture, .speakLines, .judgeReport: false
        default: true
        }
    }
}

/// Who answers a job and who is billed for it. `rawValue` is the endpoint kind a job file uses, plus `chatgpt`
/// for a ChatGPT plan. The plan and an OpenAI key are two accounts, so choosing one never bills the other.
public struct ModelAccount: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let anthropic = ModelAccount(rawValue: "anthropic")
    public static let chatgpt = ModelAccount(rawValue: "chatgpt")
    public static let google = ModelAccount(rawValue: "google")
    public static let meta = ModelAccount(rawValue: "meta")
    public static let openai = ModelAccount(rawValue: "openai")
    public static let xai = ModelAccount(rawValue: "xai")
    public static let openrouter = ModelAccount(rawValue: "openrouter")
    public static let vercel = ModelAccount(rawValue: "vercel")
    /// A server the user runs or rents. It has the model they started it with and no picks.
    public static let ownServer = ModelAccount(rawValue: "vllm")

    /// The lab behind the account. nil for a gateway that carries every lab, and for the user's own server.
    var lab: String? {
        switch rawValue {
        case "anthropic", "google", "meta", "openai", "xai": rawValue
        case "chatgpt": "openai"
        case "gateway/anthropic": "anthropic"
        case "gateway/google", "gateway/google-cloud": "google"
        case _ where rawValue.hasPrefix("gateway/"): "openai"
        default: nil
        }
    }

    /// Whether what it is sent leaves the user's own machines. A server they run or rent is theirs.
    public var isLab: Bool {
        self != .ownServer
    }

    var isPydanticGateway: Bool {
        rawValue.hasPrefix("gateway/")
    }
}

/// Medium is our pick for each job. Small and large move every job one step at the same lab.
public enum ModelTier: String, CaseIterable, Codable, Sendable {
    case small, medium, large
}

/// The user's own choice for one job. Without a model, the account answers with our pick for the job.
public struct ModelChoice: Equatable, Codable, Sendable {
    public var account: ModelAccount
    public var model: String?

    public init(account: ModelAccount, model: String? = nil) {
        self.account = account
        self.model = model
    }
}

/// What a model can be sent.
public enum ModelMedia: String, Codable, Sendable {
    case pictures, clips, sound
}
