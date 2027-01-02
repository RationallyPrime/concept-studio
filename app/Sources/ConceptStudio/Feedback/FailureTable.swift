import Foundation

/// One failure Studio knows: a pattern taken from a real message (the app's, a provider's or a worker's),
/// and what to say about it. The first match wins, so the narrow ones come first.
struct FailureRule: Sendable {
    /// A case-insensitive regular expression. Its first capture group is handed to `fix`, and is what happened
    /// when `what` is empty and the text isn't kept whole.
    let match: String
    var what = ""
    var next = ""
    /// Only what the failure itself proves.
    var charge: FailureCharge?
    /// The failure can happen anywhere, so the place it happened says who was billed.
    var billedByPlace = false
    var fix: @Sendable (String?) -> FailureFix? = { _ in nil }
    /// Empty means any place. A worker's traceback is never a model service refusing the Mac.
    var places: [FailureSource] = []
    var keepsText = false
    var isUnknown = false

    static func first(for text: String, from source: FailureSource) -> (FailureRule, String?)? {
        for rule in all where rule.places.isEmpty || rule.places.contains(source) {
            guard let expression = try? NSRegularExpression(pattern: rule.match, options: .caseInsensitive),
                  let found = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            else { continue }
            let captured = (1 ..< found.numberOfRanges).lazy
                .compactMap { Range(found.range(at: $0), in: text) }.first.map { String(text[$0]) }
            return (rule, captured)
        }
        return nil
    }

    static let all = runPod + huggingFace + worker + modelServices + connection

    private static let queuesURL = URL(string: "https://console.runpod.io/serverless")!
    private static let claudeBillingURL = URL(string: "https://platform.claude.com/spending/billing")!

    private static let openRunPod: @Sendable (String?) -> FailureFix? = { _ in .link("Open RunPod", queuesURL) }
    private static let addMoney: @Sendable (String?) -> FailureFix? = { _ in
        .link("Add money at RunPod", RunPodProvider.billingURL)
    }

    private static let billing: @Sendable (String?) -> FailureFix? = { _ in
        .link("Open RunPod billing", RunPodProvider.billingURL)
    }

    private static func settings(_ anchor: SettingsAnchor) -> @Sendable (String?) -> FailureFix? {
        { _ in .settings(anchor) }
    }

    private static let compute: @Sendable (String?) -> FailureFix? = { _ in .compute }
    private static let modelPage: @Sendable (String?) -> FailureFix? = { repo in
        repo.flatMap { URL(string: "https://huggingface.co/" + $0.trimmingCharacters(in: ["."])) }
            .map { .link("Open the model’s page", $0) } ?? .settings(.huggingFace)
    }
}

// MARK: - RunPod and rented GPUs

