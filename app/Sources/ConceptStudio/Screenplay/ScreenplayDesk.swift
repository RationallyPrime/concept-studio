import Foundation
import Observation
import PrevisCore
import SwiftUI

/// The open film's script on screen. It keeps the place in the script while other pages are open.
@MainActor @Observable final class ScreenplayDesk {
    private(set) var screenplay: ProductionScreenplay?
    /// Why the script can't be shown.
    private(set) var problem: String?
    private(set) var files: [String] = []
    /// The passages the director is looking at, usually one.
    var selection: ClosedRange<Int>?
    /// What Find in the script is looking for.
    var words = ""
    /// Counts requests to bring the selection into view.
    private(set) var reveals = 0
    var shotInEdit: ShotID?
    private var placement: UUID?
    private var showsVoices = false

    /// A film without a script doesn't get the page at all.
    var isPresent: Bool {
        !files.isEmpty || problem != nil
    }

    func open(_ project: ProductionProject?) {
        selection = nil
        words = ""
        placement = nil
        shotInEdit = nil
        reload(project)
    }

    /// Reads the script again. The selection stays only while the file is the same.
    func reload(_ project: ProductionProject?) {
        let revision = screenplay?.script.revision
        files = project?.screenplayFiles ?? []
        problem = nil
        do { screenplay = try project?.screenplay() } catch {
            screenplay = nil
            problem = error.localizedDescription
        }
        if screenplay?.script.revision != revision { selection = nil }
    }

    func select(_ range: ClosedRange<Int>, revealing: Bool = true) {
        selection = range
        if revealing { reveals += 1 }
    }

    /// Edit opens on this placement once.
    func openEdit(on id: UUID?) {
        placement = id
    }

    /// Cast & World opens on Voice casting once.
    func openVoices() {
        showsVoices = true
    }

    func takeVoices() -> Bool {
        defer { showsVoices = false }
        return showsVoices
    }

    func takePlacement() -> UUID? {
        defer { placement = nil }
        return placement
    }
}

extension StudioSession {
    func selectScreenplay() {
        guard let production, flushShots() else { return }
        screenplay.reload(production)
        workspace = .screenplay(production.id)
        if let selection = screenplay.selection { screenplay.select(selection) }
    }

    func chooseScreenplay() {
        guard let url = ProjectAccess.chooseScreenplay() else { return }
        addScreenplay(from: url)
    }

    func addScreenplay(from url: URL) {
        guard let production else { return }
        do {
            try production.addScreenplay(from: url)
            selectScreenplay()
        } catch { show(error) }
    }

    func useScreenplay(_ source: String) {
        guard let production else { return }
        do { try production.useScreenplay(source) } catch { show(error) }
        screenplay.reload(production)
    }

    /// Saves a change to the links, or says why not and shows what is on disk.
    func editScreenplay(_ change: (inout ProductionScreenplay) -> Void) {
        do { try saveScreenplay(change) } catch { show(error) }
        screenplay.reload(production)
    }

    /// For a change to the links that is part of a larger step. It throws, so the step is dropped whole. Whoever
    /// began the step reloads the script once the step has ended.
    func saveScreenplay(_ change: (inout ProductionScreenplay) -> Void) throws {
        guard let production, let original = screenplay.screenplay else { return }
        var updated = original
        change(&updated)
        guard updated.record != original.record else { return }
        try production.saveScreenplay(updated, replacing: original)
    }

    /// The shot open on the page, or selected in Edit.
    private var shotForScript: ShotID? {
        if case .sceneEdit = workspace { return screenplay.shotInEdit }
        return sceneShots?.currentShotID
    }

    var passagesForOpenShot: [Int] {
        guard let scene = selectedSceneID, let shot = shotForScript else { return [] }
        return screenplay.screenplay?.passages(for: scene, shot: shot) ?? []
    }

    /// Goes to the words of the open shot. A passage already being looked at stays selected if it is one of them.
    func showInScript() {
        let passages = passagesForOpenShot
        guard let first = passages.first else { return }
        if let current = screenplay.selection, passages.contains(current.lowerBound) {
            screenplay.select(current)
        } else { screenplay.select(first ... first) }
        selectScreenplay()
    }

    func openCut(_ scene: SceneID, on placement: UUID?) {
        screenplay.openEdit(on: placement)
        openScene(scene, edit: true)
    }

    func openShotFromScript(_ scene: SceneID, _ shot: ShotID, showingTakes: Bool) {
        openScene(scene, shotID: shot)
        if showingTakes, showsSteps(for: shot, in: scene) { showShotStep(.takes) }
    }
}

/// Beside a shot, or the selected placement in Edit.
struct ShowInScriptButton: View {
    let session: StudioSession

    var body: some View {
        if session.screenplay.screenplay != nil {
            let linked = !session.passagesForOpenShot.isEmpty
            Button("Show in script", systemImage: "doc.plaintext") { session.showInScript() }
                .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(InstantPrint.frameItem)
                .opacity(linked ? 1 : 0.45).disabled(!linked)
                .help(linked ? "Go to the words this shot covers" : "No passage is linked to this shot")
        }
    }
}
