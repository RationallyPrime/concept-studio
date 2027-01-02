import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ComputeServiceTests {
    @Test func anActiveRentalInTheCurrentShapeIsRecoveredAndStillBills() throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let url = temporaryTestDirectory("compute-current").appendingPathComponent("compute.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = ComputeStore(preferences: prefs, url: url)
        try first.update { $0.training = saved("trainer", status: "RUNNING") }
        let reopened = ComputeStore(preferences: prefs, url: url)
        #expect(reopened.failure == nil)
        #expect(reopened.records.training?.pod.id == "trainer")
        #expect(reopened.records.training?.pod.mayBeBilling == true)
        #expect(reopened.records.active?.mayBill == true)
    }

    @Test func aLedgerThatCannotBeReadBlocksStartsAndIsLeftAsItWas() throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let url = temporaryTestDirectory("compute-corrupt").appendingPathComponent("compute.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let olderShape = Data(#"{"training":{"pod":{"id":"trainer"}}}"#.utf8)
        try olderShape.write(to: url)
        let store = ComputeStore(preferences: prefs, url: url)
        #expect(store.failure != nil)
        #expect(throws: (any Error).self) { try store.update { $0.training = saved("new", status: "RUNNING") } }
        #expect(try Data(contentsOf: url) == olderShape)
    }

    @Test func rentalsKeptInOlderPreferenceKeysBlockStartsAndStayInPlace() throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let url = temporaryTestDirectory("compute-old-keys").appendingPathComponent("compute.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let active = try JSONEncoder().encode(saved("trainer", status: "RUNNING"))
        prefs.set(active, forKey: GPUWorkspace.activePodKey)
        prefs.set(active, forKey: CockpitPodRental.storageKey)
        let store = ComputeStore(preferences: prefs, url: url)
        #expect(store.failure != nil)
        #expect(store.records.training == nil)
        #expect(throws: (any Error).self) { try store.update { $0.training = saved("new", status: "RUNNING") } }
        #expect(prefs.data(forKey: GPUWorkspace.activePodKey) == active)
        #expect(prefs.data(forKey: CockpitPodRental.storageKey) == active)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func anUnreadableOlderRecordKeepsTheOriginalAndBlocksStarts() async throws {
        let fixture = try fixture(corrupt: true)
        await fixture.compute.rental.rent(fixture.quote)
        #expect(fixture.compute.store.failure != nil)
        #expect(fixture.prefs.data(forKey: GPUWorkspace.activePodKey) == Data([0]))
        #expect(await fixture.wire.creates == 0)
    }

    @Test func keepingTheCurrentImageDoesNotStopOrCreate() async throws {
        let fixture = try await ready()
        await fixture.compute.rental.rent(fixture.quote)
        #expect(fixture.compute.swap?.message.contains("H3 Lab") == true)
        fixture.compute.keepCurrentPod()
        #expect(fixture.compute.swap == nil)
        #expect(await fixture.wire.events.isEmpty)
    }

    @Test func replacementWaitsForConfirmedReadbackAndHoldsTheSlot() async throws {
        let fixture = try await ready()
        await fixture.compute.rental.rent(fixture.quote)
        try #require(fixture.compute.swap != nil)
        await fixture.wire.holdReadback()
        let switching = Task { await fixture.compute.switchPod() }
        await fixture.wire.stopped.wait()
        #expect(fixture.compute.isStarting)
        #expect(fixture.compute.store.records.awaitingStop?.id == "trainer")
        await fixture.compute.gpu.rent()
        await fixture.compute.rental.rent(fixture.quote)
        #expect(await fixture.wire.creates == 0)
        await fixture.wire.release.open()
        await switching.value
        let events = await fixture.wire.events
        let readback = try #require(events.firstIndex(of: "EXITED trainer"))
        let create = try #require(events.firstIndex(of: "create H3"))
        #expect(readback < create && events.filter { $0 == "create H3" }.count == 1)
        #expect(fixture.compute.store.records.training?.pod.status == "EXITED")
        #expect(fixture.compute.rental.receipt?.id == "exact123")
        #expect(fixture.compute.store.records.awaitingStop == nil)
    }

    @Test func failedStopRemainsBlockedAcrossRelaunch() async throws {
        let fixture = try await ready()
        await fixture.wire.failStop()
        await fixture.compute.rental.rent(fixture.quote)
        await fixture.compute.switchPod()
        #expect(await fixture.wire.creates == 0)
        #expect(fixture.compute.store.records.awaitingStop?.id == "trainer")
        let reopened = ComputeStore(preferences: fixture.prefs, url: fixture.compute.store.url)
        let next = ComputeService(gpu: fixture.compute.gpu, rental: fixture.compute.rental, store: reopened)
        await next.rental.rent(fixture.quote)
        #expect(next.problem?.contains("not confirmed") == true)
        #expect(await fixture.wire.creates == 0)
    }

    @Test func changedQuoteAfterStopNeedsFreshApproval() async throws {
        let fixture = try await ready()
        await fixture.wire.changePriceOnStop()
        await fixture.compute.rental.rent(fixture.quote)
        await fixture.compute.switchPod()
        #expect(await fixture.wire.creates == 0)
        #expect(!fixture.compute.gpu.hasRunningPod)
        #expect(fixture.compute.store.records.training?.pod.id == "trainer")
        #expect(fixture.compute.problem?.contains("rate changed") == true)
    }

    @Test func missingLocalRecordRecoversBothRunningIDsAndBlocksRent() async throws {
        let fixture = try fixture()
        let first = saved("first", status: "RUNNING").pod
        let h3 = RentedPod(
            id: "exact123",
            status: "RUNNING",
            cost: 1.39,
            gpu: .init(count: 1),
            name: "ConceptStudioCockpit-recovered"
        )
        let owned = try fixture.compute.recover([first, h3], account: SavedPod.fingerprint("key"))
        #expect(owned.map(\.id) == ["first"])
        #expect(fixture.compute.rental.receipt?.id == h3.id)
        fixture.compute.gpu.strayPods = owned
        await fixture.compute.rental.rent(fixture.quote)
        #expect(await fixture.wire.creates == 0)
    }

    @Test func replacementRejectionKeepsSpendForTheNextQuotedStart() async throws {
        let fixture = try await ready()
        fixture.compute.gpu.saved?.accruedGPUCostUSD = 2
        fixture.compute.gpu.persist()
        await fixture.wire.rejectNextCreate()
        await fixture.compute.rental.rent(fixture.quote)
        await fixture.compute.switchPod()
        #expect(fixture.compute.rental.receipt == nil)
        let carried = try #require(fixture.compute.store.records.replacementSpendFloor)
        #expect(carried >= 2)
        await fixture.compute.rental.rent(fixture.quote)
        #expect(fixture.compute.rental.receipt?.protection?.minimumSpentUSD == carried)
    }

    @Test func changedResumeQuoteCanBeApprovedAndHigherAssignmentStopsExactID() async throws {
        let fixture = try fixture()
        await fixture.wire.parkTrainer()
        var record = saved("trainer", status: "EXITED")
        record.cloud = .secure
        fixture.compute.gpu.saved = record
        fixture.compute.gpu.pod = record.pod
        fixture.compute.gpu.persist()
        await fixture.compute.gpu.startStoppedComputer()
        #expect(await !fixture.wire.events.contains("start trainer"))
        #expect(fixture.compute.resumeRate(for: record) == 1.39)
        await fixture.wire.assignTrainingRate(2)
        await fixture.compute.gpu.startStoppedComputer()
        fixture.compute.gpu.monitorTask?.cancel()
        #expect(fixture.compute.gpu.saved?.approvedHourlyRate == 1.39)
        #expect(fixture.compute.gpu.pod?.status == "EXITED")
        #expect(await fixture.wire.events.contains("stop trainer"))
    }

    @Test func oldExitedRowAfterLostResumeCannotReleaseAnotherStart() async throws {
        let fixture = try fixture()
        await fixture.wire.parkTrainer()
        await fixture.wire.loseResumeReply()
        var record = saved("trainer", status: "EXITED")
        record.cloud = .secure
        record.hourlyRate = 1.39
        let gpu = fixture.compute.gpu
        gpu.saved = record
        gpu.pod = record.pod
        gpu.persist()
        await gpu.startStoppedComputer()
        gpu.monitorTask?.cancel()
        await gpu.monitorTask?.value
        await gpu.refresh()
        #expect(fixture.compute.store.records.training?.resumeUnconfirmed == true)
        #expect(gpu.hasRunningPod)
        await fixture.compute.rental.rent(fixture.quote)
        #expect(await fixture.wire.creates == 0)
        await gpu.stopEverything()
        #expect(await fixture.wire.events.contains("stop trainer"))
        #expect(gpu.pod?.status == "EXITED" && gpu.saved?.resumeUnconfirmed != true)
    }

    @Test func renamedRecoveredDiskStaysInTheBillingInventory() async throws {
        let fixture = try fixture()
        let old = saved("trainer", status: "EXITED")
        try fixture.compute.store.update { $0.disks = [old] }
        await fixture.wire.renameTrainer("my-workspace")
        let owned = try await fixture.compute.ownedPods(#require(fixture.compute.gpu.provider))
        #expect(owned.map(\.id) == ["trainer"])
        await fixture.compute.rental.rent(fixture.quote)
        #expect(await fixture.wire.creates == 0)
    }

    @Test func firstTrainingStartUsesTheSelectedModelsOwnNotice() async throws {
        let fixture = try fixture()
        let gpu = fixture.compute.gpu
        var presented: [ModelRow.License] = []
        var answers = [false, true, false, true].makeIterator() // Cancel, then continue for each model.
        fixture.compute.presentLicenceNotice = { presented.append($0); return answers.next() ?? false }

        for id in ["minimax-h3", "minimax-h3-image"] {
            let row = try #require(gpu.modelTable.row(id: id))
            gpu.chooseTrainingModel(row.modelRef)
            gpu.failure = nil
            await gpu.train(datasetRepo: "dataset")
            #expect(presented.last == row.license)
            #expect(gpu.failure == nil && fixture.compute.jobs.records.isEmpty)

            await gpu.train(datasetRepo: "dataset")
            #expect(gpu.failure != nil) // Only now did the run reach its missing-pod check.
            let count = presented.count
            await gpu.train(datasetRepo: "dataset")
            #expect(presented.count == count)
        }
        #expect(presented.count == 4)
        gpu.chooseTrainingModel(gpu.modelTable.defaultRow.modelRef)
        await gpu.train(datasetRepo: "dataset")
        #expect(presented.count == 4)
    }

    @Test func referenceBuildShowsVideoLicenceOnAnUnrelatedTrainingModelBeforeQueueOrUpload() async throws {
        let fixture = try fixture()
        let gpu = fixture.compute.gpu
        let h3 = try #require(gpu.modelTable.nativeRecipeRow(.minimaxH3))
        gpu.chooseTrainingModel(gpu.modelTable.defaultRow.modelRef)
        let folder = temporaryTestDirectory("reference-notice")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appendingPathComponent("reference.png")
        try Data([0]).write(to: input)
        let request = ReferenceAssetBuildRequest(
            slug: "wardrobe", name: "Wardrobe", trigger: nil, config: ConceptReferenceConfig(role: .outfit),
            visualInputs: [.init(sampleID: "picture", fileURL: input, kind: .image)], audioInput: nil
        )
        var presented: [ModelRow.License] = []
        fixture.compute.presentLicenceNotice = { presented.append($0); return false }
        await #expect(throws: CancellationError.self) {
            _ = try await gpu.buildReferenceAsset(request, in: folder) { _ in }
        }
        #expect(presented == [h3.license] && fixture.compute.jobs.records.isEmpty)
    }

    @Test func cancellingLTXTermsCannotSwapOrRentAPod() async throws {
        let fixture = try await ready()
        let row = try #require(fixture.compute.gpu.modelTable.row(id: "ltx-2.5"))
        var requested = fixture.quote
        requested.profile = .h3AndLTX
        var presented: [ModelRow.License] = []
        fixture.compute.presentLicenceNotice = { presented.append($0); return false }
        await fixture.compute.renderStart(requested, resume: false, confirmSwapOnly: true)
        #expect(presented == [row.license])
        #expect(fixture.compute.swap == nil && fixture.compute.rental.receipt == nil)
        #expect(await fixture.wire.events.isEmpty)
        #expect(row.huggingFaceURL?.absoluteString == "https://huggingface.co/Lightricks/LTX-2.5")
    }

    @Test func renderRentalNeedsItsOwnNoticeBeforeOfferingEvenAQueuedSwap() async throws {
        let fixture = try await ready()
        let gpu = fixture.compute.gpu
        let row = try #require(gpu.modelTable.nativeRecipeRow(.minimaxH3))
        var answers = [true, false, true].makeIterator() // Continue training; cancel, then continue rendering.
        var presented: [ModelRow.License] = []
        fixture.compute.presentLicenceNotice = { presented.append($0); return answers.next() ?? false }
        gpu.chooseTrainingModel(row.modelRef)
        await gpu.rent()
        await fixture.compute.renderStart(fixture.quote, resume: false, confirmSwapOnly: true)
        #expect(fixture.compute.swap == nil && presented == [row.license, row.license])
        #expect(await fixture.wire.events.isEmpty)
        await fixture.compute.rental.rent(fixture.quote)
        try #require(fixture.compute.swap != nil)
        fixture.compute.keepCurrentPod()
        await fixture.compute.rental.rent(fixture.quote)
        #expect(presented.count == 3 && fixture.compute.swap != nil)
        #expect(await fixture.wire.events.isEmpty)
    }

    private func saved(_ id: String, status: String) -> SavedPod {
        SavedPod(
            pod: RentedPod(id: id, status: status, cost: 1, gpu: .init(count: 1), name: "ConceptStudio-" + id),
            started: Date(),
            hourlyRate: 1,
            budget: 10,
            trainer: "aitoolkit",
            runID: "",
            runpodKey: SavedPod.fingerprint("key")
        )
    }

    private struct Fixture {
        let compute: ComputeService
        let prefs: UserDefaults
        let wire: ComputeSwapWire
        let quote: CockpitRentalApproval
    }

    private func fixture(corrupt: Bool = false) throws -> Fixture {
        let (prefs, _) = try temporaryPreferences()
        if corrupt { prefs.set(Data([0]), forKey: GPUWorkspace.activePodKey) }
        let store = ComputeStore(
            preferences: prefs,
            url: temporaryTestDirectory().appendingPathComponent("compute.json")
        )
        let wire = ComputeSwapWire()
        let gpu = makeWorkspace(wire, prefs)
        gpu.provider = RunPodProvider(key: "key", transport: wire)
        let rental = CockpitPodRental(
            preferences: prefs,
            credentials: { "key" },
            transport: wire,
            queuedWork: { _ in false },
            isReady: { _ in false }
        )
        let compute = ComputeService(gpu: gpu, rental: rental, store: store)
        let offer = GPUOffer(
            gpuID: CockpitPodInventory.compactGPU,
            name: "H3 GPU",
            memory: 32,
            price: 1.39,
            maxCount: 1
        )
        return Fixture(compute: compute, prefs: prefs, wire: wire, quote: rental.quote(offer))
    }

    private func ready() async throws -> Fixture {
        let fixture = try fixture()
        let record = saved("trainer", status: "RUNNING")
        fixture.compute.gpu.saved = record
        fixture.compute.gpu.pod = record.pod
        fixture.compute.gpu.agent = DemoPodAgent(count: 1)
        fixture.compute.gpu.persist()
        return fixture
    }
}