extension FailureRule {
    private static let runPod: [FailureRule] = [
        // Studio's warnings about a running GPU end with the error that caused them. First, so that no rule for
        // that error can replace what they say about money.
        FailureRule(
            match: "^(Training did not start, because RunPod could not set a stop time"
                + "|This GPU has no stop time at RunPod yet|RunPod still stops this GPU at )",
            charge: .stillBilling, fix: compute, keepsText: true
        ),
        FailureRule(
            match: "worker places on your RunPod account are taken"
                + "|Runpod refused the worker endpoint:.*(worker|quota|limit)",
            what: "RunPod has no free worker place for this job.",
            next: "Wait for a running job to finish, or lower Max Workers on another queue at RunPod. "
                + "RunPod can also raise your account’s limit.",
            charge: .notSent, fix: openRunPod
        ),
        FailureRule(
            match: "Runpod refused the worker endpoint",
            what: "RunPod would not make a queue for this job.",
            next: "Try again. If it happens again, check your account at RunPod.",
            charge: .notSent, fix: openRunPod
        ),
        FailureRule(
            match: "RunPod rejected the job request|Private render submission returned HTTP 4(?!08)",
            what: "RunPod did not accept the job.",
            next: "Review the shot and try again. If it happens again, report it.", charge: .refused
        ),
        FailureRule(
            match: "RunPod.*(\\(402\\)|HTTP 402|insufficient (account )?(balance|funds|credit)"
                + "|balance is too low|not enough (balance|funds|credit))",
            what: "Your RunPod balance is too low.",
            next: "Add money at RunPod, then try again.", charge: .refused, fix: addMoney
        ),
        FailureRule(
            match: "RunPod could not accept your key|RunPod \\(40[13]\\)|Runpod serverless:.*(401|403|unauthorized)",
            what: "RunPod did not accept your key.",
            next: "Connect RunPod again in Settings. If a GPU is rented, check it at RunPod too.",
            fix: settings(.runPod)
        ),
        FailureRule(
            match: "Add your RunPod (API )?key", next: "Connect RunPod in Settings.",
            fix: settings(.runPod), keepsText: true
        ),
        FailureRule(
            // RunPod's words count only behind its own name: a GPU that is running says "not enough free GPU
            // memory" too.
            match: "RunPod \\(\\d+\\):[\\s\\S]*(not enough free gpu|no longer any instances|not enough gpus)"
                + "|This cloud GPU is not available now|This GPU is no longer available",
            what: "RunPod has no GPU of that kind free right now.",
            next: "Choose another GPU, or try again later.", charge: .noGPU, fix: compute
        ),
        FailureRule(
            match: "expired and RunPod no longer has it|RunPod no longer lists job|expired without a job ID",
            what: "RunPod dropped the job before Studio could collect it.",
            next: "Check Compute before you render it again.", charge: .mayHaveBeen, fix: billing
        ),
        FailureRule(
            match: "RunPod returned no job ID|No job ID received|Private render submission returned HTTP (408|5)",
            what: "RunPod did not say whether it took the job.",
            next: "Check the queue at RunPod before you try again, so you don’t pay twice.",
            charge: .stillBilling, fix: openRunPod
        ),
        FailureRule(
            match: "RunPod (has not confirmed|did not confirm) the stop|Stop is unconfirmed",
            what: "RunPod has not confirmed that the GPU stopped.",
            next: "Check it in Compute and on RunPod’s site.", charge: .stillBilling, fix: compute
        ),
        FailureRule(
            match: "cloud GPU disconnected|no longer reports .* for run",
            what: "Studio lost contact with the rented GPU.",
            next: "Check the GPU in Compute.", charge: .stillBilling, fix: compute
        ),
        FailureRule(
            match: "caption server stopped during startup",
            what: "The caption model did not start on the rented GPU.",
            next: "Check the GPU in Compute, or caption with a model service instead.",
            charge: .rental, fix: compute
        ),
        FailureRule(
            match: "Serverless job CANCELLED",
            what: "The job was stopped before it finished.",
            next: "Render it again when you are ready.", charge: .workerTime
        ),
        FailureRule(
            match: "Serverless job FAILED",
            what: "The job failed, and RunPod gave no reason.",
            next: "Try again. If it happens again, report it and include the details.",
            charge: .unsure, isUnknown: true
        ),
        FailureRule(
            match: "Could not check existing RunPod queues|RunPod omitted|RunPod could not complete this action"
                + "|RunPod did not return the (list of queues|worker limit)",
            what: "RunPod did not answer as Studio expected.",
            next: "Try again in a moment.", fix: openRunPod
        ),
        FailureRule(
            match: "RunPod \\(5\\d\\d\\)|Runpod serverless:",
            what: "RunPod had a problem.",
            next: "Check Compute, then try again.", charge: .unsure, fix: compute
        ),
        FailureRule(
            // Only the sentences about a job's one request. A fitting pair may have sent its first take.
            match: "Interrupted before submitting the (take|H3 Image batch|Cockpit run)"
                + "|Queueing was interrupted before submission",
            what: "Studio was interrupted before the job was sent.",
            next: "Review it and try again.", charge: .notSent
        ),
    ]
}

// MARK: - Hugging Face

