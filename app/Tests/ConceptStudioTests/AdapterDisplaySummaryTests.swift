import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("adapter display summary")
struct AdapterDisplaySummaryTests {
    @Test func countsEverySampleAndOnlyHumanFinalRecords() async throws {
        let directory = temporaryTestDirectory("adapter-summary")
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = try StudioProject.create(at: directory)
        project.job.concepts = try [Concept(trigger: "NORA7")]
        try project.save()
        for name in ["a.png", "b.png", "c.png"] {
            try MediaEditor.png(MediaFixtures.image()).write(to: project.imagesDirectory.appendingPathComponent(name))
        }
        let sink = try SidecarSink(directory: project.imagesDirectory)
        for (id, source) in [("a.png", "human"), ("b.png", "model")] {
            try await sink.write(id, caption: "NORA7.", record: ResponseRecord(
                sampleID: id, status: .written, source: source, skill: "custom", profile: "plain",
                captioner: ModelNames(requested: source), critic: nil, caption: Caption(caption: "NORA7.")
            ))
        }

        let summary = try await AdapterDisplaySummary(directory: directory)

        #expect(summary.trigger == "NORA7")
        #expect(summary.count == 3)
        #expect(summary.finalCount == 1)
        #expect(summary.thumbnail?.lastPathComponent == "a.png")
        #expect(!summary.hasClips)
        #expect(!LocalFile.isPlaceholder(project.jobURL))
    }
}