private actor ComputeSwapWire: HTTPTransport {
    let stopped = AsyncGate()
    let release = AsyncGate()
    private let h3 = CockpitRentalWire()
    private var exited = false
    private var shouldHoldReadback = false
    private var rejectsStop = false
    private var changesPrice = false
    private var losesResume = false
    func loseResumeReply() {
        losesResume = true
    }

    private var rejectsCreate = false
    private var assignedRate = 1.0
    private var trainerName = "ConceptStudio-trainer"
    func rejectNextCreate() {
        rejectsCreate = true
    }

    func parkTrainer() {
        exited = true
    }

    func assignTrainingRate(_ rate: Double) {
        assignedRate = rate
    }

    func renameTrainer(_ name: String) {
        trainerName = name
    }

    private(set) var events = [String]()
    var creates: Int {
        events.count(where: { $0 == "create H3" })
    }

    func holdReadback() {
        shouldHoldReadback = true
    }

    func failStop() {
        rejectsStop = true
    }

    func changePriceOnStop() {
        changesPrice = true
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url?.path ?? ""
        if path == "/v2/pods/trainer/action" {
            if let body = request.httpBody,
               try JSONValue(parsing: body).objectValue?["action"]?.stringValue == "start" {
                events.append("start trainer")
                if losesResume { throw URLError(.networkConnectionLost) }
                exited = false
                return json(training)
            }
            events.append("stop trainer")
            if rejectsStop { return HTTPResponse(status: 503) }
            exited = true
            if changesPrice { await h3.updatePrice(2) }
            return json(training)
        }
        if path == "/v2/pods/trainer" {
            if exited {
                if shouldHoldReadback {
                    await stopped.open()
                    await release.wait()
                }
                events.append("EXITED trainer")
            }
            return json(training)
        }
        if path == "/v2/pods", request.httpMethod == "GET" {
            return json("{\"pods\":[\(training)],\"pagination\":{\"hasNextPage\":false}}")
        }
        if path == "/v2/pods", request.httpMethod == "POST" {
            events.append("create H3")
            if rejectsCreate {
                rejectsCreate = false
                return HTTPResponse(status: 409)
            }
        }
        if request.url?.host?.hasSuffix("proxy.runpod.net") == true { return HTTPResponse(status: 503) }
        if path.contains("/billing") { return json("{\"records\":[]}") }
        return try await h3.send(request)
    }

    private var training: String {
        "{\"id\":\"trainer\",\"name\":\"\(trainerName)\",\"status\":\"\(exited ? "EXITED" : "RUNNING")\","
            + "\"cloud\":\"SECURE\",\"gpu\":{\"count\":1,\"id\":\"\(CockpitPodInventory.compactGPU)\"},"
            + "\"cost\":\(assignedRate)}"
    }

    private func json(_ text: String) -> HTTPResponse {
        HTTPResponse(status: 200, body: Data(text.utf8))
    }
}