extension FailureRule {
    private static let repository = "([\\w.-]+/[\\w.-]+)"

    private static let huggingFace: [FailureRule] = [
        FailureRule(
            match: "Hugging Face limited the model download|Rate limited:.*429 Too Many Requests",
            what: "Hugging Face limited the model download, so training did not start.",
            next: "Try again later. Signing in to Hugging Face before you rent helps.",
            charge: .rental, fix: settings(.huggingFace)
        ),
        FailureRule(
            match: "rejected this read token",
            what: "Hugging Face did not accept your read token.",
            next: "Sign in to Hugging Face in Set up filmmaking, at the top of Settings, or paste a new token there.",
            charge: .notSent, fix: settings(.setup)
        ),
        FailureRule(
            match: "Could not verify the Hugging Face read token",
            next: "", charge: .notSent, fix: settings(.setup), keepsText: true
        ),
        FailureRule(
            match: "cannot access the gated render model \(repository)"
                + "|not open to everyone on Hugging Face.*huggingface\\.co/\(repository)",
            what: "Your Hugging Face account can’t open this model yet.",
            next: "Accept the terms on the model’s page with the same account, then try again.",
            charge: .notSent, fix: modelPage
        ),
        FailureRule(
            match: "uses private files from Hugging Face",
            what: "This take needs your Hugging Face sign-in.",
            next: "Sign in from Set up filmmaking, at the top of Settings.", charge: .notSent, fix: settings(.setup)
        ),
        FailureRule(
            match: "did not give Studio a link to one of this take’s private files",
            what: "Hugging Face did not give Studio a link to one of this take’s private files.",
            next: "Try again. If it happens again, paste a read token in Set up filmmaking.",
            charge: .notSent, fix: settings(.setup)
        ),
        FailureRule(
            match: "can read a private adapter only with a read token",
            what: "This model’s worker can read a private adapter only with a read token.",
            next: "Paste one in Set up filmmaking, at the top of Settings.", charge: .notSent, fix: settings(.setup)
        ),
        FailureRule(
            match: "until the links to its private files were about to expire",
            what: "The take waited in RunPod’s queue for too long, so Studio took it out before it started.",
            next: "Render it again when you are ready. Studio makes new links each time.", charge: .noGPU
        ),
        FailureRule(
            match: "GatedRepo|access to model [\\w./-]+ is restricted|is restricted and you are not",
            what: "Hugging Face has not given your account access to a model this needs.",
            next: "Ask for access on the model’s page, then try again.",
            billedByPlace: true, fix: settings(.huggingFace)
        ),
        FailureRule(
            match: "does not have read permission|Could not find .* on Hugging Face"
                + "|RepositoryNotFound|Repository Not Found",
            what: "Studio could not open a repository on Hugging Face.",
            next: "Check its name, and that your sign-in or token may read it.",
            billedByPlace: true, fix: settings(.huggingFace)
        ),
        FailureRule(
            match: "Sign in with Hugging Face again|did not accept this authorization|could not renew this sign-in"
                + "|Hugging Face sign-in could not be read|Hugging Face returned (incomplete|unreadable) cred",
            what: "Studio needs you to sign in to Hugging Face again.",
            next: "Sign in from Settings, then try again.", fix: settings(.huggingFace)
        ),
        FailureRule(
            match: "Hugging Face.*HTTP 40[13]|401 Client Error|403 Client Error|Invalid username or password",
            what: "Hugging Face refused the request.",
            next: "Check your Hugging Face sign-in or token in Settings.",
            billedByPlace: true, fix: settings(.huggingFace)
        ),
        FailureRule(
            match: "Hugging Face.*HTTP 429|429 Too Many Requests.*huggingface",
            what: "Hugging Face is limiting how fast you can ask.",
            next: "Wait a while and try again.", billedByPlace: true
        ),
        FailureRule(
            match: "^Hugging Face: (?!transport)",
            what: "Hugging Face could not complete this.",
            next: "Try again in a moment. If it happens again, report it and include the details."
        ),
    ]
}

