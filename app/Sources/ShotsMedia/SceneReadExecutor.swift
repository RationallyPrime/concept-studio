import Foundation

/// Core Media's synchronous pulls can wait on other workers. Keep them off Swift's
/// cooperative pool while preserving the caller's task, including its cancellation.
public final class SceneReadExecutor: TaskExecutor {
    public static let shared = SceneReadExecutor()
    private let queue = DispatchQueue(label: "ShotsMedia.SceneReader", qos: .userInitiated)

    public func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        queue.async { unowned.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
