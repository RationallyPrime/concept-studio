import ConceptCore
@testable import ConceptStudio
import Foundation
import Observation
import Testing

@MainActor
struct CockpitPodRentalTests {
    @Test func newRentalOverridesTheTemplateVolumeAndKeepsItsGuardWithoutAStoredDisk() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        await rental.refreshOffers()
        let inventory = try #require(rental.inventory)
        #expect(inventory.offers.map(\.gpuID) == [CockpitPodInventory.compactGPU, CockpitRentalWire.proGPU])
        #expect(inventory.template.mounts?.persistent?.size == 20)
        let quote = try #require(inventory.offers.first)
        await rental.rent(rental.quote(quote))
        let create = try #require(await wire.requests.first { $0.httpMethod == "POST" })
        let encoded = try #require(create.httpBody)
        let json = try JSONValue(parsing: encoded)
        let body = try #require(json.objectValue)
        let name = try #require(body["name"]?.stringValue)
        #expect(!PodNaming.isFromThisApp(name))
        #expect(body["templateId"]?.stringValue == CockpitPodInventory.templateID)
        #expect(body["cloud"]?.stringValue == "SECURE")
        #expect(body["gpu"]?.objectValue?["id"]?.stringValue == CockpitPodInventory.compactGPU)
        #expect(body["gpu"]?.objectValue?["count"]?.intValue == 1)
        #expect(body["gpu"]?.objectValue?["minCudaVersion"]?.stringValue == "13.0")
        // The template supplies the environment; the boot wrapper restores HF_TOKEN from the fallback name.
        #expect(body["env"] == nil)
        let command = try #require(body["cmd"]?.arrayValue?.first?.stringValue)
        #expect(command.hasPrefix(#"export HF_TOKEN="${HF_TOKEN:-${CONCEPTSTUDIO_HF_TOKEN:-}}""#))
        #expect(body["mounts"] == .object([:]))
        #expect(rental.receipt?.temporaryOutputs == true)
        #expect(command.contains(#""temporary_outputs": true"#))
        #expect(command.contains(#""kit_output": true"#))
        #expect(body["ports"] == .array([.string("8188/http"), .string("8801/http")]))
        #expect(rental.mayBeBilling)
        #expect(rental.readyURL?.absoluteString == "https://exact123-8188.proxy.runpod.net")

        #expect(await rental.stop())
        #expect(rental.receipt?.stopped == true)
        #expect(rental.readyURL == nil)
        #expect(rental.pod?.status == "EXITED")
        #expect(!rental.mayBeBilling)
        #expect(rental.waitsForPod(at: "https://exact123-8188.proxy.runpod.net"))
        #expect(!rental.waitsForPod(at: "https://different.invalid"))
        #expect(Self.model(preferences, wire: wire).receipt?.id == "exact123")
        #expect(await !(wire.requests).contains { $0.httpMethod == "DELETE" })

        await rental.resume(rental.quote(quote))
        #expect(rental.mayBeBilling)
        #expect(rental.receipt?.id == "exact123")
        #expect(rental.readyURL != nil)
        #expect(!rental.waitsForPod(at: "https://exact123-8188.proxy.runpod.net"))
        #expect(await (wire.requests).filter { $0.url?.path == "/v2/pods" && $0.httpMethod == "POST" }.count == 1)

