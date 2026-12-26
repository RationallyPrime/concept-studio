import AVKit
import PrevisCore
import ShotsMedia
import SwiftUI

/// The whole film, every scene's cut in story order, to watch and to export as one movie.
struct FilmSheet: View {
    let session: StudioSession
    let project: ProductionProject
    @Environment(\.dismiss) private var dismiss
    @State private var film: FilmCut?
    @State private var failure: String?
    @State private var player = AVPlayer()
    @State private var time = CMTime.zero
    @State private var playing = false
    @State private var codec = SceneCodec.h264
    @State private var target = LoudnessTarget.noChange
    @State private var speaks = false
    @State private var writing: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var delivered: URL?
    @AppStorage("ConceptStudio.exportSubtitles") private var includesSubtitles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name).font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
                    if let detail { Text(detail).font(.callout).foregroundStyle(InstantPrint.inkSecondary) }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(writing != nil)
            }.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    SceneCutViewer(
                        cut: film?.cut, player: player, takeNumbers: [:], noun: "film", time: $time, playing: $playing
                    )
                    if let film { scenes(film) }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(InstantPrint.frameText).padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(InstantPrint.frame)
                .environment(\.colorScheme, .dark)
                ScrollView { export.padding(18).frame(maxWidth: .infinity, alignment: .leading) }.frame(width: 290)
            }
        }
        .foregroundStyle(InstantPrint.ink).frame(width: 940, height: 620)
        .background(InstantPrint.paper).environment(\.colorScheme, .light)
        .interactiveDismissDisabled(writing != nil)
        .task { await load() }
        .onDisappear { writing?.cancel(); player.pause() }
    }

    private var detail: String? {
        guard let film else { return nil }
        let count = film.sections.count
        return "\(count) \(count == 1 ? "scene" : "scenes")"
            + (SceneRowSummary.durationLabel(seconds: film.cut.duration.seconds).map { " · " + $0 } ?? "")
    }

    private func scenes(_ film: FilmCut) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(film.sections) { section in
                    let current = film.section(at: time)?.id == section.id
                    Button {
                        player.seek(to: section.start, toleranceBefore: .zero, toleranceAfter: .zero)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(section.number). \(section.scene.name)").fontWeight(.semibold).lineLimit(1)
                            Text(SceneCutViewer.timestamp(section.start)).font(.caption).monospacedDigit()
                                .foregroundStyle(InstantPrint.frameMuted)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7).frame(minWidth: 90, alignment: .leading)
                        .background(
                            current ? InstantPrint.selectedStep : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                    }.buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
                        .help("Go to \(section.scene.name)")
                }
            }
        }.fixedSize(horizontal: false, vertical: true).accessibilityLabel("Scenes in the film")
    }

    private var export: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export").font(.headline)
            if let failure {
                Text(failure).foregroundStyle(InstantPrint.attentionText).fixedSize(horizontal: false, vertical: true)
            } else if let film {
                notices(film)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Format").font(.callout.weight(.semibold))
                    Picker("Format", selection: $codec) {
                        Text("H.264, to watch and share").tag(SceneCodec.h264)
                        Text("ProRes 422, to edit further").tag(SceneCodec.proRes)
                    }
                    Text("Loudness").font(.callout.weight(.semibold))
                    Picker("Loudness", selection: $target) {
                        ForEach(LoudnessTarget.allCases, id: \.self) {
                            Text($0 == .noChange ? "As set in each scene" : $0.rawValue).tag($0)
                        }
                    }
                    Text(verbatim: picture(film))
                        .font(.callout).monospacedDigit().foregroundStyle(InstantPrint.inkSecondary)
                    if speaks { Toggle("Subtitles as an .srt file", isOn: $includesSubtitles) }
                }.pickerStyle(.menu).labelsHidden().disabled(writing != nil)
                action(film)
            } else {
                HStack { ProgressView().controlSize(.small); Text("Joining the scenes…") }
            }
        }
    }

    @ViewBuilder private func action(_ film: FilmCut) -> some View {
        if writing != nil {
            ProgressView(value: progress) { Text("Exporting on this Mac…").font(.callout) }
            Button("Cancel export") { writing?.cancel() }
        } else {
            Button("Export film…") { write(film) }
                .buttonStyle(PrintButtonStyle(kind: .primary))
                .disabled(film.sections.isEmpty || !film.missing.isEmpty)
        }
        if let delivered, writing == nil {
            Divider()
            DeliveredFileActions(url: delivered)
        }
    }

    @ViewBuilder private func notices(_ film: FilmCut) -> some View {
        if film.sections.isEmpty {
            Text("Add shots to a scene in Edit, and the film plays them here in story order.")
                .fixedSize(horizontal: false, vertical: true)
        }
        notice("These shots need a chosen take before the film can be exported.", film.missing)
        notice("These scenes are not in the film.", film.leftOut.map { "\($0.name): \($0.reason)" })
        notice("These shots will play without the finish you asked for.", film.cut.missingFinishes)
        notice(
            "These scenes have another shape than the film and play with black bars.",
            film.sections.filter(\.barred).map(\.scene.name)
        )
    }

    @ViewBuilder private func notice(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                ForEach(Array(items.enumerated()), id: \.offset) { Text($0.element).font(.callout) }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func picture(_ film: FilmCut) -> String {
        let rate = Int((1 / film.cut.frameDuration.seconds).rounded())
        return "\(Int(film.cut.size.width)) × \(Int(film.cut.size.height)) · \(rate) fps"
    }

    private func load() async {
        do {
            let film = try await project.resolveFilm()
            try Task.checkCancellation()
            speaks = try !SceneSubtitles(film.cut, lines: project.spokenLines(in: film)).cues.isEmpty
            if !film.sections.isEmpty {
                let item = try await SceneMovie.playerItem(film.cut)
                try Task.checkCancellation()
                player.replaceCurrentItem(with: item)
            }
            // The player isn't observed, so the controls see its movie only if it is there before they are drawn.
            self.film = film
        } catch {
            if !Task.isCancelled { failure = StudioSession.describe(error) }
        }
    }

    private func write(_ film: FilmCut) {
        guard writing == nil, let folder = ProjectAccess.chooseFolder(prompt: "Export here") else { return }
        player.pause()
        delivered = nil
        progress = 0
        writing = Task {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer {
                if accessed { folder.stopAccessingSecurityScopedResource() }
                writing = nil
            }
            do {
                delivered = try await project.export(
                    film, codec: codec, target: target, subtitles: speaks && includesSubtitles, to: folder
                ) { value in
                    Task { @MainActor in progress = max(progress, value) }
                }
                session.telemetry.record(.sceneExported(outcome: .succeeded))
            } catch {
                session.telemetry.record(.sceneExported(outcome: Task.isCancelled ? .cancelled : .failed))
                guard !Task.isCancelled else { return }
                DevTrace.shared.failure("film export", error)
                failure = StudioSession.describe(error)
            }
        }
    }
}

extension SceneCut {
    /// Placements that will play without a finish the edit asks for.
    var missingFinishes: [String] {
        placements.compactMap { item in
            item.url == nil ? nil : item.missingFinish.map { "\(item.name): \($0)" }
        }
    }
}
