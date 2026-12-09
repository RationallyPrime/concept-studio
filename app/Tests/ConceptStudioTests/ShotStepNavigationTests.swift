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
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: directory.appendingPathComponent("compute.json")
        )
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        var project = try ProductionProject.create(at: directory)
        var scene = try project.createScene(named: "Doorway")
        scene.shots[0].name = "Wide"
        scene.shots[0].prompt = ShotPrompt(
            text: "The door opens.",
            sceneRevision: scene.revision,
            writtenBy: "template"
        )
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let shot = scene.shots[0]
        var plan = ShotPlan.suggested(for: shot)
        plan.branches = [.manualPrompts]
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        session.production = project
        session.openScene(scene.id)
        let app = NSApplication.shared
        // Ask the in-process hosting view for the same controls VoiceOver reads, without opening a window.
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = app.accessibilityAttributeValue(enhanced) ?? false
        app.accessibilitySetValue(true, forAttribute: enhanced)
        defer { app.accessibilitySetValue(previous, forAttribute: enhanced) }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1240, height: 820),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: StudioRootView(session: session).frame(width: 1240, height: 820))
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        let controls = ShotControls(host: host)
        try await controls.press("\(step.rawValue) \(step.title)")
        #expect(session.shotStep == step)
        try await verifyContents(of: step, controls: controls, session: session)
        #expect(controls.value(of: "Wide") == "No takes")
        try await controls.press("Render")
        await session.task?.value
        #expect(session.errorMessage == nil)
        #expect(try project.takes(sceneID: scene.id, shotID: shot.id).map(\.id) == session.compute.jobs.records
            .map(\.id))
        #expect(session.compute.jobs.records.count == 1)
        session.openScene(scene.id)
        try #require(await eventually { controls.value(of: "Wide") == "Has takes" })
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
            .setup: ["Creative Direction", "Generation"],
            .cast: ["In this shot", "Pictures", "Use"],
            .staging: ["Source", "Blocking", "Open Blockout"],
            .takes: ["No takes", "This take"],
        ]
        for heading in try #require(headings[step]) {
            try await controls.requireText(heading)
        }
        for other in ShotStep.allCases where other != step {
            let uniqueHeading = try #require(headings[other]?.last)
            #expect(!controls.containsText(uniqueHeading))
        }
        if step == .setup {
            #expect(!controls.containsText("Style"))
            try await controls.press("Advanced")
            try await controls.requireText("Style")
            #expect(session.advancedUser)
            try await controls.press("Advanced")
            try #require(await eventually { !controls.containsText("Style") })
        }
    }
}

@MainActor private struct ShotControls {
    let host: NSView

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

    func containsText(_ text: String) -> Bool {
        find(text) != nil
    }

    func value(of label: String) -> String? {
        let value: Any? = find(label)?.accessibilityValue?()
        return value as? String
    }

    private func find(_ text: String, control: Bool = false) -> AnyObject? {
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
