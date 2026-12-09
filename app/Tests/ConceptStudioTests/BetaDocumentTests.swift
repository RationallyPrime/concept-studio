@testable import ConceptStudio
import Foundation
import Testing

struct BetaDocumentTests {
    /// A source symlink can work in a development checkout and break when the app is moved.
    @Test func theDistributedBundleContainsTheRepositoryTexts() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for document in [BetaDocument.terms, .privacy, .license] {
            let bundled = document.url
            let kind = try bundled.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            #expect(kind.isSymbolicLink != true && kind.isRegularFile == true)
            let original = try Data(contentsOf: repository.appending(path: document.rawValue))
            #expect(try Data(contentsOf: bundled) == original)
        }
    }
}
