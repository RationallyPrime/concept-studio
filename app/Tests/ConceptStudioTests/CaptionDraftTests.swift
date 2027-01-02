import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("caption review drafts")
@MainActor
struct CaptionDraftTests {
    private func makeSession() async throws -> StudioSession {
        let session = makeTestSession()
        session.demoMode = true
        session.project = try await makeDemoProject()
        return session
    }

    @Test func draftsSurvivePhotoAndScreenNavigationWithoutWritingSidecars() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let first = try #require(project.images.first)
        let second = project.images[1]
        let sink = try SidecarSink(directory: project.imagesDirectory)
        let previous = try? Data(contentsOf: sink.captionURL(for: first.id))
        let draft = CaptionDraft(text: "NORA7 has a different caption.", isFinal: true)
        session.selectedImageID = first.id
        session.step = .review
        session.setCaptionDraft(draft, for: first.id)
        session.selectedImageID = second.id
        session.step = .publish
        session.saveProject()
        session.step = .review
        session.selectedImageID = first.id
        #expect(session.captionDraft(for: first) == draft)
        #expect(session.hasUnsavedCaption(for: first))
        #expect(session.unsavedCaptionCount == 1)
        #expect(session.project?.images.first?.caption == first.caption)
        #expect((try? Data(contentsOf: sink.captionURL(for: first.id))) == previous)
    }

    @Test func explicitSaveWritesCaptionAndFinalRecordWithoutClearingOtherDrafts() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let first = try #require(project.images.first)
        let second = project.images[1]
        let draft = CaptionDraft(text: "NORA7 is beside a window.", isFinal: true)
        session.setCaptionDraft(draft, for: first.id)
        session.setCaptionDraft(CaptionDraft(text: "NORA7 in the garden.", isFinal: false), for: second.id)
        session.saveCaption(id: first.id, text: draft.text, final: draft.isFinal)
        await session.editTask?.value
        let sink = try SidecarSink(directory: project.imagesDirectory)
        #expect(session.errorMessage == nil)
        #expect(try String(contentsOf: sink.captionURL(for: first.id), encoding: .utf8) == draft.text)
        #expect(try await sink.record(first.id)?.isHumanFinal == true)
        #expect(session.captionDrafts[first.id] == nil)
        #expect(session.captionDrafts[second.id] != nil)
        #expect(session.project?.images.first?.isFinal == true)
        #expect(session.unsavedCaptionCount == 1)
    }

    /// The other writer can be Terminal or a connected AI app, which the open window knows nothing about.
    @Test(arguments: [true, false])
    func aCaptionSavedElsewhereIsNeverWrittenOverUnseen(announced: Bool) async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        session.setCaptionDraft(CaptionDraft(text: "NORA7 by the window.", isFinal: false), for: image.id)
        func saveElsewhere(_ text: String, over version: String) async throws {
            try await StudioProject.writeCaption(
                id: image.id, text: text, final: true, imagesDirectory: project.imagesDirectory,
                skill: project.skillName, profile: project.job.profile, basedOn: version
            )
        }
        let sink = try SidecarSink(directory: project.imagesDirectory), read = sink.saved(image.id).version
        try await saveElsewhere("NORA7 in the garden.", over: read)
        let refused = await #expect(throws: CaptionConflict.self) { try await saveElsewhere("NORA7.", over: read) }
        #expect(refused?.current.text == "NORA7 in the garden.")
        if announced {
            session.followOutsideCaptions(Notification(
                name: OutsideEdit.captionsSaved, object: OutsideEdit.name(of: project.imagesDirectory)
            ))
            #expect(session.project?.images.first?.caption == "NORA7 in the garden.")
        }

        session.saveCaption(id: image.id, text: "NORA7 by the window.", final: false)
        await session.editTask?.value
        let conflict = try #require(session.conflict)
        #expect(conflict.saved == "NORA7 in the garden." && conflict.mine == "NORA7 by the window.")
        #expect(sink.saved(image.id).text == "NORA7 in the garden." && session.unsavedCaptionCount == 1)
        conflict.keepMine()
        await session.editTask?.value
        #expect(sink.saved(image.id) == SavedCaption(text: "NORA7 by the window.", isFinal: false))
        #expect(session.unsavedCaptionCount == 0)
    }

    @Test func failedDiskSaveRetainsDraftForSuccessfulRetry() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let draft = CaptionDraft(text: "NORA7 is in the studio.", isFinal: true)
        session.setCaptionDraft(draft, for: image.id)
        let held = project.directory.appendingPathComponent("held-images")
        try FileManager.default.moveItem(at: project.imagesDirectory, to: held)
        try Data("not a directory".utf8).write(to: project.imagesDirectory)
        session.saveCaption(id: image.id, text: draft.text, final: draft.isFinal)
        await session.editTask?.value
        #expect(session.errorMessage != nil)
        #expect(session.captionDraft(for: image) == draft)
        #expect(session.project?.images.first?.caption == image.caption)
        #expect(session.unsavedCaptionCount == 1)
        try FileManager.default.removeItem(at: project.imagesDirectory)
        try FileManager.default.moveItem(at: held, to: project.imagesDirectory)
        session.saveCaption(id: image.id, text: draft.text, final: draft.isFinal)
        await session.editTask?.value
        #expect(session.errorMessage == nil)
        #expect(session.captionDrafts[image.id] == nil)
        #expect(session.project?.images.first?.caption == draft.text)
    }

    @Test func completingEarlierSavePreservesLaterDraft() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let saved = CaptionDraft(text: "NORA7 first saved caption.", isFinal: false)
        let later = CaptionDraft(text: "NORA7 later unsaved caption.", isFinal: true)
        session.setCaptionDraft(saved, for: image.id)
        session.saveCaption(id: image.id, text: saved.text, final: saved.isFinal)
        session.setCaptionDraft(later, for: image.id)
        await session.editTask?.value
        #expect(session.errorMessage == nil)
        #expect(session.project?.images.first?.caption == saved.text)
        #expect(session.captionDraft(for: image) == later)
        #expect(session.unsavedCaptionCount == 1)
    }

    @Test func discardRestoresSavedValuesWithoutWritingAndReleaseClearsDrafts() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let sink = try SidecarSink(directory: project.imagesDirectory)
        let previous = try? Data(contentsOf: sink.captionURL(for: image.id))
        session.setCaptionDraft(CaptionDraft(text: "NORA7 unsaved.", isFinal: !image.isFinal), for: image.id)
        session.discardCaptionDraft(for: image)
        #expect(session.captionDraft(for: image) == CaptionDraft(text: image.caption, isFinal: image.isFinal))
        #expect(session.unsavedCaptionCount == 0)
        #expect((try? Data(contentsOf: sink.captionURL(for: image.id))) == previous)
        session.setCaptionDraft(CaptionDraft(text: "NORA7 another draft.", isFinal: true), for: image.id)
        await session.releaseProject()
        #expect(session.captionDrafts.isEmpty)
        #expect(session.project == nil)
    }

    @Test func invalidSaveKeepsDraftAndSavedCaption() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let draft = CaptionDraft(text: " \n", isFinal: true)
        session.setCaptionDraft(draft, for: image.id)
        session.saveCaption(id: image.id, text: draft.text, final: draft.isFinal)
        await session.editTask?.value
        #expect(session.errorMessage?.contains("Write a caption") == true)
        #expect(session.captionDraft(for: image) == draft)
        #expect(session.project?.images.first?.caption == image.caption)
    }

    @Test(arguments: [true, false])
    func discardOrUndoCannotMaskAnActualRecaptionResult(discard: Bool) async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        session.setCaptionDraft(CaptionDraft(text: "NORA7 temporary edit.", isFinal: true), for: image.id)
        if discard {
            session.discardCaptionDraft(for: image)
        } else {
            session.setCaptionDraft(CaptionDraft(text: image.caption, isFinal: image.isFinal), for: image.id)
        }
        #expect(session.captionDrafts[image.id] == nil)
        session.caption(only: [image.id], overwrite: true)
        await session.task?.value
        let updated = try #require(session.project?.images.first)
        #expect(session.errorMessage == nil)
        #expect(updated.caption != image.caption)
        #expect(session.captionDraft(for: updated) == CaptionDraft(text: updated.caption, isFinal: updated.isFinal))
        #expect(session.unsavedCaptionCount == 0)
    }

    @Test func closingWarningReflectsPendingDraftsWithoutDiscardingThem() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        #expect(session.captionDiscardWarning == nil)
        #expect(!session.needsCloseConfirmation)
        let draft = CaptionDraft(text: "NORA7 caption to keep.", isFinal: true)
        session.setCaptionDraft(draft, for: image.id)
        #expect(session.captionDiscardWarning?.contains("1 unsaved") == true)
        #expect(session.needsCloseConfirmation)
        #expect(!session.busy && !session.gpu.hasRunningPod && !session.gpu.isBusy)
        #expect(session.captionDraft(for: image) == draft)
        session.discardCaptionDraft(for: image)
        #expect(session.captionDiscardWarning == nil)
        #expect(!session.needsCloseConfirmation)
    }

    @Test func recaptionStashesPreviousCaptionAndUndoRestoresIt() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let originalCaption = "NORA7 seated by the wooden desk."
        session.saveCaption(id: image.id, text: originalCaption, final: false)
        await session.editTask?.value
        #expect(session.errorMessage == nil)

        session.recaption([image.id], replacingEdited: true)
        await session.task?.value
        let recaptioned = try #require(session.project?.images.first)
        #expect(session.errorMessage == nil)
        #expect(recaptioned.caption != originalCaption)
        #expect(session.recaptionBackups[image.id] == CaptionDraft(text: originalCaption, isFinal: false))
        #expect(session.canUndoRecaption(for: image.id))

        session.undoRecaption(for: image.id)
        await session.editTask?.value
        let restored = try #require(session.project?.images.first)
        let sink = try SidecarSink(directory: project.imagesDirectory)
        #expect(session.errorMessage == nil)
        #expect(restored.caption == originalCaption)
        #expect(!restored.isFinal)
        #expect(try String(contentsOf: sink.captionURL(for: image.id), encoding: .utf8) == originalCaption)
        #expect(session.recaptionBackups[image.id] == nil)
        #expect(!session.canUndoRecaption(for: image.id))
    }

    @Test func undoRecaptionRestoresFinalFlagWhenStashed() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let previous = CaptionDraft(text: "NORA7 standing near the doorway.", isFinal: true)
        session.recaptionBackups[image.id] = previous
        #expect(session.canUndoRecaption(for: image.id))

        session.undoRecaption(for: image.id)
        await session.editTask?.value
        let sink = try SidecarSink(directory: project.imagesDirectory)
        #expect(session.errorMessage == nil)
        #expect(session.project?.images.first?.caption == previous.text)
        #expect(session.project?.images.first?.isFinal == true)
        #expect(try await sink.record(image.id)?.isHumanFinal == true)
        #expect(session.recaptionBackups[image.id] == nil)
    }

    @Test(arguments: [false, true])
    func failedRecaptionUndoCanBeRetried(afterSidecarWrite: Bool) async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        let files = FileManager.default
        defer { try? files.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let previous = CaptionDraft(text: "NORA7 at a table.", isFinal: false)
        session.recaptionBackups[image.id] = previous
        try project.mediaState.save(in: project.directory)

        let blocked = afterSidecarWrite ? ProjectMediaState.url(in: project.directory) : project.imagesDirectory
        let held = project.directory.appendingPathComponent("held-destination")
        try files.moveItem(at: blocked, to: held)
        if afterSidecarWrite {
            try files.createDirectory(at: blocked, withIntermediateDirectories: false)
        } else {
            try Data().write(to: blocked)
        }
        session.undoRecaption(for: image.id)
        await session.editTask?.value
        #expect(session.errorMessage != nil)
        #expect(session.canUndoRecaption(for: image.id))

        try files.removeItem(at: blocked)
        try files.moveItem(at: held, to: blocked)
        session.undoRecaption(for: image.id)
        await session.editTask?.value
        let reopened = try await StudioProject.open(at: project.directory)
        #expect(session.errorMessage == nil)
        #expect(!session.canUndoRecaption(for: image.id))
        #expect(reopened.images.first?.caption == previous.text)
        #expect(reopened.mediaState.editedCaptions.contains(image.id))
    }

    @Test func undoSurvivesSkippedAndFailedRunsAndExpiresOnFullOverwrite() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        session.saveCaption(id: image.id, text: "NORA7 beside a tree.", final: false)
        await session.editTask?.value
        session.recaption([image.id], replacingEdited: true)
        await session.task?.value
        #expect(session.canUndoRecaption(for: image.id))

        session.caption(only: [image.id])
        await session.task?.value
        #expect(session.project?.images.first?.status == .skipped)
        #expect(session.canUndoRecaption(for: image.id))
        session.scenario = .failed
        session.recaption([image.id], replacingEdited: true)
        await session.task?.value
        #expect(session.project?.images.first?.status == .failed)
        #expect(session.canUndoRecaption(for: image.id))

        session.scenario = .success
        var concept = try #require(project.job.concepts.first)
        let oldTrigger = concept.trigger
        concept.trigger = "NORA9"
        try session.saveConcept(concept, replacing: oldTrigger)
        session.caption(overwrite: true)
        await session.task?.value
        #expect(session.project?.images.first?.caption.hasPrefix("NORA9") == true)
        #expect(!session.canUndoRecaption(for: image.id))
        session.undoRecaption(for: image.id)
        #expect(session.editTask == nil)
    }

    @Test func manualEditAndProjectChangeClearRecaptionBackup() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let first = try #require(project.images.first)
        let second = project.images[1]
        session.saveCaption(id: first.id, text: "NORA7 before recaption.", final: false)
        await session.editTask?.value
        session.recaption([first.id], replacingEdited: true)
        await session.task?.value
        #expect(session.canUndoRecaption(for: first.id))

        session.setCaptionDraft(CaptionDraft(text: "NORA7 manual edit.", isFinal: false), for: first.id)
        #expect(session.recaptionBackups[first.id] == nil)
        #expect(!session.canUndoRecaption(for: first.id))

        session.recaptionBackups[second.id] = CaptionDraft(text: "NORA7 older caption.", isFinal: false)
        await session.releaseProject()
        #expect(session.recaptionBackups.isEmpty)
    }

    @Test func aCaptionEditedByHandIsReplacedOnlyWhenThePersonChoosesIt() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let mine = project.images[0], models = project.images[1]
        session.saveCaption(id: mine.id, text: "NORA7 in my own words.", final: false)
        await session.editTask?.value
        session.caption(only: [models.id])
        await session.task?.value
        session.project?.images[1].caption = "NORA7 as it was."
        func caption(_ id: String) -> String? {
            session.project?.images.first { $0.id == id }?.caption
        }

        session.recaption([mine.id, models.id], note: "stop mentioning the earring")
        await session.task?.value
        #expect(caption(mine.id) == "NORA7 in my own words.")
        session.caption(overwrite: true)
        await session.task?.value
        #expect(caption(mine.id) == "NORA7 in my own words.")

        session.recaption([mine.id], replacingEdited: true)
        await session.task?.value
        #expect(session.errorMessage == nil)
        #expect(caption(mine.id) != "NORA7 in my own words.")
        #expect(session.recaptionBackups[mine.id]?.text == "NORA7 in my own words.")
    }

    @Test func recaptionWithBlankCaptionDoesNotStashBackup() async throws {
        let session = try await makeSession()
        let project = try #require(session.project)
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        session.project?.images[0].caption = "   "
        session.recaption([image.id], replacingEdited: true)
        await session.task?.value
        #expect(session.errorMessage == nil)
        #expect(session.recaptionBackups[image.id] == nil)
        #expect(!session.canUndoRecaption(for: image.id))
    }
}
