import AppKit
@testable import ConceptStudio
import PrevisCore
import SwiftUI
import Testing

@MainActor
@Suite("Shot step navigation", .serialized)
struct ShotStepNavigationTests {
    @Test(arguments: ShotStep.allCases)
    func everyStepOffersServerlessReviewBesideARentalAndOnlyPracticeQueuesLocally(_ step: ShotStep) async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        var project = try ProductionProject.create(at: directory)
        let session = try await sessionWithRentedPod(in: directory, preferences: preferences.defaults)
        var scene = try project.createScene(named: "Doorway")
        scene.shots[0].name = "Wide"
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let shot = scene.shots[0]
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        let direction = "The latch turns.\nThe door opens."
        if step != .setup { plan.writtenShot = direction }
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        session.production = project
        session.openScene(scene.id)
        let controls = ShotControls(session: session)
        defer { controls.close() }
        try await controls.press("\(step.rawValue) \(step.title)")
        #expect(session.shotStep == step)
        try await verifyContents(of: step, controls: controls, session: session)
        if step == .setup {
            try await controls.requireText("The Shot field is empty.")
            try await controls.write(direction, in: "Shot")
            try await controls.write("The hinges creak.", in: "Soundscape")
            try await controls.write("A low cello note.", in: "Music")
            try #require(await eventually { !controls.containsText("The Shot field is empty.") })
        }
        #expect(controls.value(of: "Wide") == "No takes")
        // Even with a connected rental, the paid action opens the Serverless review.
        let review = try #require(controls.find("Render…", control: true))
        #expect(review.isAccessibilityEnabled?() == true)
        #expect(review.accessibilityHelp?()?.contains("Serverless") == true)
        session.busy = true
        try #require(await eventually { controls.find("Render…", control: true)?.isAccessibilityEnabled?() == false })
        #expect(session.compute.jobs.records.isEmpty)
        session.busy = false

