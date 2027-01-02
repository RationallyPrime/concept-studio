import ConceptCore
@testable import ConceptStudio
import Foundation
import ShotsMedia
import SwiftUI
import Testing

@MainActor struct FilmSharingTests {
    /// A person who gives the same answer every time and counts the questions.
    @MainActor private final class Person {
        var answer: Bool
        private(set) var questions: [FilmLabQuestion] = []

        init(_ answer: Bool, in session: StudioSession) {
            self.answer = answer
            session.filmSharing.present = { question in
                self.questions.append(question)
                return self.answer
            }
        }
    }

    private func film(_ name: String, at root: URL) throws -> ProductionProject {
        try ProductionProject.create(at: root.appendingPathComponent(name), name: name)
    }

    @Test func eachFilmIsAskedAboutOnceAndTheAnswerStaysOffTheFilm() async throws {
        let root = temporaryTestDirectory(), preferences = IsolatedDefaults()
        defer { try? FileManager.default.removeItem(at: root); preferences.remove() }
        let harbour = try film("Harbour", at: root), island = try film("Island", at: root)
        let before = try FileManager.default.subpathsOfDirectory(atPath: harbour.directory.path)
        let session = StudioSession.withLab(film: harbour, preferences: preferences.defaults)
        let person = Person(true, in: session)
        // Two jobs at once share the question.
        async let first = session.promptEndpoint(for: .checkWording)
        async let second = session.promptEndpoint(for: .directorNote)
        _ = try await (first, second)
        #expect(person.questions.map(\.film) == ["Harbour"])
        let chosen = session.model(for: .checkWording).model
        #expect(person.questions.first?.models.contains { $0.contains(session.models.name(of: chosen, on: .anthropic)) }
            == true)
        session.production = island
        _ = try await session.promptEndpoint(for: .checkWording)
        #expect(person.questions.map(\.film) == ["Harbour", "Island"])

