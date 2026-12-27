@testable import ConceptStudio
import Foundation
import Testing

struct ProblemReportTests {
    private let report = ProblemReport(appVersion: "9.8", build: "202612010000", system: "15.7.1")

    /// The browser and the mail app decode these, so the text has to survive the round trip.
    @Test func bothRoutesCarryTheVersionsAndThePublicOneSaysSo() throws {
        let issue = try #require(URLComponents(url: report.issueURL, resolvingAgainstBaseURL: false))
        let issueBody = try #require(issue.queryItems?.first { $0.name == "body" }?.value)
        #expect(issueBody.hasPrefix("This page is public."))
        #expect(issueBody.hasSuffix("ConceptStudio 9.8 (202612010000), macOS 15.7.1"))

        let email = try #require(URLComponents(url: report.emailURL, resolvingAgainstBaseURL: false))
        let emailBody = try #require(email.queryItems?.first { $0.name == "body" }?.value)
        #expect(emailBody.hasSuffix("ConceptStudio 9.8 (202612010000), macOS 15.7.1"))
        #expect(!emailBody.contains("public"))
        #expect(!report.emailURL.absoluteString.contains("\n"))
    }
}
