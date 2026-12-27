import SwiftUI

/// Where the Help menu sends someone who is stuck. Nothing leaves the Mac until they send the issue
/// or the message themselves, and the text names only the versions the fix depends on.
struct ProblemReport: Equatable {
    var appVersion: String
    var build: String
    var system: String

    static var current: ProblemReport {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return ProblemReport(
            appVersion: StudioVersion.marketing,
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development",
            system: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        )
    }

    private var versions: String {
        "ConceptStudio \(appVersion) (\(build)), macOS \(system)"
    }

    private var questions: String {
        "What were you trying to do?\n\n\nWhat happened instead?\n\n\n"
    }

    /// Issues are public, so the form says so above the questions.
    var issueURL: URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "github.com"
        parts.path = "/RationallyPrime/concept-studio/issues/new"
        parts.queryItems = [URLQueryItem(
            name: "body",
            value: "This page is public. Leave out keys, private pictures and names.\n\n\(questions)\(versions)"
        )]
        return parts.url!
    }

    var emailURL: URL {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = "privacy@sokrates.is"
        parts.queryItems = [
            URLQueryItem(name: "subject", value: "ConceptStudio problem"),
            URLQueryItem(name: "body", value: questions + versions),
        ]
        return parts.url!
    }
}

struct ProblemReportCommands: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("Report a problem on GitHub…") { openURL(ProblemReport.current.issueURL) }
        Button("Report a problem by email…") { openURL(ProblemReport.current.emailURL) }
    }
}
