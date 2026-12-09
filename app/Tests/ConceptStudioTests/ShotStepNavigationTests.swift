import AppKit
@testable import ConceptStudio
import PrevisCore
import SwiftUI
import Testing

@MainActor
@Suite("Shot step navigation", .serialized)
struct ShotStepNavigationTests {
    @Test(arguments: ShotStep.allCases)
    func sidebarOpensTheStepAndRenderQueuesItsShot(_ step: ShotStep) async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let chatGPT = ChatGPTAccounts(
            preferences: preferences.defaults, transport: RunNameTestTransport(),
            loadCredentials: { nil }, saveCredentials: { _ in }
        )
        let session = StudioSession(
            preferences: preferences.defaults, chatGPT: chatGPT, secrets: MemorySecretStore(),
            computeURL: directory.appendingPathComponent("compute.json")
        )
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        var project = try ProductionProject.create(at: directory)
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
        try await controls.press("Render")
        await session.task?.value
        #expect(session.errorMessage == nil)
        let takes = try project.takes(sceneID: scene.id, shotID: shot.id)
        #expect(takes.map(\.id) == session.compute.jobs.records.map(\.id))
        #expect(takes.first?.runName == "")
        #expect(takes.first?.request.reviewedPrompt == direction)
        #expect(takes.first?.request.beats.first?.text == direction)
        #expect(takes.first?.inputs.isEmpty == true)
        if step == .setup {
            let fields = try #require(takes.first?.request.controls)
            #expect(fields["35.style"]?.stringValue == "Photorealistic live-action, cinematic")
            #expect(fields["35.soundscape"]?.stringValue == "The hinges creak.")
            #expect(fields["35.music"]?.stringValue == "A low cello note.")
        }
        #expect(session.compute.jobs.records.count == 1)
        session.openScene(scene.id)
        try #require(await eventually { controls.value(of: "Wide") == "Has takes" })
        if step == .takes {
            try await controls.press("\(step.rawValue) \(step.title)")
            try await controls.requireText("A run name could not be generated for this take.")
        }
        try await controls.press("New shot")
        let added = try #require(session.sceneShots?.currentShot)
        #expect(added.id != shot.id && session.shotStep == .setup)
        #expect(try session.production?.takes(sceneID: scene.id, shotID: added.id).isEmpty == true)
        #expect(!session.showsSteps(for: shot.id, in: scene.id))
        #expect(session.showsSteps(for: added.id, in: scene.id))
        try await controls.press("Wide")
        #expect(session.showsSteps(for: shot.id, in: scene.id))
        #expect(!session.showsSteps(for: added.id, in: scene.id))
    }

    private func verifyContents(of step: ShotStep, controls: ShotControls, session: StudioSession) async throws {
        let headings: [ShotStep: [String]] = [
            .setup: ["Production", "Run Name", "Run Number", "Creative Direction", "Generation"],
            .cast: ["In this shot", "Pictures", "Use"],
            .staging: ["Source", "Blocking", "No blocking", "Open Blockout"],
            .takes: ["No takes", "This take"],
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
    private let previous: Any
    private let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    init(session: StudioSession) {
        self.init(content: StudioRootView(session: session))
    }

    init(content: some View, size: CGSize = CGSize(width: 1240, height: 820)) {
        let app = NSApplication.shared
        // Ask the in-process hosting view for the same controls VoiceOver reads, without opening a window.
        previous = app.accessibilityAttributeValue(enhanced) ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        window.contentView = host
    }

    func close() {
        window.contentView = nil
        window.close()
        NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced)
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
        func editor(in view: NSView) -> NSTextView? {
            if let textView = view as? NSTextView, textView.accessibilityLabel() == label { return textView }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        let target = try #require(editor(in: host), "Missing editor for \(label)")
        #expect(target.isEditable)
        target.insertText(text, replacementRange: target.selectedRange())
    }

    func containsText(_ text: String) -> Bool {
        find(text) != nil
    }

    func value(of label: String) -> String? {
        let value: Any? = find(label)?.accessibilityValue?()
        return value as? String
    }

    func find(_ text: String, control: Bool = false) -> AnyObject? {
        host.layoutSubtreeIfNeeded()
        func match(_ element: AnyObject) -> AnyObject? {
            let value: Any? = element.accessibilityValue?()
            let named = element.accessibilityLabel?() == text
            if named || value as? String == text, !control || element.accessibilityRole?() != .staticText {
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