        #expect(await rental.stop())
        await rental.remove()
        #expect(rental.receipt == nil)
        #expect(rental.removedEndpoint?.host() == "exact123-8188.proxy.runpod.net")
        #expect(Self.model(preferences, wire: wire).receipt == nil)
        let requests = await wire.requests
        #expect(requests.filter { $0.url?.path == "/v2/pods/exact123" && $0.httpMethod == "DELETE" }.count == 1)
    }

    @Test func missingLTXSecretRefusesTheOfferBeforeRecordingOrRequestingAPod() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        rental.includeLTX = true
        await rental.rent(rental.quote(offer))
        #expect(rental.problem?.contains("Hugging Face read secret") == true)
        #expect(!rental.mayBeBilling)
        #expect(rental.receipt == nil)
        #expect(Self.model(preferences, wire: wire).receipt == nil)
        #expect(await !(wire.requests).contains { $0.httpMethod == "POST" })
    }

    @Test func aHigherQuoteRequiresNewApprovalBeforeCreation() async throws {
        let wire = CockpitRentalWire()
        let rental = Self.model(Self.preferences(), wire: wire)
        await rental.refreshOffers()
        let approved = try #require(rental.inventory?.offers.first)
        await wire.updatePrice(1.85)
        await rental.rent(rental.quote(approved))
        #expect(rental.inventory?.offers.first?.price == 1.85)
        #expect(rental.problem?.contains("hourly rate changed") == true)
        #expect(rental.receipt == nil)
        #expect(await !(wire.requests).contains { $0.httpMethod == "POST" })
    }

    @Test func failedComputeWriteStillStopsTheIdentifiedPodAndBlocksTheNextStart() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComputeStore(preferences: preferences, url: directory.appending(path: "compute.json"))
        let compute = ComputeService(gpu: makeWorkspace(wire, preferences), rental: rental, store: store)
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        try rental.save(.init(
            name: "ConceptStudioCockpit-test", account: SavedPod.fingerprint("configured-key"),
            gpuID: offer.gpuID, approvedRate: offer.price, id: "exact123"
        ))
        // A directory at the file path makes the stop-intent write fail even for a privileged test runner.
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)

        #expect(await rental.stop())
        #expect(store.failure != nil)
        #expect(rental.pod?.status == "EXITED")
        let actions = await wire.requests.filter { $0.httpMethod == "POST" }
        #expect(actions.map { $0.url?.path } == ["/v2/pods/exact123/action"])
        let count = await wire.requests.count
        await rental.resume(rental.quote(offer))
        #expect(compute.problem == store.failure)
        #expect(await wire.requests.count == count)
    }

    @Test func anUnacknowledgedCreateRecoversTheOriginalPodAcrossRelaunch() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        await rental.refreshOffers()
        let quoted = try #require(rental.inventory?.offers.first)
        await wire.loseCreateResponse()
        await rental.rent(rental.quote(quoted))
        #expect(rental.receipt?.id == nil)
        #expect(rental.mayBeBilling)

        let reopened = Self.model(preferences, wire: wire)
        await reopened.rent(reopened.quote(quoted))
        #expect(reopened.receipt?.name == rental.receipt?.name)
        await wire.setPodPages([CockpitRentalWire.emptyPage])
        await reopened.refresh()
        #expect(reopened.problem != nil)
        await reopened.refresh()
        #expect(reopened.problem == nil)
        #expect(reopened.receipt?.id == "exact123")
        #expect(reopened.readyURL != nil)
        #expect(await (wire.requests).filter { $0.url?.path == "/v2/pods" && $0.httpMethod == "POST" }.count == 1)

        let replacedKey = Self.model(preferences, wire: wire, key: "other-account")
        #expect(await !(replacedKey.stop()))
        #expect(replacedKey.problem?.contains("different RunPod key") == true)
        #expect(await !(wire.requests).contains { $0.url?.path.hasSuffix("/action") == true })
    }

    @Test(arguments: [true, false])
    func confirmedStopWaitsForStatusAndReportsProviderFailure(acceptsStop: Bool) async throws {
        let wire = CockpitRentalWire()
        let rental = Self.model(Self.preferences(), wire: wire)
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        await wire.setStopStatus(acceptsStop ? 200 : 503)
        await wire.holdNextStatusRead()
        let refreshing = Task { await rental.refresh() }
        await wire.waitForHeldStatusRead()
        #expect(rental.canRequestStop)

        let entered = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = rental.canRequestStop
        } onChange: {
            entered.continuation.yield(())
        }
        let stopping = Task {
            let success = await rental.stop()
            entered.continuation.yield(())
            return success
        }
        var notifications = entered.stream.makeAsyncIterator()
        await notifications.next()
        #expect(!rental.canRequestStop)
        #expect(rental.waitsForPod(at: "https://exact123-8188.proxy.runpod.net"))
        await wire.releaseStatusRead()
        await refreshing.value
        #expect(await stopping.value == acceptsStop)
        entered.continuation.finish()

        #expect(rental.mayBeBilling == !acceptsStop)
        let requests = await wire.requests
        #expect(requests.filter { $0.url?.path == "/v2/pods/exact123/action" }.count == 1)
        if acceptsStop {
            #expect(rental.pod?.status == "EXITED")
        } else {
            let error = try #require(rental.problem)
            #expect(error.contains("did not confirm the stop"))
            await rental.refresh()
            #expect(rental.problem == error)
        }
    }

    @Test func recoveringAbsentRentalRequiresCompleteLookupAndClearsThePersistedBlock() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = try await Self.unconfirmedRental(preferences, wire: wire)
        let name = try #require(rental.receipt?.name)
        await wire.setPodPages([CockpitRentalWire.emptyPage])
        await rental.refresh()
        #expect(rental.receipt?.name == name)

        await wire.setPodPages([
            #"{"pods":[{"name":"another-pod"}],"pagination":{"hasNextPage":true,"nextCursor":"p2"}}"#,
            CockpitRentalWire.emptyPage,
        ])
        await rental.recoverUnconfirmedRental()
        #expect(rental.receipt == nil)
        #expect(rental.recoveryNotice?.contains(name) == true)
        #expect(!rental.mayBeBilling)
        #expect(Self.model(preferences, wire: wire).receipt == nil)
        let listRequests = await wire.requests.filter { $0.httpMethod == "GET" && $0.url?.path == "/v2/pods" }
        #expect(listRequests.count == 3)
        #expect(listRequests.last?.url?.query()?.contains("cursor=p2") == true)
        #expect(listRequests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer configured-key" })
    }

    @Test func recoveryKeepsTheRentalAfterProviderFailureIncompleteLookupOrAccountChange() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = try await Self.unconfirmedRental(preferences, wire: wire)
        let name = try #require(rental.receipt?.name)
        let otherKey = Self.model(preferences, wire: wire, key: "other-account")
        let requestCount = await wire.requests.count
        await otherKey.recoverUnconfirmedRental()
        #expect(await wire.requests.count == requestCount)
        #expect(otherKey.problem?.contains("different RunPod key") == true)

        await wire.setPodListStatus(503)
        await rental.recoverUnconfirmedRental()
        #expect(rental.problem != nil)
        #expect(rental.receipt?.name == name)

        await wire.setPodListStatus(200)
        await wire.setPodListError(.notConnectedToInternet)
        await rental.recoverUnconfirmedRental()
        #expect(rental.problem != nil)
        #expect(rental.receipt?.name == name)

        await wire.setPodListError(nil)
        await wire.setPodPages([#"{"pods":[],"pagination":{"hasNextPage":true}}"#])
        await rental.recoverUnconfirmedRental()
        #expect(rental.problem?.contains("complete pod list") == true)
        #expect(rental.recoveryNotice == nil)
        #expect(Self.model(preferences, wire: wire).receipt?.name == name)
    }

    @Test func recoveryAdoptsAnExactNameFoundOnTheNextPage() async throws {
        let wire = CockpitRentalWire()
        let rental = try await Self.unconfirmedRental(Self.preferences(), wire: wire)
        await wire.setPodPages([
            #"{"pods":[],"pagination":{"hasNextPage":true,"nextCursor":"p2"}}"#,
            wire.matchingPodPage(),
        ])
        await rental.recoverUnconfirmedRental()
        #expect(rental.receipt?.id == "exact123")
        #expect(rental.recoveryNotice == nil)
        #expect(rental.mayBeBilling)
    }

    @Test func explicitStopClearsAnUnconfirmedRentalWithNoMatchingPod() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = try await Self.unconfirmedRental(preferences, wire: wire)
        await wire.setPodPages([CockpitRentalWire.emptyPage])
        #expect(await rental.stop())
        #expect(!rental.mayBeBilling)
        #expect(Self.model(preferences, wire: wire).receipt == nil)
        #expect(await !wire.requests.contains { $0.url?.path.hasSuffix("/action") == true })
    }

    private static func unconfirmedRental(_ preferences: UserDefaults, wire: CockpitRentalWire) async throws
        -> CockpitPodRental {
        let rental = model(preferences, wire: wire)
        await rental.refreshOffers()
        await wire.loseCreateResponse()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        #expect(rental.receipt?.id == nil && rental.mayBeBilling)
        return rental
    }

    @Test func assigningAQuotedGPUAtAHigherRateStopsBeforeCockpitCanAttach() async throws {
        let wire = CockpitRentalWire()
        await wire.updateActualRate(1.95)
        let rental = Self.model(Self.preferences(), wire: wire)
        await rental.refreshOffers()
        let approved = try #require(rental.inventory?.offers.first)
        await rental.rent(rental.quote(approved))
        #expect(rental.readyURL == nil)
        #expect(rental.receipt?.stopped == true)
        #expect(rental.problem?.contains("higher rate than approved") == true)
    }

    @Test func aReady5090ConnectsTheProjectAndPreservesChangesToItsMatchingMemoryProfile() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CockpitRentalReadyProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let project = temporaryTestDirectory("cockpit-rental-profile")
        defer { try? FileManager.default.removeItem(at: project) }
        let run = H3CockpitRun(
            project: project, preferences: preferences, session: session, graphURL: project.appending(path: "absent")
        )
        run.server = "https://previous.invalid"
        let memory = try #require(run.field("50.profile"))
        run.setValue(.string("96 GB · RTX PRO 6000"), for: memory)
        await rental.connect(run)
        #expect(rental.readyURL?.absoluteString == run.connectedServer)
        #expect(run.value(for: memory)?.stringValue == "32 GB · RTX 5090")
        #expect(rental.receipt?.connectOnReady == false)

        let chunks = try #require(run.field("50.profile.attention_head_chunks"))
        run.setValue(.int(8), for: chunks)
        let reopened = H3CockpitRun(
            project: project, preferences: preferences, session: session, graphURL: project.appending(path: "absent")
        )
        await rental.connect(reopened)
        #expect(reopened.value(for: memory)?.stringValue == "32 GB · RTX 5090")
        #expect(reopened.value(for: chunks)?.intValue == 8)
    }

    static func model(
        _ preferences: UserDefaults, wire: CockpitRentalWire, key: String = "configured-key",
        acceptsRefPackProbe: Bool? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        isReady: @escaping @Sendable (URL) async -> Bool = { $0.host() == "exact123-8188.proxy.runpod.net" }
    ) -> CockpitPodRental {
        CockpitPodRental(
            preferences: preferences, credentials: { key }, transport: wire, clock: clock,
            guardStatus: { _, policy in
                CockpitPodGuardStatus(
                    podID: "exact123",
                    startsAtMilliseconds: policy.startsAtMilliseconds,
                    observedAtMilliseconds: Int64(clock().timeIntervalSince1970 * 1000),
                    state: "armed",
                    reason: nil,
                    spentUSD: policy.minimumSpentUSD,
                    spendingLimitUSD: policy.spendingLimitUSD,
                    hourlyRateUSD: policy.hourlyRateUSD,
                    idleMinutes: policy.idleMinutes,
                    acceptsRefPackProbe: acceptsRefPackProbe
                )
            },
            queuedWork: { _ in false },
            isReady: isReady
        )
    }

    static func preferences() -> UserDefaults {
        UserDefaults(suiteName: "CockpitPodRentalTests.\(UUID().uuidString)")!
    }
}

