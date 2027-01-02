import ConceptCore
import Foundation

enum CaptionCommandAction: Equatable {
    struct ValidateOptions: Equatable {
        let jobPath: String
        var skillPath: String?
        var profile: String?
    }

    struct ShowPromptOptions: Equatable {
        let jobPath: String
        let sampleID: String
        var critic = false
        var skillPath: String?
        var profile: String?
    }

    struct RunOptions: Equatable {
        let jobPath: String
        var imagesPath: String?
        var repoID: String?
        var outPath: String?
        var toRepoID: String?
        var only: [String] = []
        var overwrite = false
        var dryRun = false
        var noPush = false
        var endpoint: String?
        var criticEndpoint: String?
        var skillPath: String?
        var profile: String?
        var concurrency: Int?
        var revision = "main"
        var captionColumn = "caption"
        var commitMessage = "Add captions (concept-captioner)"
    }

    struct HFPullOptions: Equatable {
        let repoID: String
        let destinationPath: String
        var revision = "main"
        var captionColumn = "caption"
        var overwrite = false
    }

    struct HFPushJobOptions: Equatable {
        let jobPath: String
        let repoID: String
        var revision = "main"
        var commitMessage = "Update concept-captioner/job.yaml"
    }

    struct HFFetchJobOptions: Equatable {
        let repoID: String
        let destinationPath: String
        var revision = "main"
    }

    struct HFWriteBackOptions: Equatable {
        let imagesPath: String
        let repoID: String
        var revision = "main"
        var captionColumn = "caption"
        var commitMessage = "Add captions (concept-captioner)"
        var noPush = false
    }

    case help
    case validate(ValidateOptions)
    case showPrompt(ShowPromptOptions)
    case run(RunOptions)
    case hfPull(HFPullOptions)
    case hfPushJob(HFPushJobOptions)
    case hfFetchJob(HFFetchJobOptions)
    case hfWriteBack(HFWriteBackOptions)
}

enum CaptionCommandParser {
    static let usage = """
    ConceptStudio caption validate JOB [--skill DIR] [--profile NAME_OR_PATH]
    ConceptStudio caption show-prompt JOB SAMPLE_ID [--critic] [--skill DIR] [--profile NAME_OR_PATH]
    ConceptStudio caption run JOB (--images DIR | --repo OWNER/NAME) [--out DIR | --to-repo OWNER/NAME]
        [--only ID ...] [--overwrite] [--dry-run] [--no-push]
        [--endpoint PROVIDER:MODEL] [--critic-endpoint PROVIDER:MODEL]
        [--skill DIR] [--profile NAME_OR_PATH] [--concurrency N]
        [--revision REV] [--caption-column COL] [--message MSG]
    ConceptStudio caption hf pull --repo OWNER/NAME --to DIR [--revision REV] [--caption-column COL] [--overwrite]
    ConceptStudio caption hf push-job JOB --repo OWNER/NAME [--revision REV] [--message MSG]
    ConceptStudio caption hf fetch-job --repo OWNER/NAME --to JOB [--revision REV]
    ConceptStudio caption hf write-back --images DIR --repo OWNER/NAME [--revision REV] [--caption-column COL]
        [--message MSG] [--no-push]

    Start with validate, then show-prompt for one mapped sample. Neither calls a model.
    Example from a source checkout: ConceptStudio caption validate app/Examples/job.example.yaml
    The installed app needs absolute paths it can read. Use the checkout build for repo fixtures.
    Resolve job-relative skill and profile paths beside the job. CLI overrides use the current directory.

    run --dry-run lists the selection without inference. A remote source can still contact the Hub.
    run --no-push can spend inference credits. It suppresses publication only.
    --overwrite leaves human-final captions intact. Hub write-back and job uploads require private datasets.
    Preview changes with hf write-back --no-push before committing them.
    """

    static func parse(_ arguments: [String]) throws -> CaptionCommandAction {
        guard let subcommand = arguments.first else { throw StudioError.message(usage) }
        if subcommand == "--help" || subcommand == "-h" || subcommand == "help" { return .help }
        let rest = Array(arguments.dropFirst())
        if rest == ["--help"] || rest == ["-h"] { return .help }
        switch subcommand {
        case "validate":
            return try .validate(parseValidate(rest))
        case "show-prompt":
            return try .showPrompt(parseShowPrompt(rest))
        case "run":
            return try .run(parseRun(rest))
        case "hf":
            return try parseHF(rest)
        default:
            throw StudioError.message("Unknown caption subcommand '\(subcommand)'.\n\n\(usage)")
        }
    }

