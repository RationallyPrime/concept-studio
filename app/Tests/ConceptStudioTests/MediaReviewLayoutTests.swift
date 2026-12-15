import AppKit
@testable import ConceptStudio
import Testing

@Suite("crop preview geometry")
struct CropPreviewGeometryTests {
    @Test func landscapeCropUsesImageBoundsRatherThanLetterbox() {
        let geometry = CropPreviewGeometry(
            imageSize: CGSize(width: 400, height: 200), availableSize: CGSize(width: 300, height: 300),
            crop: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        )
        #expect(geometry.imageRect == CGRect(x: 0, y: 75, width: 300, height: 150))
        #expect(geometry.cropRect == CGRect(x: 75, y: 112.5, width: 150, height: 75))
    }

    @Test func portraitCropUsesTopLeftCoordinatesInsideFittedImage() {
        let geometry = CropPreviewGeometry(
            imageSize: CGSize(width: 200, height: 400), availableSize: CGSize(width: 600, height: 300),
            crop: CGRect(x: 0.2, y: 0.3, width: 0.6, height: 0.4)
        )
        #expect(geometry.imageRect == CGRect(x: 225, y: 0, width: 150, height: 300))
        #expect(geometry.cropRect == CGRect(x: 255, y: 90, width: 90, height: 120))
    }

    @Test func dimmingCoversAllFourExcludedEdgesButNotKeptPixelsOrLetterbox() {
        let geometry = CropPreviewGeometry(
            imageSize: CGSize(width: 400, height: 200), availableSize: CGSize(width: 300, height: 300),
            crop: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        )
        let mask = geometry.excludedPixels
        for point in [
            CGPoint(x: 25, y: 150),
            CGPoint(x: 275, y: 150),
            CGPoint(x: 150, y: 90),
            CGPoint(x: 150, y: 210),
        ] {
            #expect(mask.contains(point, eoFill: true))
        }
        #expect(!mask.contains(CGPoint(x: 150, y: 150), eoFill: true))
        #expect(!mask.contains(CGPoint(x: 150, y: 25), eoFill: true))
        #expect(!mask.contains(CGPoint(x: 150, y: 275), eoFill: true))
    }

    @Test func wholeImageKeepsAllFourEdgesAndDimsNoImagePixels() {
        let geometry = CropPreviewGeometry(
            imageSize: CGSize(width: 200, height: 400), availableSize: CGSize(width: 600, height: 300),
            crop: CGRect(x: 0, y: 0, width: 1, height: 1)
        )
        #expect(geometry.cropRect == geometry.imageRect)
        #expect(!geometry.excludedPixels.contains(CGPoint(x: 300, y: 150), eoFill: true))
    }

    @Test func previewFractionsMatchActualApprovedCrop() throws {
        let image = try MediaFixtures.image(width: 80, height: 60)
        let rectangle = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let approved = try MediaEditor.orientedImage(MediaEditor.cropped(MediaEditor.png(image), rectangle: rectangle))
        let geometry = CropPreviewGeometry(
            imageSize: CGSize(width: image.width, height: image.height),
            availableSize: CGSize(width: 648, height: 300), crop: rectangle
        )
        #expect(geometry.cropRect.width / geometry.imageRect.width == CGFloat(approved.width) / CGFloat(image.width))
        #expect(geometry.cropRect.height / geometry.imageRect
            .height == CGFloat(approved.height) / CGFloat(image.height))
    }
}
