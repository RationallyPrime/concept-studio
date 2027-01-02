import ConceptCore
import Foundation

/// What a model says about a training set. Each thing to do names the samples it is about, so the person can exclude
/// or crop them. The advice changes nothing by itself.
struct DatasetAdvice: Decodable, Equatable, Sendable {
    struct Suggestion: Decodable, Equatable, Sendable {
        var advice: String
        /// Names of samples in the set. A name the model made up has been dropped.
        var samples: [String]
    }

    var summary: String
    var suggestions: [Suggestion]
    /// Says so when only some of the set was looked at.
    var sampled: String?

    /// At most this many samples are sent, chosen evenly across the set. Advice is about variety and repetition,
    /// which a sample of this size shows, and it keeps the cost and request sizes bounded for sets of hundreds.
    static let sampleLimit = 48
    /// Samples per request. With small pictures a request stays well under providers' inline image limits.
    static let batchSize = 12

    static func sample(_ images: [ProjectImage], atMost limit: Int = sampleLimit) -> [ProjectImage] {
        guard images.count > limit else { return images }
        return (0 ..< limit).map { images[$0 * images.count / limit] }
    }

    static func progress(done: Int, total: Int) -> String {
        if total > sampleLimit {
            return "Reviewing the training data… preparing sampled review: \(done) of \(sampleLimit) "
                + "samples prepared; \(sampleLimit) of \(total) chosen evenly"
        }
        return "Reviewing the training data… \(done) of \(total) samples"
    }

    static let schema: JSONValue = {
        let text: JSONValue = .object(["type": .string("string")])
        let names: JSONValue = .object(["type": .string("array"), "items": text])
        let suggestion = JSONValue.strictObject([("advice", text), ("samples", names)])
        return .strictObject([
            ("summary", text), ("suggestions", .object(["type": .string("array"), "items": suggestion])),
        ])
    }()

    static let form = AnswerForm<DatasetAdvice>(name: "DatasetAdvice", schema: schema) { advice in
        advice.summary.isBlank ? ["Put the review in summary. It was empty."] : []
    }

    func keepingOnly(_ names: Set<String>) -> DatasetAdvice {
        var advice = self
        for index in advice.suggestions.indices {
            var seen = Set<String>()
            advice.suggestions[index].samples = advice.suggestions[index].samples
                .filter { names.contains($0) && seen.insert($0).inserted }
        }
        return advice
    }
}

@MainActor
extension StudioSession {
    func datasetCritique() {
        perform("Reviewing the training data…") {
            guard let project = self.project else { return }
            self.datasetAdvice = try await self.datasetAdvice(about: project, warnings: self.analyses)
            self.message = "Dataset advice ready. Review it before spending on training."
        }
    }

    /// Looks at the set in batches, then merges what was said about each.
    func datasetAdvice(
        about project: StudioProject, warnings: [String: ImageAnalysis],
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> DatasetAdvice {
        if demoMode {
            try await Task.sleep(for: .milliseconds(200))
            return DatasetAdvice(
                summary: "Prepared demo advice: these 24 synthetic photos depict the same fictional adult in "
                    + "different clothes, poses, settings and light. The captions describe those differences while "
                    + "NORA7 names the person's identity. The set demonstrates the controls; this demo does not "
                    + "evaluate whether a real dataset is sufficient for training.",
                suggestions: []
            )
        }
        let sampled = DatasetAdvice.sample(project.images)
        guard !sampled.isEmpty else {
            throw StudioError.message("Import images or clips before asking for dataset advice.")
        }
        let concepts = project.job.concepts.map(\.jsonValue)
        let scope = concepts.isEmpty
            ? "There is no concept configured yet. Look at general dataset quality: variety, useful framing, "
            + "consistent image or clip quality, and obvious corrupt or duplicate inputs. Do not infer the intended "
            + "subject or judge concept coverage."
            : "Look at the samples for the configured concept category. For identity, assess variety of presentation "
            + "and visibility; for objects and characters, viewpoints and context; for style, variety of subject "
            + "matter within the intended style; for motion, require actual temporal evidence. Sparse frames cannot "
            + "establish motion or sound."
        var reviews: [DatasetAdvice] = []
        var done = 0
        for start in stride(from: 0, to: sampled.count, by: DatasetAdvice.batchSize) {
            try Task.checkCancellation()
            let batch = Array(sampled[start ..< min(start + DatasetAdvice.batchSize, sampled.count)])
            let notes = batch.flatMap { image in (warnings[image.id]?.warnings ?? []).map { "\(image.id): \($0)" } }
            var subject: [UserContent] = [.text(
                "Intended concepts: " + JSONValue.array(concepts).pythonDumps()
                    + "\nThis request shows \(batch.count) of \(sampled.count) samples reviewed from a set of "
                    + "\(project.images.count).\nOn-device warnings: "
                    + (notes.isEmpty ? "none" : notes.joined(separator: "; "))
            )]
            for image in batch {
                subject.append(.text("Training sample \(image.id):"))
                subject += try await StudioAssistant.adviceContent(image.url)
            }
            let reply = try await ask(
                .datasetAdvice, about: subject, adding: scope, for: DatasetAdvice.form, transport: transport
            )
            reviews.append(reply.output.keepingOnly(Set(batch.map(\.id))))
            done += batch.count
            message = DatasetAdvice.progress(done: done, total: project.images.count)
        }
        var advice = reviews[0]
        if reviews.count > 1 {
            let combined = JSONValue.array(reviews.map { review in
                .object([
                    "summary": .string(review.summary),
                    "suggestions": .array(review.suggestions.map { suggestion in
                        .object([
                            "advice": .string(suggestion.advice),
                            "samples": .array(suggestion.samples.map(JSONValue.string)),
                        ])
                    }),
                ])
            })
            advice = try await ask(
                .datasetAdvice, about: [.text(combined.pythonDumps())],
                adding: "These are reviews of consecutive batches of one training set. Merge them into one review of "
                    + "the whole set, with at most six suggestions. Keep the sample names that go with each one. "
                    + "Drop repetition.",
                for: DatasetAdvice.form, transport: transport
            ).output.keepingOnly(Set(sampled.map(\.id)))
        }
        if sampled.count < project.images.count {
            advice.sampled = "Sampled review: \(sampled.count) of \(project.images.count) samples, "
                + "chosen evenly across the set."
        }
        return advice
    }
}