    private static func parseValidate(_ args: [String]) throws -> CaptionCommandAction.ValidateOptions {
        guard let jobPath = args.first, !jobPath.hasPrefix("-") else {
            throw StudioError.message("validate requires a job.yaml path.\n\n\(usage)")
        }
        let flags = try flags(args.dropFirst(), of: "validate", taking: ["--skill", "--profile"])
        return .init(jobPath: jobPath, skillPath: flags["--skill"], profile: flags["--profile"])
    }

    private static func parseShowPrompt(_ args: [String]) throws -> CaptionCommandAction.ShowPromptOptions {
        guard args.count >= 2, !args[0].hasPrefix("-"), !args[1].hasPrefix("-") else {
            throw StudioError.message("show-prompt requires JOB and SAMPLE_ID.\n\n\(usage)")
        }
        let flags = try flags(
            args.dropFirst(2), of: "show-prompt", taking: ["--skill", "--profile"], switches: ["--critic"]
        )
        return .init(
            jobPath: args[0], sampleID: args[1], critic: flags["--critic"] != nil,
            skillPath: flags["--skill"], profile: flags["--profile"]
        )
    }

    private static func parseRun(_ args: [String]) throws -> CaptionCommandAction.RunOptions {
        guard let jobPath = args.first, !jobPath.hasPrefix("-") else {
            throw StudioError.message("run requires a job.yaml path.\n\n\(usage)")
        }
        var options = CaptionCommandAction.RunOptions(jobPath: jobPath)
        var index = 1
        while index < args.count {
            try applyRunFlag(args[index], args: args, index: &index, options: &options)
            index += 1
        }
        try validateRunOptions(options)
        return options
    }

    private static func applyRunFlag(
        _ flag: String,
        args: [String],
        index: inout Int,
        options: inout CaptionCommandAction.RunOptions
    ) throws {
        if try applyRunSourceOrSelectionFlag(flag, args: args, index: &index, options: &options) {
            return
        }
        switch flag {
        case "--endpoint":
            options.endpoint = try nextValue(in: args, after: &index, flag: flag)
        case "--critic-endpoint":
            options.criticEndpoint = try nextValue(in: args, after: &index, flag: flag)
        case "--skill":
            options.skillPath = try nextValue(in: args, after: &index, flag: flag)
        case "--profile":
            options.profile = try nextValue(in: args, after: &index, flag: flag)
        case "--concurrency":
            let raw = try nextValue(in: args, after: &index, flag: flag)
            guard let count = Int(raw), count >= 1 else {
                throw StudioError.message("--concurrency must be a positive integer, got '\(raw)'.")
            }
            options.concurrency = count
        case "--revision":
            options.revision = try nextValue(in: args, after: &index, flag: flag)
        case "--caption-column":
            options.captionColumn = try nextValue(in: args, after: &index, flag: flag)
        case "--message":
            options.commitMessage = try nextValue(in: args, after: &index, flag: flag)
        default:
            throw StudioError.message("Unknown option '\(flag)' for run.")
        }
    }

    private static func applyRunSourceOrSelectionFlag(
        _ flag: String,
        args: [String],
        index: inout Int,
        options: inout CaptionCommandAction.RunOptions
    ) throws -> Bool {
        switch flag {
        case "--images":
            options.imagesPath = try nextValue(in: args, after: &index, flag: flag)
        case "--repo":
            options.repoID = try nextValue(in: args, after: &index, flag: flag)
        case "--out":
            options.outPath = try nextValue(in: args, after: &index, flag: flag)
        case "--to-repo":
            options.toRepoID = try nextValue(in: args, after: &index, flag: flag)
        case "--only":
            var collected: [String] = []
            while index + 1 < args.count, !args[index + 1].hasPrefix("-") {
                index += 1
                collected.append(args[index])
            }
            guard !collected.isEmpty else { throw StudioError.message("--only requires at least one sample ID.") }
            options.only.append(contentsOf: collected)
        case "--overwrite":
            options.overwrite = true
        case "--dry-run":
            options.dryRun = true
        case "--no-push":
            options.noPush = true
        default:
            return false
        }
        return true
    }

    private static func validateRunOptions(_ options: CaptionCommandAction.RunOptions) throws {
        let hasImages = options.imagesPath != nil
        let hasRepo = options.repoID != nil
        guard hasImages != hasRepo else {
            throw StudioError.message("Specify exactly one input source: --images DIR or --repo OWNER/NAME.")
        }
        guard !(options.outPath != nil && options.toRepoID != nil) else {
            throw StudioError.message("Choose either --out DIR or --to-repo OWNER/NAME, not both.")
        }
        if hasImages, options.outPath == nil, options.toRepoID == nil, !options.dryRun {
            throw StudioError.message("Local --images runs require --out DIR or --to-repo OWNER/NAME.")
        }
        if options.noPush, options.outPath != nil {
            throw StudioError.message("--no-push only applies to Hub destinations, not local --out directories.")
        }
    }

