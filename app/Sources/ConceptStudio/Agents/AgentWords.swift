import Foundation

/// What Studio tells an AI app in words written for the person. Where the film and the user's files are on this Mac
/// stays on this Mac.
enum AgentWords {
    static func withoutPaths(_ text: String, film: URL?) -> String {
        // The film's folder first, because its name can have spaces in it. Any other path keeps only its last part.
        [film?.resolvingSymlinksInPath().path, film?.path].compactMap(\.self)
            .reduce(text) { $0.replacingOccurrences(of: $1, with: "the film’s folder") }
            .replacingOccurrences(of: #"(?<![\w/:.])/(?:[^/\s"']+/)+"#, with: "", options: .regularExpression)
    }
}
