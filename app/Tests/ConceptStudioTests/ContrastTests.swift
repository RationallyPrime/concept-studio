import AppKit
@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

private struct RGBAColor {
    let r: Double
    let g: Double
    let b: Double
    let a: Double

    static let white = Self(r: 1, g: 1, b: 1, a: 1)

    static func resolve(_ color: Color, appearance name: NSAppearance.Name) throws -> Self {
        let appearance = try #require(NSAppearance(named: name))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB)
        }
        let srgb = try #require(resolved)
        return Self(
            r: Double(srgb.redComponent),
            g: Double(srgb.greenComponent),
            b: Double(srgb.blueComponent),
            a: Double(srgb.alphaComponent)
        )
    }

    func composited(over background: Self) -> Self {
        Self(
            r: r * a + background.r * (1 - a),
            g: g * a + background.g * (1 - a),
            b: b * a + background.b * (1 - a),
            a: 1
        )
    }

    var relativeLuminance: Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    func contrastRatio(against background: Self) -> Double {
        let fg = composited(over: background)
        let l1 = max(fg.relativeLuminance, background.relativeLuminance)
        let l2 = min(fg.relativeLuminance, background.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

@Suite("WCAG contrast and GPU run-cost estimates")
@MainActor
struct ContrastTests {
    @Test func primaryButtonDeveloperOrangePassesWCAGAAWithWhiteText() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let button = try RGBAColor.resolve(InstantPrint.developerButton, appearance: appearance)
            let ratio = RGBAColor.white.contrastRatio(against: button)
            #expect(ratio >= 4.5, "developerButton contrast \(ratio) in \(appearance.rawValue) must be >= 4.5")
            #expect(ratio >= 5.0)

            let actionTint = try RGBAColor.resolve(StudioStyle.actionTint, appearance: appearance)
            #expect(RGBAColor.white.contrastRatio(against: actionTint) >= 4.5)
        }

        let vibrant = try RGBAColor.resolve(InstantPrint.developer, appearance: .aqua)
        #expect(abs(vibrant.r - 0.973) < 0.005)
        #expect(abs(vibrant.g - 0.388) < 0.005)
        #expect(abs(vibrant.b - 0.098) < 0.005)
    }

    @Test func textTokensPassWCAGOnTheGround() throws {
        // The ground stays light in dark mode and pins the light scheme for what sits on it
        // (`instantPrintGround()`), so its text always resolves in the light appearance.
        let ground = try RGBAColor.resolve(InstantPrint.ground, appearance: .darkAqua)
        let supporting = try RGBAColor.resolve(StudioStyle.supportingText, appearance: .aqua)
        let accent = try RGBAColor.resolve(StudioStyle.accent, appearance: .aqua)
        #expect(supporting.contrastRatio(against: ground) >= 7.0)
        #expect(accent.contrastRatio(against: ground) >= 7.0)

        let paper = try RGBAColor.resolve(InstantPrint.paper, appearance: .aqua)
        let supportingOnPaper = try RGBAColor.resolve(StudioStyle.supportingText, appearance: .aqua)
        let ink = try RGBAColor.resolve(InstantPrint.ink, appearance: .aqua)
        let inkSecondary = try RGBAColor.resolve(InstantPrint.inkSecondary, appearance: .aqua)
        #expect(supportingOnPaper.contrastRatio(against: paper) >= 7.0)
        #expect(ink.contrastRatio(against: paper) >= 7.0)
        #expect(inkSecondary.contrastRatio(against: paper) >= 4.5)
    }

    @Test func frameChromeAndPaperStateChipsMeetContrastTargets() throws {
        let frame = try RGBAColor.resolve(InstantPrint.frame, appearance: .darkAqua)
        let frameText = try RGBAColor.resolve(InstantPrint.frameText, appearance: .darkAqua)
        let frameItem = try RGBAColor.resolve(InstantPrint.frameItem, appearance: .darkAqua)
        let frameMuted = try RGBAColor.resolve(InstantPrint.frameMuted, appearance: .darkAqua)
        #expect(frameText.contrastRatio(against: frame) >= 7.0)
        #expect(frameItem.contrastRatio(against: frame) >= 7.0)
        #expect(frameMuted.contrastRatio(against: frame) >= 4.5)

        let chip = try RGBAColor.resolve(InstantPrint.chip, appearance: .aqua)
        let chipText = try RGBAColor.resolve(InstantPrint.chipText, appearance: .aqua)
        #expect(chipText.contrastRatio(against: chip) >= 4.5)

        let attention = try RGBAColor.resolve(InstantPrint.attention, appearance: .aqua)
        let attentionText = try RGBAColor.resolve(InstantPrint.attentionText, appearance: .aqua)
        #expect(attentionText.contrastRatio(against: attention) >= 4.5)
    }

    @Test func chatGPTSignInButtonIsLegibleAndVisibleInLightAndDark() throws {
        let lightButton = try RGBAColor.resolve(ChatGPTSignInButtonStyle.lightBackground, appearance: .aqua)
        #expect(RGBAColor.white.contrastRatio(against: lightButton) >= 4.5)

        let darkButton = try RGBAColor.resolve(ChatGPTSignInButtonStyle.darkBackground, appearance: .darkAqua)
        #expect(RGBAColor.white.contrastRatio(against: darkButton) >= 4.5)

        let darkCanvas = try RGBAColor.resolve(StudioStyle.canvas, appearance: .darkAqua)
        let darkBorder = try RGBAColor.resolve(ChatGPTSignInButtonStyle.darkBorder, appearance: .darkAqua)
        let renderedBorder = darkBorder.composited(over: darkButton)
        #expect(renderedBorder.contrastRatio(against: darkCanvas) >= 3.0)
        #expect(renderedBorder.contrastRatio(against: darkButton) >= 3.0)
    }

    @Test func measuredRunCostEstimateShowsOnlyForMeasuredVerifiedRecipes() throws {
        let workspace = GPUWorkspace(demoMode: true)
        let measured = [
            "Qwen/Qwen-Image-2.1",
            "Comfy-Org/MiniMax-H3",
            "Lightricks/LTX-2.3",
            "Lightricks/LTX-2.5",
        ]
        for model in measured {
            workspace.chooseTrainingModel(model)
            let estimate = try #require(
                MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: 2.0, itemCount: 24)
            )
            #expect(estimate.lowUSD > 0 && estimate.highUSD >= estimate.lowUSD)
            #expect(estimate.summary.contains("excludes setup, class-image generation and storage"))
        }

        workspace.chooseTrainingModel("Qwen/Qwen-Image-2.1")
        #expect(MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: 2.0, itemCount: 0) == nil)
        #expect(MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: 0, itemCount: 24) == nil)

        workspace.rentsCaptionServer = true
        #expect(MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: 2.0, itemCount: 24) == nil)
        workspace.rentsCaptionServer = false

        for unmeasured in ["black-forest-labs/FLUX.1-dev", "Tongyi-MAI/Z-Image", "krea/Krea-2-Raw"] {
            workspace.chooseTrainingModel(unmeasured)
            #expect(MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: 2.0, itemCount: 24) == nil)
        }

        workspace.baseModel = "custom/unlisted-model"
        #expect(MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: 2.0, itemCount: 24) == nil)
    }

    @Test(arguments: [false, true])
    func rentalEstimatePricesSubmittedQwenSteps(regularization: Bool) throws {
        let workspace = GPUWorkspace(demoMode: true)
        workspace.chooseTrainingModel("Qwen/Qwen-Image-2.1")
        workspace.regularizationOn = regularization
        let estimate = try #require(MeasuredRunCostEstimate.estimate(for: workspace, hourlyRate: 2, itemCount: 24))
        let steps = regularization ? 19200 : 9600
        #expect(workspace.trainerSteps(items: 24) == steps)
        #expect(abs(estimate.lowUSD - Double(steps) * 0.38 * 2 / 3600) < 0.00001)
        #expect(abs(estimate.highUSD - Double(steps) * 0.62 * 2 / 3600) < 0.00001)
    }
}
