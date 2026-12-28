import ConceptCore
import PrevisCore
import SwiftUI

struct ProductionHome: View {
    let session: StudioSession
    var review: ((ShotReviewSelection) -> Void)?
    @State private var summary = ProductionHomeSummary()
    @State private var expanded = false
    @State private var refreshID = 0
    @State private var previewing = false
    @State private var playingFilm = false
    @State private var triggers: [String] = []

    var body: some View {
        if let project = session.production {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(project.name).font(.system(size: 24, weight: .bold)).accessibilityAddTraits(.isHeader)
                            Text("Everything in Cast & World is shared by every scene in this project.")
                                .font(.system(size: 14)).foregroundStyle(StudioStyle.supportingText)
                            FilmDefaultsRow(session: session, project: project).padding(.top, 6)
                        }
                        if project.scenes.isEmpty {
                            StudioSection(title: "Start this production") {
                                link("Set up Cast & World") { session.selectCast() }
                                link("Start a scene") { session.showingNewScene = true }
                            }
                            // Scenes that cannot be read are still listed, with their reasons.
                            if !project.brokenScenes.isEmpty { scenes(project) }
                        } else {
                            HStack(alignment: .top, spacing: 26) {
                                if let result = summary.newest {
                                    resultPrint(result)
                                        .frame(width: max(200, min(438, (geometry.size.width - 64) * 0.42)))
                                }
                                if !summary.waiting.isEmpty { waiting(project) }
                            }
                            if summary.unreadableTakes > 0 {
                                Text(ProductionProject.unreadableTakesNotice(summary.unreadableTakes))
                                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                            }
                            scenes(project)
                        }
                    }
                    .padding(.horizontal, 32).padding(.vertical, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }.instantPrintGround()
            }
            .task(id: refreshID) {
                do {
                    let updated = try await ProductionHomeSummary.load(project, defaults: session.preferences)
                    if !Task.isCancelled {
                        summary = updated
                        triggers = Set(project.assets.compactMap(\.adapterID)).flatMap {
                            (try? session.adapterLibrary.triggers(for: $0)) ?? []
                        }
                    }
                } catch { if !Task.isCancelled { session.errorMessage = StudioSession.describe(error) } }
            }
            .task(id: summary.nextReminder) {
                guard let date = summary.nextReminder else { return }
                try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
                if !Task.isCancelled { refreshID += 1 }
            }
            .onChange(of: project.id) { summary = .init(); expanded = false; refreshID += 1 }
            .onChange(of: project.scenes) { refreshID += 1 }
            .onChange(of: project.assets) { refreshID += 1 }
            .onChange(of: session.compute.jobs.records) { refreshID += 1 }
            .onChange(of: session.outsideEdits) { refreshID += 1 }
            .preference(key: ShotPrimaryAction.self, value: primary(project))
        }
    }

    private func resultPrint(_ result: ProductionHomeSummary.Result) -> some View {
        PrintPanel(padding: 8) {
            VStack(alignment: .leading, spacing: 8) {
                Button { previewing = true } label: {
                    Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                        .overlay { PhotoView(url: result.url, fill: true) }.clipped()
                        .overlay(alignment: .bottomLeading) {
                            Text(result.label).font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white).padding(.vertical, 4).padding(.horizontal, 7)
                                .background(InstantPrint.ink.opacity(0.84), in: RoundedRectangle(cornerRadius: 3))
                                .padding(8)
                        }
                }.buttonStyle(.plain).accessibilityLabel("Preview \(result.label)")
                Button { session.openScene(result.scene.id, shotID: result.shot.id) } label: {
                    TriggerCaption(text: result.caption, triggers: triggers, size: 13, lineLimit: 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain).help("Open \(result.shot.name)")
            }
        }
        .sheet(isPresented: $previewing) {
            VStack(alignment: .trailing, spacing: 8) {
                TrainingTargetPreview(url: result.url).frame(minWidth: 500, minHeight: 300)
                Button("Done") { previewing = false }.keyboardShortcut(.cancelAction)
            }.padding()
        }
    }

    private func waiting(_ project: ProductionProject) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Waiting on you").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            let items = summary.waiting.prefix(expanded ? summary.waiting.count : 3)
            ForEach(Array(items.enumerated()), id: \.element.key) { index, item in
                Divider()
                HStack(alignment: .top, spacing: 10) {
                    Text("\(index + 1)").font(.system(size: 13, weight: .bold))
                        .foregroundStyle(StudioStyle.supportingText).frame(width: 16, alignment: .leading)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.area).font(.system(size: 12)).foregroundStyle(StudioStyle.supportingText)
                        Text(item.title).font(.system(size: 14, weight: .semibold))
                        Text(item.reason).font(.system(size: 13)).foregroundStyle(StudioStyle.supportingText)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    link(item.link) { perform(item.action, in: project) }
                    Menu {
                        if let keep = item.keep {
                            Button(keep) { item.hide(in: session.preferences); refreshID += 1 }
                        }
                        Menu("Remind me later") {
                            Button("In one hour") { postpone(item, seconds: 3600) }
                            Button("In 24 hours") { postpone(item, seconds: 86400) }
                        }
                        Button("Dismiss") { item.hide(in: session.preferences); refreshID += 1 }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Options for \(item.title)")
                }
            }
            if summary.waiting.count > 3 {
                link(expanded ? "Show fewer" : "Show all \(summary.waiting.count) decisions") { expanded.toggle() }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func postpone(_ item: ProductionHomeSummary.Waiting, seconds: TimeInterval) {
        item.hide(in: session.preferences, until: Date().addingTimeInterval(seconds))
        refreshID += 1
    }

    private func scenes(_ project: ProductionProject) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("Scenes").font(.system(size: 15, weight: .bold))
                Text("· \(project.scenes.count) in \(project.name)").foregroundStyle(StudioStyle.supportingText)
                Spacer()
                if summary.scenes.values.contains(where: { !$0.movies.isEmpty }) {
                    link("Play film") { playingFilm = true }.padding(.trailing, 12)
                }
                if !session.screenplay.isPresent, project.isWritable {
                    link("Add screenplay…") { session.chooseScreenplay() }.padding(.trailing, 12)
                }
                link("New scene…") { session.showingNewScene = true }
            }
            .sheet(isPresented: $playingFilm) { FilmSheet(session: session, project: project) }
            ForEach(Array(project.scenes.enumerated()), id: \.element.id) { index, scene in
                let row = summary.scenes[scene.id]
                Divider()
                HStack(spacing: 14) {
                    Text("\(index + 1)").font(.system(size: 14, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(StudioStyle.supportingText).frame(width: 22, alignment: .trailing)
                        .accessibilityLabel("Scene \(index + 1)")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(scene.name).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        if let row {
                            Text(row.facts.detail).font(.system(size: 12.5)).foregroundStyle(StudioStyle.supportingText)
                        }
                    }.frame(width: 156, alignment: .leading)
                    ScrollView(.horizontal) {
                        HStack(spacing: 5) {
                            ForEach(scene.shots) { shot in
                                Button { session.openScene(scene.id, shotID: shot.id) } label: {
                                    Group {
                                        if let url = row?.movies[shot.id] {
                                            PhotoView(url: url, fill: true)
                                        } else {
                                            Rectangle().strokeBorder(.secondary, style: .init(lineWidth: 1, dash: [3]))
                                        }
                                    }.frame(width: 86, height: 54).clipped()
                                }.buttonStyle(.plain).help(shot.name).accessibilityLabel("Open \(shot.name)")
                            }
                        }
                    }
                    let storyboard = row?.facts.storyboard ?? true
                    link(storyboard ? "Plan shots" : "Open") { session.openScene(scene.id, edit: !storyboard) }
                    if project.scenes.count > 1 { SceneOrderMenu(session: session, project: project, index: index) }
                }.padding(.vertical, 3)
            }
            // Broken scenes are listed with their reason and no way in: they stay as they are on disk.
            ForEach(project.brokenScenes) { broken in
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    Text(broken.id).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    Text("Read-only. \(broken.reason)").font(.system(size: 12.5))
                        .foregroundStyle(StudioStyle.supportingText)
                }.padding(.vertical, 3).accessibilityElement(children: .combine)
            }
        }
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).underline().font(.system(size: 13, weight: .semibold)) }
            .buttonStyle(.plain).foregroundStyle(StudioStyle.accent)
    }

    private func primary(_ project: ProductionProject) -> ShotPrimaryAction.Action {
        if let first = summary.waiting.first {
            return .init(title: first.link) { perform(first.action, in: project) }
        }
        if let scene = session.selectedSceneID ?? project.scenes.first?.id {
            return .init(title: "Resume Shots") { session.openScene(scene) }
        }
        return .init(title: "Start a scene") { session.showingNewScene = true }
    }

    private func perform(_ action: ProductionHomeSummary.Action, in project: ProductionProject) {
        switch action {
        case let .failure(scene, shot):
            session.openScene(scene, shotID: shot)
            if session.showsSteps(for: shot, in: scene) { session.showShotStep(.takes) }
        case let .review(scene, shot, takes, selected):
            if let review {
                review(.init(
                    project: project,
                    scene: scene,
                    shot: shot,
                    takes: takes,
                    selected: selected,
                    readOnly: !project.isSceneWritable(scene.id)
                ) { _ in
                    refreshID += 1
                })
                ShotTakeVisits.record(
                    takes.filter { $0.id == selected },
                    projectID: project.id,
                    sceneID: scene.id,
                    shotID: shot.id,
                    defaults: session.preferences
                )
                refreshID += 1
            } else { session.openScene(scene.id, shotID: shot.id) }
        }
    }
}
