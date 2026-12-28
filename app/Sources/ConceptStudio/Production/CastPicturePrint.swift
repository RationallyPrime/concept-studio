import ShotsMedia
import SwiftUI

struct CastPicturePrint: View {
    let picture: ProductionPicture
    let directory: URL
    let role: ReferenceAssetRole
    let needsCut: Bool
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let onAI: (URL) -> Void
    let onCrop: () -> Void
    let onRecut: () -> Void
    let onRevertToOriginal: () -> Void
    let onMoveEarlier: () -> Void
    let onMoveLater: () -> Void
    let onRemove: () -> Void
    var inspectFace: @Sendable (URL) -> FaceInspection = ReferenceFaceAudit.inspect(for:)

    @State private var estimate: ReferenceVisualEstimate?
    @State private var face: FaceInspection?
    @State private var note = ""
    @State private var details = false
    @State private var showingOriginal = false

    private var hasCut: Bool {
        picture.approvedCut != nil
    }

    var body: some View {
        let displayURL = try? picture.source(in: directory, useCut: !showingOriginal)
        let activeURL = try? picture.source(in: directory)
        return PrintPanel(padding: 6) {
            VStack(alignment: .leading, spacing: 5) {
                if let displayURL {
                    PhotoView(url: displayURL, fill: !multipleViews)
                        .frame(height: 168).clipped()
                        .id(displayURL).pictureMark(try? picture.source(in: directory, useCut: false))
                }
                HStack(spacing: 4) {
                    Text(picture.name).font(.caption.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    if hasCut {
                        Button(showingOriginal ? "Original" : "On white") {
                            showingOriginal.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Toggle original vs. approved white cutout")
                    }
                }
                Button { details = true } label: {
                    let issue = !note.isEmpty
                    Text(issue ? "Needs attention" : statusChipLabel)
                        .font(.caption).foregroundStyle(issue ? InstantPrint.attentionText : InstantPrint.chipText)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(
                            issue ? InstantPrint.attention : InstantPrint.chip,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                }
                .buttonStyle(.plain)
                .help("Picture details, cutout, and actions")
                .popover(isPresented: $details) { popoverContent }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .contextMenu { actionMenu }
        .task(id: activeURL) {
            face = nil
            guard let activeURL else { note = "Picture missing. Add its original file."; return }
            do {
                let size = try await MediaViewerFileInfo.read(activeURL)
                estimate = ReferenceTokenCalculator.estimateStill(width: size.width, height: size.height)
                if role == .character {
                    let inspect = inspectFace
                    let inspected = await Task.detached(priority: .utility) {
                        inspect(activeURL)
                    }.value
                    guard !Task.isCancelled else { return }
                    face = inspected
                }
                note = ""
            } catch {
                note = "Picture cannot be read. Add a readable copy."
            }
        }
    }

    private var multipleViews: Bool {
        role == .character && (face?.faceCount ?? 0) > 1
    }

    private var statusChipLabel: String {
        if multipleViews { return needsCut ? "Multiple views · Review" : "Multiple views" }
        if needsCut { return "Review picture" }
        if role == .character, let face, face.angle != .unknown { return face.angle.title }
        if picture.originalApproved == true { return "Original approved" }
        return "Ready"
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(picture.name).font(.headline)
            let originalLabel = picture.originalApproved == true ? "Original approved" : "Original picture"
            Text(hasCut ? "Approved on white" : originalLabel)
                .font(.callout).foregroundStyle(.secondary)
            if multipleViews {
                Text("Multiple views · angles are counted from individual portraits")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let estimate {
                Text("Estimated RefPack \(estimate.refPackTokens) tokens")
                    .font(.caption).monospacedDigit()
            }
            if !note.isEmpty { Text(note).font(.callout) }
            Divider()
            if hasCut {
                Button(showingOriginal ? "Show approved white cutout" : "Preview original picture") {
                    showingOriginal.toggle()
                }
            }
            pictureAction
            Button("Crop picture…") {
                details = false
                onCrop()
            }
            if role.supportsWhiteCut {
                Button(hasCut ? "Re-cut onto white…" : "Cut onto white…") {
                    details = false
                    onRecut()
                }
                if needsCut {
                    Button("Use original") { details = false; onRevertToOriginal() }
                }
                if hasCut {
                    Button("Revert to original") {
                        details = false
                        showingOriginal = false
                        onRevertToOriginal()
                    }
                }
            }
            if canMoveEarlier || canMoveLater {
                HStack(spacing: 8) {
                    if canMoveEarlier {
                        Button("Move earlier") { details = false; onMoveEarlier() }
                    }
                    if canMoveLater {
                        Button("Move later") { details = false; onMoveLater() }
                    }
                }
            }
            Divider()
            Button("Remove picture", role: .destructive) {
                details = false
                onRemove()
            }
        }
        .padding(12).frame(width: 260, alignment: .leading)
    }

    @ViewBuilder private var pictureAction: some View {
        if let url = try? picture.source(in: directory, useCut: !showingOriginal) {
            Button("Make or edit with AI…") { details = false; onAI(url) }
        }
    }

    @ViewBuilder private var actionMenu: some View {
        if hasCut {
            Button(showingOriginal ? "Show on white" : "Show original") { showingOriginal.toggle() }
        }
        pictureAction
        Button("Crop picture…") { onCrop() }
        if role.supportsWhiteCut {
            Button(hasCut ? "Re-cut onto white…" : "Cut onto white…") { onRecut() }
            if needsCut { Button("Use original") { onRevertToOriginal() } }
            if hasCut { Button("Revert to original") { showingOriginal = false; onRevertToOriginal() } }
        }
        if canMoveEarlier { Button("Move earlier") { onMoveEarlier() } }
        if canMoveLater { Button("Move later") { onMoveLater() } }
        Divider()
        Button("Remove picture", role: .destructive) { onRemove() }
    }
}
