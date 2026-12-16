import ConceptCore
import Foundation

actor DemoGPUProvider: GPUProvider {
    private var pods: [String: RentedPod] = [:]
    private var nextID = 0

    func offers(count: Int, minCudaVersion: String) -> [GPUOffer] {
        [
            GPUOffer(
                gpuID: "demo-80", name: "Demo GPU", memory: 80, price: 1.50, maxCount: 4,
                dataCenters: [.init(id: "demo", availability: "HIGH")]
            ),
            GPUOffer(
                gpuID: "demo-80", cloud: .community, name: "Demo GPU", memory: 80, price: 0.90,
                maxCount: 4, dataCenters: [.init(id: "demo-community", availability: "MEDIUM")]
            ),
        ]
    }

    func volumes() -> [GPUVolume] {
        [GPUVolume(id: "demo-volume", name: "Demo saved storage", size: 100, dataCenter: "demo")]
    }

    func create(_ request: PodCreation) -> RentedPod {
        nextID += 1
        let pod = RentedPod(
            id: "demo-\(nextID)", status: "RUNNING",
            cost: request.offer.price * Double(request.count), gpu: .init(count: request.count),
            name: request.name, cloud: request.offer.cloud.rawValue
        )
        pods[pod.id] = pod
        return pod
    }

    func status(id: String) throws -> RentedPod {
        guard let pod = pods[id] else { throw StudioError.message("Demo GPU no longer exists.") }
        return pod
    }

    func exists(id: String) -> Bool {
        pods[id] != nil
    }

    func list() -> [RentedPod] {
        Array(pods.values)
    }

    func start(id: String) throws -> RentedPod? {
        let pod = try status(id: id)
        let updated = RentedPod(id: id, status: "RUNNING", cost: 1.5, gpu: pod.gpu, name: pod.name)
        pods[id] = updated
        return updated
    }

    func stop(id: String) throws {
        let pod = try status(id: id)
        pods[id] = RentedPod(id: id, status: "EXITED", cost: 0, gpu: pod.gpu, name: pod.name)
    }

    func terminate(id: String) {
        pods.removeValue(forKey: id)
    }

    nonisolated func url(for pod: RentedPod, port: Int) -> URL {
        URL(string: "https://demo.invalid:\(port)")!
    }

    /// The demo has no account: secrets are accepted and forgotten.
    func storeSecret(name: String, value: String) {}

    func deleteSecret(name: String) {}

    func orphanedSecrets(prefix: String) -> [String] {
        []
    }
}