    private static func parseHF(_ args: [String]) throws -> CaptionCommandAction {
        guard let sub = args.first else { throw StudioError.message(usage) }
        if sub == "--help" || sub == "-h" { return .help }
        let rest = Array(args.dropFirst())
        if rest == ["--help"] || rest == ["-h"] { return .help }
        switch sub {
        case "pull":
            return try .hfPull(parseHFPull(rest))
        case "push-job":
            return try .hfPushJob(parseHFPushJob(rest))
        case "fetch-job":
            return try .hfFetchJob(parseHFFetchJob(rest))
        case "write-back":
            return try .hfWriteBack(parseHFWriteBack(rest))
        default:
            throw StudioError.message("Unknown hf subcommand '\(sub)'.\n\n\(usage)")
        }
    }

    private static func parseHFPull(_ args: [String]) throws -> CaptionCommandAction.HFPullOptions {
        let flags = try flags(
            args[...], of: "hf pull", taking: ["--repo", "--to", "--revision", "--caption-column"],
            switches: ["--overwrite"]
        )
        guard let repoID = flags["--repo"], let destination = flags["--to"] else {
            throw StudioError.message("hf pull requires --repo OWNER/NAME and --to DIR.")
        }
        return .init(
            repoID: repoID, destinationPath: destination, revision: flags["--revision"] ?? "main",
            captionColumn: flags["--caption-column"] ?? "caption", overwrite: flags["--overwrite"] != nil
        )
    }

    private static func parseHFPushJob(_ args: [String]) throws -> CaptionCommandAction.HFPushJobOptions {
        guard let jobPath = args.first, !jobPath.hasPrefix("-") else {
            throw StudioError.message("hf push-job requires JOB and --repo OWNER/NAME.")
        }
        let flags = try flags(args.dropFirst(), of: "hf push-job", taking: ["--repo", "--revision", "--message"])
        guard let repoID = flags["--repo"] else {
            throw StudioError.message("hf push-job requires --repo OWNER/NAME.")
        }
        return .init(
            jobPath: jobPath, repoID: repoID, revision: flags["--revision"] ?? "main",
            commitMessage: flags["--message"] ?? "Update concept-captioner/job.yaml"
        )
    }

    private static func parseHFFetchJob(_ args: [String]) throws -> CaptionCommandAction.HFFetchJobOptions {
        let flags = try flags(args[...], of: "hf fetch-job", taking: ["--repo", "--to", "--revision"])
        guard let repoID = flags["--repo"], let destination = flags["--to"] else {
            throw StudioError.message("hf fetch-job requires --repo OWNER/NAME and --to JOB.")
        }
        return .init(repoID: repoID, destinationPath: destination, revision: flags["--revision"] ?? "main")
    }

    private static func parseHFWriteBack(_ args: [String]) throws -> CaptionCommandAction.HFWriteBackOptions {
        let flags = try flags(
            args[...], of: "hf write-back",
            taking: ["--images", "--repo", "--revision", "--caption-column", "--message"], switches: ["--no-push"]
        )
        guard let imagesPath = flags["--images"], let repoID = flags["--repo"] else {
            throw StudioError.message("hf write-back requires --images DIR and --repo OWNER/NAME.")
        }
        return .init(
            imagesPath: imagesPath, repoID: repoID, revision: flags["--revision"] ?? "main",
            captionColumn: flags["--caption-column"] ?? "caption",
            commitMessage: flags["--message"] ?? "Add captions (concept-captioner)", noPush: flags["--no-push"] != nil
        )
    }

    /// The flags `command` was given, by name. A switch is there, with no text, when it was given.
    private static func flags(
        _ args: ArraySlice<String>, of command: String, taking values: Set<String>, switches: Set<String> = []
    ) throws -> [String: String] {
        let args = Array(args)
        var found: [String: String] = [:]
        var index = 0
        while index < args.count {
            let flag = args[index]
            if values.contains(flag) {
                found[flag] = try nextValue(in: args, after: &index, flag: flag)
            } else if switches.contains(flag) {
                found[flag] = ""
            } else {
                throw StudioError.message("Unknown option '\(flag)' for \(command).")
            }
            index += 1
        }
        return found
    }

    private static func nextValue(in args: [String], after index: inout Int, flag: String) throws -> String {
        guard index + 1 < args.count, !args[index + 1].isEmpty else {
            throw StudioError.message("Option '\(flag)' requires a value.")
        }
        index += 1
        return args[index]
    }
}
