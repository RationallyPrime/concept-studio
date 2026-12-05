@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ProductionAdapterDeliveryTests {
    @Test func monitorIsInProgressUntilDeliveryAndTwoProductionsShareTheSameRun() throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let adapter = try StudioProject.create(at: folder.appendingPathComponent("Nora training"))
        let library = AdapterLibrary(fileURL: folder.appendingPathComponent("adapters.json"))
        let entry = try library.register(adapter.directory)
        try library.saveStep(.monitor, for: entry.id)
        #expect(library.isInProgress(entry))
        let runID = "original-run"
        var result = TrainingResult(
            runID: runID,
            outputRepo: "private/nora",
            destination: .hub,
            volumeID: "offline-volume",
            state: .pending
        )
        try ProjectTrainingRecord(results: [result]).save(to: adapter.directory)
        #expect(library.isInProgress(entry))
        result.state = .pushed(repo: "private/nora")
        try ProjectTrainingRecord(results: [result]).save(to: adapter.directory)
        #expect(!library.isInProgress(entry))

        for name in ["City Lights", "Morning"] {
            var production = try ProductionProject.create(at: folder.appendingPathComponent(name))
            var person = production.newAsset(name: "Nora", role: .character)
            person.adapterID = entry.id
            try production.storeAsset(person)
            let reopened = try ProductionProject.open(at: production.directory)
            let id = try #require(reopened.assets.first?.adapterID)
            #expect(try library.trainingRecord(for: id).latestAdapterResult == result)
            #expect(library.entries.first { $0.id == id }?.lastStep == .monitor)
        }
    }
}