        // Rehearsal still freezes this step’s edits and exercises the local queue.
        session.demoMode = true
        try await controls.press("Render")
        await session.editTask?.value
        #expect(session.errorMessage == nil)
        let takes = try project.takes(sceneID: scene.id, shotID: shot.id)
        #expect(takes.map(\.id) == session.compute.jobs.records.map(\.id))
        #expect(takes.first?.runName == "")
        #expect(takes.first?.request.reviewedPrompt == direction)
        #expect(takes.first?.request.beats.first?.text == direction)
        #expect(takes.first?.inputs.isEmpty == true)
        if step == .setup {
            let fields = try #require(takes.first?.request.controls)
            #expect(fields["35.style"]?.stringValue == ShotStyle.photorealistic.tag)
            #expect(fields["35.soundscape"]?.stringValue == "The hinges creak.")
            #expect(fields["35.music"]?.stringValue == "A low cello note.")
        }
        #expect(session.compute.jobs.records.count == 1)
        session.openScene(scene.id)
        try #require(await eventually { controls.value(of: "Wide") == "Has takes" })
        try await controls.press("\(step.rawValue) \(step.title)")
        // A render already in flight holds the run lane. Queue another without disturbing it.
        session.busy = true
        try await controls.press("Render")
        await session.editTask?.value
        session.busy = false
        #expect(session.errorMessage == nil)
        let queued = try project.takes(sceneID: scene.id, shotID: shot.id)
        #expect(queued.count == 2)
        #expect(Set(queued.map(\.id)) == Set(session.compute.jobs.records.map(\.id)))
        session.openScene(scene.id)
        try await verifyNewShot(controls: controls, session: session, sceneID: scene.id, shotID: shot.id)
        if step == .takes {
            try await verifyReadOnlyTakes(
                controls,
                session: session,
                project: project,
                sceneID: scene.id,
                shotID: shot.id
            )
        }
    }

    private func sessionWithRentedPod(in directory: URL, preferences: UserDefaults) async throws -> StudioSession {
        let chatGPT = ChatGPTAccounts(
            preferences: preferences, transport: RunNameTestTransport(),
            loadCredentials: { nil }, saveCredentials: { _ in }
        )
        let session = StudioSession(
            preferences: preferences, chatGPT: chatGPT, secrets: MemorySecretStore(),
            computeURL: directory.appendingPathComponent("compute.json")
        )
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.cockpitPodRental = try await CockpitRentalLifetimeTests.rent(preferences, wire: CockpitRentalWire())
        return session
    }

    @Test func openingComputeWithoutRunPodKeyDoesNotRaceOrReportError() async throws {
        let directory = temporaryTestDirectory("shot-nav-no-key")
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: directory.appendingPathComponent("compute.json")
        )
        session.workspace = .compute
        let controls = ShotControls(session: session)
        defer { controls.close() }
        try await controls.requireText("Sign up for RunPod")
        try #require(await eventually(within: 5) { session.gpuKeysLoadedFor === session.gpu })
        #expect(!session.gpu.hasProvider)
        #expect(session.gpu.failure == nil)
        #expect(session.errorMessage == nil)
    }

    private func verifyReadOnlyTakes(
        _ controls: ShotControls, session: StudioSession, project: ProductionProject, sceneID: SceneID, shotID: ShotID
    ) async throws {
        let file = project.shotsURL(for: sceneID)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let permissions = try #require(attributes[.posixPermissions])
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path) }
        session.sceneStores[sceneID] = nil
        session.openScene(sceneID, shotID: shotID)
        try #require(session.sceneShots?.isReadOnly == true)
        session.showShotStep(.takes)
        try await controls.requireText("Queued")
        // No language model is reachable in tests, so naming fails and the take says so.
        try await controls.requireText("A run name could not be generated for this take.")
        #expect(controls.find("Review finishing…", control: true) == nil)
        for title in ["Render", "Stop"] {
            let action = try #require(controls.find(title, control: true), "Missing \(title)")
            #expect(action.isAccessibilityEnabled?() == false)
        }
        #expect(session.compute.jobs.records.count == 2)
    }

    private func verifyNewShot(
        controls: ShotControls, session: StudioSession, sceneID: SceneID, shotID: ShotID
    ) async throws {
        try await controls.press("New shot")
        let added = try #require(session.sceneShots?.currentShot)
        #expect(added.id != shotID && session.shotStep == .setup)
        #expect(try session.production?.takes(sceneID: sceneID, shotID: added.id).isEmpty == true)
        #expect(!session.showsSteps(for: shotID, in: sceneID))
        #expect(session.showsSteps(for: added.id, in: sceneID))
        try await controls.press("Wide")
        #expect(session.showsSteps(for: shotID, in: sceneID))
        #expect(!session.showsSteps(for: added.id, in: sceneID))
    }

    private func verifyContents(of step: ShotStep, controls: ShotControls, session: StudioSession) async throws {
        let headings: [ShotStep: [String]] = [
            .setup: [
                "Production",
                "Shot name",
                "Aspect Ratio",
                "Resolution",
                "Duration",
                "Creative Direction",
                "Generation",
            ],
            .cast: ["In this shot", "RefPack preview", "Use"],
            .staging: ["Source", "Blocking", "No blocking", "Open Blockout"],
            .takes: ["No takes yet", "Choose Render to make a take of this shot.", "Finishing"],
        ]
        for heading in try #require(headings[step]) {
            try await controls.requireText(heading)
        }
        for other in ShotStep.allCases where other != step {
            let uniqueHeading = try #require(headings[other]?.last)
            #expect(!controls.containsText(uniqueHeading))
        }
        if step == .staging {
            let previous = "Last frame of the previous shot"
            try await controls.requireText(previous)
            let option = try #require(controls.find(previous, control: true))
            #expect(option.isAccessibilityEnabled?() == false)
            #expect(option.accessibilityHelp?() == "This is the first shot in the scene.")
            try await controls.press("Last frame")
            try #require(await eventually { !controls.containsText(previous) })
            try await controls.requireText("Choose picture for last frame")
        }
        if step == .setup {
            let fields = ["Style", "Shot", "Soundscape", "Music"]
            for field in fields {
                try await controls.requireText(field)
            }
            try await controls.press("Advanced")
            for field in fields {
                try await controls.requireText(field)
            }
            #expect(session.advancedUser)
            try await controls.press("Advanced")
            #expect(!session.advancedUser)
        }
    }
}