private final class CockpitRentalReadyProtocol: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, url.host() == "exact123-8188.proxy.runpod.net" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = url.path() == "/object_info" ? #"{"MMH3GenerateTakes":{"input":{}}}"# : "[]"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

actor CockpitRentalWire: HTTPTransport {
    private var stagedPacks = Set<String>()
    static let proGPU = "NVIDIA RTX PRO 6000 Blackwell Server Edition"
    static let emptyPage = #"{"pods":[],"pagination":{"hasNextPage":false}}"#
    private(set) var requests: [URLRequest] = []
    private var name: String?
    private var status = "RUNNING"
    var startedAt: String?
    func reportStart(_ date: Date) {
        startedAt = date.ISO8601Format()
    }

    private var lostCreateResponse = false
    private var removed = false
    private var price = 1.39
    private var actualRate = 1.39
    private var podPages: [String] = []
    private var podsStatus = 200
    private var podListError: URLError.Code?
    private var stopStatus = 200
    private var startRefusal: String?
    private var lostStartResponse = false
    private var holdStatus = false
    private var statusStarted: CheckedContinuation<Void, Never>?
    private var statusRelease: CheckedContinuation<Void, Never>?

    private var takeInputChunk: (@Sendable () async -> Void)?

    func onTakeInputChunk(_ handler: @escaping @Sendable () async -> Void) {
        takeInputChunk = handler
    }

    func loseCreateResponse() {
        lostCreateResponse = true
    }

    func updatePrice(_ updated: Double) {
        price = updated
    }

    func updateActualRate(_ updated: Double) {
        actualRate = updated
    }

    func setPodPages(_ pages: [String]) {
        podPages = pages
    }

    func setPodListStatus(_ updated: Int) {
        podsStatus = updated
    }

    func setPodListError(_ error: URLError.Code?) {
        podListError = error
    }

    func matchingPodPage() -> String {
        """
        {"pods":[{"name":"unrelated-cpu"},\(pod)],"pagination":{"hasNextPage":false}}
        """
    }

    /// RunPod's answer when a stopped pod's host machine has no GPU free.
    func refuseStartsForFullHost() {
        startRefusal = #"{"error":"There are not enough free GPUs on the host machine to start this pod."}"#
    }

    /// The start reply never arrives, and the pod still reads back as its old stopped row.
    func loseStartResponse() {
        lostStartResponse = true
    }

    func removeOutsideTheApp() {
        removed = true
    }

    func setStopStatus(_ updated: Int) {
        stopStatus = updated
    }

    func holdNextStatusRead() {
        holdStatus = true
    }

    func waitForHeldStatusRead() async {
        if statusRelease == nil { await withCheckedContinuation { statusStarted = $0 } }
    }

    func releaseStatusRead() {
        statusRelease?.resume()
        statusRelease = nil
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        let path = request.url?.path
        switch (request.httpMethod, path) {
        case ("PUT", "/take-input"):
            await takeInputChunk?()
            return try stagedModel(request)
        case ("GET", "/v2/templates/\(CockpitPodInventory.templateID)"):
            return json("""
            {"name":"H3 Lab (boot-v2)","disk":500,"ports":["8188/http"],
             "env":{"HF_TOKEN":"{{ RUNPOD_SECRET_hf_token }}","H3_PROFILE":"render"},
             "entrypoint":["/bin/bash","-lc"],
             "cmd":["curl -fsSL https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh -o /tmp/boot.sh && exec bash /tmp/boot.sh"],
             "mounts":{"persistent":{"size":20,"path":"/outputs"}}}
            """)
        case ("GET", "/v2/catalog/gpus"):
            let offers = [
                gpu(CockpitPodInventory.compactGPU, memory: 32, rate: price),
                gpu(Self.proGPU, memory: 96, rate: 2.69),
                gpu("NVIDIA H100 80GB HBM3", memory: 80, rate: 2.25),
                gpu("NVIDIA RTX PRO 6000 Blackwell Workstation Edition", memory: 96, rate: 2.29, stock: "NONE"),
            ]
            return json("{\"gpus\":[\(offers.joined(separator: ","))]}")
        case ("POST", "/v2/pods"):
            let body = try JSONValue(parsing: #require(request.httpBody)).objectValue
            name = body?["name"]?.stringValue
            if lostCreateResponse { throw URLError(.networkConnectionLost) }
            return json(pod, status: 201)
        case ("GET", "/v2/pods"):
            if let podListError { throw URLError(podListError) }
            if podsStatus != 200 { return json("{}", status: podsStatus) }
            if !podPages.isEmpty { return json(podPages.removeFirst()) }
            return json(matchingPodPage())
        case ("GET", "/v2/pods/exact123"):
            if holdStatus {
                holdStatus = false
                await withCheckedContinuation {
                    statusRelease = $0
                    statusStarted?.resume()
                    statusStarted = nil
                }
            }
            return removed ? HTTPResponse(status: 404) : json(pod)
        case ("PATCH", "/v2/pods/exact123"):
            let data = try #require(request.httpBody)
            var document = try #require(JSONValue(parsing: data).objectValue)
            document["id"] = .string("exact123")
            document["status"] = .string(status)
            return json(JSONValue.object(document).pythonDumps())
        case ("DELETE", "/v2/pods/exact123"):
            removed = true
            return HTTPResponse(status: 204)
        case ("POST", "/v2/pods/exact123/action"):
            let body = try JSONValue(parsing: #require(request.httpBody)).objectValue
            return try action(body)
        default:
            Issue.record("Unexpected \(request.httpMethod ?? "") \(path ?? "")")
            return HTTPResponse(status: 500)
        }
    }

    private func stagedModel(_ request: URLRequest) throws -> HTTPResponse {
        let digest = try #require(request.value(forHTTPHeaderField: "X-Input-Digest"))
        let offset = try #require(request.value(forHTTPHeaderField: "X-Input-Offset").flatMap(Int.init))
        let total = try #require(request.value(forHTTPHeaderField: "X-Input-Bytes").flatMap(Int.init))
        let end = try offset + #require(request.httpBody).count
        if request.value(forHTTPHeaderField: "X-Input-Role") == "refpack" {
            if end == total { stagedPacks.insert(digest) }
            if stagedPacks.contains(digest) {
                let name = "conceptstudio/" + digest + ".references.safetensors"
                return json(#"{"received":\#(total),"digest":"\#(digest)","name":"\#(name)"}"#)
            }
        }
        if end < total { return json(#"{"received":\#(end)}"#) }
        let ext = request.value(forHTTPHeaderField: "X-Input-Format") ?? "safetensors"
        return json(#"{"received":\#(end),"digest":"\#(digest)","name":"conceptstudio/\#(digest).\#(ext)"}"#)
    }

    private func action(_ body: JSONObject?) throws -> HTTPResponse {
        if stopStatus != 200, body?["action"]?.stringValue == "stop" { return json("{}", status: stopStatus) }
        if let startRefusal, body?["action"]?.stringValue == "start" { return json(startRefusal, status: 400) }
        if lostStartResponse, body?["action"]?.stringValue == "start" { throw URLError(.networkConnectionLost) }
        if status == "EXITED", body?["action"]?.stringValue == "stop" {
            return json(#"{"error":"action \"stop\" is not valid for status \"EXITED\""}"#, status: 409)
        }
        status = body?["action"]?.stringValue == "stop" ? "EXITED" : "RUNNING"
        return json(pod)
    }

    private var pod: String {
        """
        {"id":"exact123", "name":"\(name ?? "")", "status":"\(status)",
         "cloud":"SECURE", "startedAt":\(startedAt.map { JSONValue.string($0).pythonDumps() } ?? "null"),
         "gpu":{"count":1,"id":"\(CockpitPodInventory.compactGPU)"}, "cost":\(actualRate)}
        """
    }

    private func gpu(_ id: String, memory: Int, rate: Double, stock: String = "LOW") -> String {
        """
        {"id":"\(id)","name":"\(id)","memory":\(memory),"secure":true,"price":{"secure":\(rate)},
         "maxCount":{"secure":1},"dataCenters":[{"id":"US-TX-3","availability":"\(stock)"}]}
        """
    }

    private func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(text.utf8))
    }
}