// MARK: - Render workers and training

extension FailureRule {
    private static let worker: [FailureRule] = [
        FailureRule(
            match: "out of memory|OutOfMemoryError",
            what: "The GPU ran out of memory.",
            next: "Try a shorter or smaller clip, fewer references, or a GPU with more memory.",
            billedByPlace: true
        ),
        FailureRule(
            match: "Could not read the frozen input|RENDER_ASSET_HOST",
            what: "The worker could not open one of this take’s private files, so it stopped before rendering.",
            next: "Render it again. Studio makes new links each time.", charge: .workerTime
        ),
        FailureRule(
            match: "No space left on device|insufficient disk space",
            what: "The rented machine ran out of disk space.",
            next: "Make room or rent a larger disk, then run it again.", billedByPlace: true
        ),
        FailureRule(
            match: "Missing or incomplete cached model|Cached model digest mismatch|Mounted inventory differs"
                + "|absent from this endpoint's cache|Missing render cache inventory",
            what: "The render worker does not have the model this job needs.",
            next: "Try again later. If it happens again, report it.", charge: .workerTime
        ),
        FailureRule(
            match: "exhausted the (render|still) time limit|LTX staging timed out|timed out before delivering"
                + "|Serverless job TIMED_OUT|Cockpit stopped before returning",
            what: "The job ran out of time on the worker.",
            next: "Try a shorter or smaller take.", charge: .workerTime
        ),
        FailureRule(
            match: "Comfy (failed|rejected)|local Comfy process did not start|rejected a Cockpit node"
                + "|did not deliver the requested stage|must deliver exactly one movie|wrote no receipt",
            what: "The render program on the worker failed.",
            next: "Try again. If it happens again, report it and include the details.", charge: .workerTime
        ),
        FailureRule(
            match: "ComfyUI (failed|history failed|could not)",
            what: "ComfyUI could not finish this.",
            next: "Read the ComfyUI log for the cause, then try again.", billedByPlace: true
        ),
        FailureRule(
            match: "ended without a trained model",
            what: "Training ended without a trained model.",
            next: "Read the training log for the cause.", charge: .rental, fix: compute, isUnknown: true
        ),
        FailureRule(
            match: "(This adapter was trained on [^\\n]*?, not H3 Image\\."
                + "|H3 Image has no layer for this adapter's \\S+\\."
                + "|This adapter has a missing or broken weight pair for \\S+\\."
                + "|This adapter's \\S+ is \\[[\\d, ]+\\]\\. H3 Image needs \\[[\\d, ]+\\]\\."
                + "|This adapter changes \\S+ twice\\."
                + "|H3 Image can't use this adapter's \\S+\\."
                + "|This adapter has no LoRA weights for H3 Image\\.)",
            next: "Choose another adapter, or render without this one.", charge: .workerTime
        ),
        // Studio's own sentences about a job: shown as written, with its cost when that is known.
        FailureRule(
            match: "^(Preparation ended|Preparation saved for reuse|Finished before the stop|Check the job in Compute"
                + "|Pod stopped\\.|Smooth motion needs|Review any remaining fitting take|RunPod refused this fitting"
                + "|Tracking ended on this Mac|The fitting job stopped|Interrupted before submitting\\.)",
            places: [.worker], keepsText: true
        ),
    ]
}

// MARK: - Model services

extension FailureRule {
    /// A status with no other service's name in front of it.
    private static let bare = "(^|Model service: )HTTP "

    private static func model(
        _ match: String, _ what: String, _ next: String, charge: FailureCharge?,
        fix: FailureFix? = .settings(.modelAccounts)
    ) -> FailureRule {
        FailureRule(match: match, what: what, next: next, charge: charge, fix: { _ in fix }, places: [.studio])
    }