@MainActor struct ShotControls {
    let host: NSView
    private let window: NSWindow
    // Swift Testing can overlap sheets from different suites. Only the last close
    // can restore this application-wide flag, regardless of window creation order.
    private static var activeWindows = Set<ObjectIdentifier>()
    private static var previous: Any = false
    private static let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    init(session: StudioSession) {
        self.init(content: StudioRootView(session: session))
    }

    init(content: some View, size: CGSize = CGSize(width: 1240, height: 820)) {
        let app = NSApplication.shared
        // Ask the in-process hosting view for the same controls VoiceOver reads, without opening a window.
        if Self.activeWindows.isEmpty {
            Self.previous = app.accessibilityAttributeValue(Self.enhanced) ?? false
            app.accessibilitySetValue(true, forAttribute: Self.enhanced)
        }
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        Self.activeWindows.insert(ObjectIdentifier(window))
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        window.contentView = host
    }

    func close() {
        guard Self.activeWindows.remove(ObjectIdentifier(window)) != nil else { return }
        window.contentView = nil
        window.close()
        if Self.activeWindows.isEmpty {
            NSApplication.shared.accessibilitySetValue(Self.previous, forAttribute: Self.enhanced)
        }
    }

    func requireText(_ title: String) async throws {
        try #require(await eventually(within: 10) { find(title) != nil }, "Missing \(title)")
    }

    func press(_ label: String) async throws {
        try await requireText(label)
        let element = try #require(find(label, control: true), "Missing control \(label)")
        if let toggle = element as? NSSwitch {
            toggle.performClick(nil)
        } else { try #require(element.accessibilityPerformPress?() == true, "Could not press \(label)") }
    }

    func write(_ text: String, in label: String) async throws {
        try await requireText(label)
        let target = try #require(editor(label), "Missing editor for \(label)")
        #expect(target.isEditable)
        target.insertText(text, replacementRange: target.selectedRange())
    }

    func increase(_ stepper: String) async throws {
        try await requireText(stepper)
        func find(in view: NSView) -> NSStepper? {
            if let found = view as? NSStepper, found.accessibilityLabel() == stepper { return found }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        let target = try #require(find(in: host), "Missing stepper \(stepper)")
        target.doubleValue += target.increment
        try #require(target.sendAction(target.action, to: target.target))
    }

    /// What a text editor holds.
    func words(in label: String) -> String? {
        editor(label)?.string
    }

    private func editor(_ label: String) -> NSTextView? {
        func editor(in view: NSView) -> NSTextView? {
            if let textView = view as? NSTextView, textView.accessibilityLabel() == label { return textView }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        return editor(in: host)
    }

    func containsText(_ text: String) -> Bool {
        find(text) != nil
    }

    func value(of label: String) -> String? {
        let value: Any? = find(label)?.accessibilityValue?()
        return value as? String
    }

    func find(_ text: String, control: Bool = false, enabled: Bool = false) -> AnyObject? {
        host.layoutSubtreeIfNeeded()
        func match(_ element: AnyObject) -> AnyObject? {
            let value: Any? = element.accessibilityValue?()
            let named = element.accessibilityLabel?() == text
            if named || value as? String == text, !control || element.accessibilityRole?() != .staticText,
               !enabled || element.isAccessibilityEnabled?() == true {
                return element
            }
            for child in element.accessibilityChildren?() ?? [] {
                if let found = match(child as AnyObject) { return found }
            }
            return nil
        }
        return match(host)
    }
}
