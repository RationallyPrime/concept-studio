import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

@MainActor
@Suite("Serverless parity and Multiple views", .serialized)
struct ServerlessParityAndMultipleViewsTests {
    private func prohibitActivation() {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func writePNG(to url: URL, width: Int = 64, height: Int = 64) throws {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else {
            throw StudioError.message("Could not build test PNG.")
        }
        try MediaEditor.png(image).write(to: url)
    }

    @Test func ltxServerlessSetupHidesPodCopyUntilPodIsRequiredOrRunning() async throws {
        prohibitActivation()
        let root = temporaryTestDirectory("ltx-setup-parity")
        let prefs = IsolatedDefaults()
        defer {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Street")
        scene.shots[0].renderModel = .ltx25
        let shot = scene.shots[0]
        let session = StudioSession(
            preferences: prefs.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.advancedUser = true

        // 1. Serverless-eligible LTX shot with no render pod omits pod rental warnings and Review Compute.
        let plan = ShotPlan(writtenShot: "Rain falls on the quiet street.")
        let serverless = ShotControls(
            content: ShotRequirementsView(
                session: session, project: project, shot: shot, plan: plan, requirements: ShotRequirements()
            ),
            size: CGSize(width: 480, height: 360)
        )
        try await serverless.requireText("LTX-2.5 distilled · Text to video")
        #expect(!serverless.containsText("Review Compute"))
        #expect(!serverless
            .containsText("Template access to LTX weights is unverified. Check the read secret before renting."))
        serverless.close()

        // 2. When the LTX shot needs a pod (local training checkpoint adapter), Review Compute appears.
        var unsupported = plan
        unsupported.routes = [ShotRoute(slug: "nora", method: .adapter)]
        let podOnly = ShotControls(
            content: ShotRequirementsView(
                session: session, project: project, shot: shot, plan: unsupported, requirements: ShotRequirements()
            ),
            size: CGSize(width: 480, height: 360)
        )
        defer { podOnly.close() }
        try await podOnly.requireText("Review Compute")
    }

    @Test func serverlessPostButtonStaysEnabledBesideTrainingPod() async throws {
        prohibitActivation()
        let root = temporaryTestDirectory("serverless-post-parity")
        let prefs = IsolatedDefaults()
        defer {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let session = makeTestSession(
            preferences: prefs.defaults,
            computeURL: root.appendingPathComponent("compute.json")
        )
        _ = try await connectComputePod(to: session)
        #expect(session.gpu.hasRunningPod)
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Scene")

        let controls = ShotControls(
            content: ServerlessPostButton(
                session: session, project: project, sceneID: scene.id,
                freeze: { throw CancellationError() }
            ),
            size: CGSize(width: 240, height: 80)
        )
        defer { controls.close() }
        try await controls.requireText("Review serverless…")
        let button = try #require(controls.find("Review serverless…", control: true))
        #expect(button.isAccessibilityEnabled?() == true)
    }

    @Test func refPackRoutesToServerlessWhileTrainingPodTrainsWithoutHoldingIdleStop() async throws {
        let root = temporaryTestDirectory("refpack-beside-training")
        let prefs = IsolatedDefaults()
        defer {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let session = makeTestSession(
            preferences: prefs.defaults,
            computeURL: root.appendingPathComponent("compute.json")
        )
        _ = try await connectComputePod(to: session)
        let gpu = session.gpu
        #expect(gpu.hasRunningPod)

        // When the pod is actively training, RefPack builds route to serverless instead of blocking.
        gpu.trainingState = "running"
        #expect(gpu.isTraining)
        #expect(!gpu.canBuildReferenceOnPod)
        #expect(gpu.refPackBuildUsesServerless)
        #expect(gpu.referenceAssetUnavailableReason == nil)

        // When the pod is busy or stopping, RefPack builds also route to serverless.
        gpu.trainingState = "idle"
        gpu.isBusy = true
        #expect(!gpu.canBuildReferenceOnPod)
        #expect(gpu.refPackBuildUsesServerless)
        gpu.isBusy = false
        gpu.isStopping = true
        #expect(!gpu.canBuildReferenceOnPod)
        #expect(gpu.refPackBuildUsesServerless)
        gpu.isStopping = false

        // When the pod is idle and explicitly advertises build-reference-asset, pod building stays available.
        gpu.updateServiceState([AgentService(
            name: GPUWorkspace.referenceAssetServiceName, state: "idle",
            groupAlive: false, available: true, supportsHFToken: true
        )])
        #expect(gpu.canBuildReferenceOnPod)
        #expect(!gpu.refPackBuildUsesServerless)
    }

    @Test func filmSetupHidesRunPodSignUpBonusOnceConnectedForFilmmaking() async throws {
        prohibitActivation()
        let root = temporaryTestDirectory("film-setup-signup")
        let prefs = IsolatedDefaults()
        defer {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let secrets = MemorySecretStore()
        let session = StudioSession(
            preferences: prefs.defaults,
            secrets: secrets,
            computeURL: root.appendingPathComponent("compute.json")
        )
        let setup = ShotControls(
            content: FilmSetupView(
                session: session,
                operation: .take(publish: false, long: false),
                route: .fl2va,
                transport: FilmAccountFixture()
            ),
            size: CGSize(width: 640, height: 620)
        )
        defer { setup.close() }

        try await setup.press("RunPod · Render and build RefPacks")
        try await setup.requireText("Sign up for RunPod")
        try await setup.requireText(RunPodProvider.signUpBonus)

        try secrets.save("rpa_connected_key", account: "runpod")
        session.configureGPU()
        try #require(await eventually { !setup.containsText("Sign up for RunPod") })
        #expect(!setup.containsText(RunPodProvider.signUpBonus))
        try await setup.requireText("Create an API key")
    }

    @Test func multipleViewsLabelAppearsOnExpressionSheetsAndTurnaroundsBeforeAndAfterReview() async throws {
        prohibitActivation()
        let root = temporaryTestDirectory("multiple-views-regression")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let amara = project.newAsset(name: "Amara", role: .character)
        try project.storeAsset(amara)

        let sheetFile = root.appendingPathComponent("expressions.png")
        let turnaroundFile = root.appendingPathComponent("turnaround.png")
        let frontFile = root.appendingPathComponent("front.png")
        let threeQuarterFile = root.appendingPathComponent("three-quarter.png")
        let profileFile = root.appendingPathComponent("profile.png")
        for url in [sheetFile, turnaroundFile, frontFile, threeQuarterFile, profileFile] {
            try writePNG(to: url)
        }
        try project.addPictures([sheetFile, frontFile], cuts: [:], to: amara.id)
        let savedAsset = try #require(project.assets.first)
        let sheetPicture = try #require(savedAsset.pictures.first { $0.name == "expressions.png" })
        let frontPicture = try #require(savedAsset.pictures.first { $0.name == "front.png" })

        // 1. Unapproved expression sheet (needsCut == true) still shows Multiple views instead of hiding it.
        let unapproved = ShotControls(
            content: CastPicturePrint(
                picture: sheetPicture, directory: root, role: .character, needsCut: true,
                canMoveEarlier: false, canMoveLater: true,
                onAI: { _ in }, onCrop: {}, onRecut: {}, onRevertToOriginal: {},
                onMoveEarlier: {}, onMoveLater: {}, onRemove: {},
                inspectFace: { _ in FaceInspection(faceCount: 4, angle: .unknown) }
            ),
            size: CGSize(width: 220, height: 260)
        )
        try await unapproved.requireText("Multiple views · Review")
        unapproved.close()

        // 2. Approved turnaround (needsCut == false) shows Multiple views directly.
        var approvedPicture = sheetPicture
        approvedPicture.originalApproved = true
        let approved = ShotControls(
            content: CastPicturePrint(
                picture: approvedPicture, directory: root, role: .character, needsCut: false,
                canMoveEarlier: false, canMoveLater: true,
                onAI: { _ in }, onCrop: {}, onRecut: {}, onRevertToOriginal: {},
                onMoveEarlier: {}, onMoveLater: {}, onRemove: {},
                inspectFace: { _ in FaceInspection(faceCount: 3, angle: .unknown) }
            ),
            size: CGSize(width: 220, height: 260)
        )
        try await approved.requireText("Multiple views")
        approved.close()

        // 3. Single-face portrait still shows Review picture before review and its detected angle after.
        let soloUnapproved = ShotControls(
            content: CastPicturePrint(
                picture: frontPicture, directory: root, role: .character, needsCut: true,
                canMoveEarlier: true, canMoveLater: false,
                onAI: { _ in }, onCrop: {}, onRecut: {}, onRevertToOriginal: {},
                onMoveEarlier: {}, onMoveLater: {}, onRemove: {},
                inspectFace: { _ in FaceInspection(faceCount: 1, angle: .front) }
            ),
            size: CGSize(width: 220, height: 260)
        )
        try await soloUnapproved.requireText("Review picture")
        soloUnapproved.close()

        // 4. Visual prep audit counts angles strictly from solo portraits and emits no multi-face warning.
        let audit = RefPackVisualPrepAudit.inspect(
            [sheetFile, turnaroundFile, frontFile, threeQuarterFile, profileFile],
            role: .character,
            inspectFace: { url in
                switch url.lastPathComponent {
                case "expressions.png": FaceInspection(faceCount: 4, angle: .unknown)
                case "turnaround.png": FaceInspection(faceCount: 3, angle: .unknown)
                case "front.png": FaceInspection(faceCount: 1, angle: .front)
                case "three-quarter.png": FaceInspection(faceCount: 1, angle: .threeQuarter)
                default: FaceInspection(faceCount: 1, angle: .profile)
                }
            }
        )
        #expect(audit.warnings.isEmpty)
        #expect(audit.angleSpread.front == 1)
        #expect(audit.angleSpread.threeQuarter == 1)
        #expect(audit.angleSpread.profile == 1)
    }
}