        // Another launch remembers. Another person's Mac has the same film and no answer.
        let relaunched = StudioSession.withLab(film: harbour, preferences: preferences.defaults)
        let same = Person(false, in: relaunched)
        _ = try await relaunched.promptEndpoint(for: .checkWording)
        #expect(same.questions.isEmpty)
        let other = StudioSession.withLab(film: harbour)
        let stranger = Person(false, in: other)
        await #expect(throws: FilmNotSent.declined) { _ = try await other.promptEndpoint(for: .checkWording) }
        #expect(stranger.questions.count == 1)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: harbour.directory.path) == before)
    }

    @Test func aFilmThatIsNotSentKeepsWorkingUntilTheAnswerChanges() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try film("Harbour", at: root)
        let session = StudioSession.withLab(film: project)
        let person = Person(false, in: session)
        let lab = StandInLab { _ in #"{"text":"Red door"}"# }
        func ask() async throws -> String {
            try await session.ask(.checkWording, about: [.text("A door.")], for: .text(), transport: lab).output.text
        }
        for _ in 1 ... 2 {
            await #expect(throws: FilmNotSent.declined) { _ = try await ask() }
        }
        // A take still gets made. It only goes without a model's name for it.
        #expect(await session.takeRunNamer(transport: lab)?.name(for: "A door opens.") == nil)
        #expect(person.questions.count == 1)
        #expect(await lab.requests.isEmpty)
        // The account is still connected, so setup doesn't ask for it again.
        #expect(session.hasPromptModel)
        #expect(session.promptModelUnavailableReason(for: .checkWording) == FilmNotSent.declined.errorDescription)
        #expect(FailureExplanation.of(FilmNotSent.declined.localizedDescription)?.fix == .settings(.models))

        session.filmSharing[project.id] = true
        #expect(try await ask() == "Red door")
        #expect(person.questions.count == 1)
    }

    @Test func yourOwnServerAndATrainingSetAreNotAsked() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try film("Harbour", at: root)
        let own = StudioSession.withLab(.ownServer, film: project)
        own.customBaseURL = "http://localhost:8000/v1"
        let person = Person(false, in: own)
        _ = try await own.promptEndpoint(for: .checkWording)
        #expect(person.questions.isEmpty)

        let training = StudioSession.withLab(film: project)
        training.workspace = .training
        let trainer = Person(false, in: training)
        _ = try await training.promptEndpoint(for: .writeShotPrompt)
        #expect(trainer.questions.isEmpty)
        // Work that began in the film still belongs to it.
        await #expect(throws: FilmNotSent.declined) {
            _ = try await training.promptEndpoint(for: .writeShotPrompt, film: project)
        }
    }

    /// Someone opens another workspace while the plan's models are being listed.
    private struct LeavingTheFilm: HTTPStreamingTransport {
        let session: @MainActor @Sendable () -> StudioSession?

        func send(_: URLRequest) async throws -> HTTPResponse {
            await MainActor.run { session()?.workspace = .training }
            let models = #"{"models":[{"slug":"plan-first","display_name":"Plan First","visibility":"list"}]}"#
            return HTTPResponse(status: 200, body: Data(models.utf8))
        }

        func stream(_: URLRequest) async throws -> HTTPStreamResponse {
            throw URLError(.badServerResponse)
        }
    }

    @Test func permissionIsForTheFilmTheRequestStartedIn() async throws {
        let defaults = IsolatedDefaults(), root = temporaryTestDirectory()
        defer { defaults.remove(); try? FileManager.default.removeItem(at: root) }
        let film = try ProductionProject.create(at: root.appendingPathComponent("Harbour"), name: "Harbour")
        nonisolated(unsafe) weak var open: StudioSession?
        let chatGPT = try PromptRouteTests().makeChatGPT(
            preferences: defaults.defaults, signedIn: true, transport: LeavingTheFilm { open }
        )
        let session = makeTestSession(preferences: defaults.defaults, chatGPT: chatGPT)
        open = session
        session.choosePromptModel(.chatgpt)
        session.production = film
        session.workspace = .production(film.id)
        session.filmSharing[film.id] = false
        await #expect(throws: FilmNotSent.declined) { _ = try await session.promptEndpoint(for: .reviewCut) }
        #expect(session.workspace == .training)
    }

    @Test func readingTheQuestionDoesNotUseUpTheModelsTime() async throws {
        let sharing = FilmSharing(preferences: isolatedPreferences()), film = UUID()
        let gate = AsyncStream<Void>.makeStream()
        sharing.present = { _ in
            for await _ in gate.stream {
                break
            }
            return true
        }
        let asking = Task { try await sharing.require(film, question: FilmLabQuestion(film: "Harbour", models: [])) }
        await Task.yield()
        let waiting = Task {
            try await sharing.wait(until: .now + .milliseconds(20))
            return sharing[film]
        }
        try await Task.sleep(for: .milliseconds(150))
        gate.continuation.yield(())
        try await asking.value
        #expect(try await waiting.value == true)
    }

    /// Pictures, voices and reference text don't go through `promptEndpoint`.
    @Test func picturesVoicesAndReferenceTextStayOnTheMacToo() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try film("Harbour", at: root)
        let role = project.newAsset(name: "Pilot", role: .character)
        try project.storeAsset(role)
        try project.saveVoiceAuditionScript(lines: ["Steady."], direction: "", language: "en", for: role.id)
        let session = StudioSession.withLab(film: project)
        session.chooseAccount(.anthropic, for: .describeReference)
        let person = Person(false, in: session)
        let lab = StandInLab { _ in "{}" }

        let picture = ShotControls(content: PictureSheet(
            session: session, purpose: .asset(.character), destination: "Pilot", inputs: [], transport: lab
        ) { _ in })
        defer { picture.close() }
        try await picture.write("Full length", in: "Picture direction")
        try await waitUntil { picture.find("Generate with Google", control: true)?.isAccessibilityEnabled?() == true }
        try await picture.press("Generate with Google")
        try await waitUntil { person.questions.count == 1 }

        // The answer stands, so these show why instead of asking again.
        var selected: UUID? = role.id
        let voice = ShotControls(content: VoiceCastingView(
            session: session, project: project,
            selectedRoleID: Binding(get: { selected }, set: { selected = $0 }), onClose: {}, transport: lab
        ))
        defer { voice.close() }
        try await voice.press("Audition Zephyr with Gemini")
        try await voice.requireText(FilmNotSent.declined.localizedDescription)

        var failure: String?
        let writing = session.writeRefPackDescription(
            name: "Pilot", role: .subject, sampleURLs: [], apply: { _ in }, onFailure: { failure = $0 }
        )
        await writing?.value
        #expect(failure == FilmNotSent.declined.localizedDescription)
        #expect(person.questions.count == 1)
        #expect(await lab.requests.isEmpty)
    }
}