    private static let modelServices: [FailureRule] = [
        FailureRule(
            match: "^You chose not to send this film to AI labs|^Studio has to ask you before it sends this film",
            charge: .notSent, fix: settings(.models), places: [.studio], keepsText: true
        ),
        FailureRule(
            match: "^No [\\w .]+ key is saved\\.", next: "Add the key, or choose another account.",
            charge: .notSent, fix: settings(.modelAccounts), places: [.studio], keepsText: true
        ),
        model(
            "credit balance is too low", "Your Claude API credit is used up.",
            "Add credit, or wait for your plan’s next monthly credit.", charge: .refused,
            fix: .link("Open Claude billing", claudeBillingURL)
        ),
        model(
            "insufficient_quota|exceeded your current quota|billing_hard_limit|credit_balance_exhausted"
                + "|Insufficient credits|\(bare)402",
            "This account has no credit or quota left.",
            "Add credit at the model service, or choose another account.", charge: .refused
        ),
        model(
            "ChatGPT usage limit reached", "You reached your ChatGPT plan’s usage limit.",
            "No API key was billed. Wait for the limit to reset, or check your usage.", charge: nil,
            fix: .link("Manage usage", URL(string: "https://chatgpt.com/settings/usage")!)
        ),
        FailureRule(
            match: "^ChatGPT (did not|blocked|cannot|could not|does not|is temporarily)|^This ChatGPT",
            fix: settings(.modelAccounts), places: [.studio], keepsText: true
        ),
        model(
            "refused the request \\(HTTP 40[13]\\)|\(bare)401|invalid[_ ]api[_ ]key|API key not valid",
            "The model service did not accept your key.", "Check the key in Settings.", charge: .refused
        ),
        model(
            "model_not_found|\(bare)404.*model|model .{0,80}does not exist",
            "The chosen model is not available to this account.", "Choose another model.", charge: .refused
        ),
        model(
            "context_length|maximum context|prompt is too long|request_too_large|\(bare)413",
            "There was too much to send in one request.",
            "Use fewer or smaller pictures, or shorter text.", charge: .refused, fix: nil
        ),
        model(
            "\(bare)(429|529)|rate_limit|RESOURCE_EXHAUSTED|overloaded_error",
            "The model service is busy, or is limiting how fast you can ask.",
            "Wait a minute and try again.", charge: .refused, fix: nil
        ),
        // A request that timed out may have been worked on.
        model(
            "\(bare)(5\\d\\d|408)", "The service had a problem.", "Try again in a few minutes.",
            charge: .unsure, fix: nil
        ),
        model(
            "Model service: HTTP 4\\d\\d", "The model service did not accept the request.",
            "Try again. If it happens again, report it and include the details.", charge: .refused
        ),
        model(
            "output (rejected|undecodable) after|did not fit the form|reply has no .*(text|content)",
            "The model’s answer was not in the form Studio needs.", "Try again, or choose another model.",
            charge: .answered
        ),
        model(
            "refusal: |prompt blocked", "The model declined this request.",
            "Change what you asked for, or choose another model.", charge: .unsure
        ),
        model(
            "reply could not be read|No final image was returned|Expected an image response",
            "The model’s answer could not be read.", "Try again.", charge: .unsure, fix: nil
        ),
    ]
}

// MARK: - The network, checked last because a service's own words say more

extension FailureRule {
    private static let connection: [FailureRule] = [
        FailureRule(
            // No charge: the text says nothing about what was sent before the connection went.
            match: "appears to be offline|not connected to the Internet|Could not connect to the server"
                + "|hostname could not be found",
            what: "Studio could not connect. Your Mac may be offline.",
            next: "Anything already running at RunPod may still be billing. Check your internet connection and "
                + "try again."
        ),
        FailureRule(
            match: "timed out|network connection was lost|connection was reset",
            what: "The connection dropped before an answer arrived.",
            next: "Check whether it arrived before you try again.", charge: .unsure
        ),
        FailureRule(
            match: "Could not reach the model provider|^(Hugging Face: )?transport: ",
            what: "Studio could not reach the service.",
            next: "Check your internet connection and try again.", charge: .unsure
        ),
    ]
}
