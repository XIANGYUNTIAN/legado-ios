import SwiftUI

/// 有声书播放页（bookSourceType == 1）。
///
/// 与视频页一样由书架 / 详情页 push 进来，不自带 NavigationStack。
/// 播放本身在 AudioSession 单例里：离开本页继续后台播放，底栏上方出现迷你条。
struct AudioPlayerView: View {
    let book: Book
    let source: BookSource

    @StateObject private var session = AudioSession.shared
    @State private var episodes: [AudioEpisode] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var showEpisodes = false
    @State private var scrub: Double?
    @State private var showCustomSleep = false
    @State private var customSleepText = ""

    private var current: AudioEpisode? { episodes[safe: session.index] }

    var body: some View {
        Group {
            if isLoading {
                ProgressView("正在加载目录…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError, episodes.isEmpty {
                VStack(spacing: 16) {
                    ContentUnavailableView {
                        Label("加载失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError)
                    }
                    Button("重试") { Task { await loadToc() } }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                playerBody
            }
        }
        .navigationTitle(current?.title ?? book.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                sleepMenu
                speedMenu
                Button { showEpisodes = true } label: {
                    Image(systemName: "list.bullet")
                }
                .disabled(episodes.isEmpty)
                .accessibilityLabel("选集")
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showEpisodes) { episodeList }
        .onAppear {
            session.playerAppeared()
            if session.book?.id == book.id, !session.episodes.isEmpty {
                episodes = session.episodes
                isLoading = false
            } else if episodes.isEmpty {
                Task { await loadToc() }
            }
        }
        .onDisappear { session.playerDisappeared() }
    }

    // MARK: - 主体

    private var playerBody: some View {
        ScrollView {
            VStack(spacing: LGDesign.Spacing.xl) {
                cover
                titleBlock
                if let message = session.errorMessage {
                    errorBlock(message)
                } else {
                    progressBlock
                    controlRow
                }
                secondaryRow
                if !episodes.isEmpty { upNext }
            }
            .padding(.horizontal, LGDesign.Spacing.lg)
            .padding(.vertical, LGDesign.Spacing.xl)
        }
        .background(LGDesign.pageBackground)
    }

    private var cover: some View {
        BookCoverView(book: book, size: CGSize(width: 180, height: 240))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 10)
            .padding(.top, LGDesign.Spacing.lg)
    }

    private var titleBlock: some View {
        VStack(spacing: 6) {
            Text(book.displayTitle)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(book.author)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let current {
                Text(current.title)
                    .font(.footnote)
                    .foregroundStyle(LGDesign.accent)
                    .lineLimit(1)
            }
        }
    }

    private func errorBlock(_ message: String) -> some View {
        VStack(spacing: 10) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重试本集") {
                session.play(index: session.index)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(LGDesign.Spacing.lg)
        .frame(maxWidth: .infinity)
        .background(LGDesign.cardBackground, in: RoundedRectangle(cornerRadius: LGDesign.Radius.card, style: .continuous))
    }

    private var progressBlock: some View {
        VStack(spacing: 6) {
            Slider(
                value: Binding(
                    get: { scrub ?? session.position },
                    set: { scrub = $0 }
                ),
                in: 0...max(session.duration, 1),
                onEditingChanged: { editing in
                    if !editing, let value = scrub {
                        session.seek(to: value)
                        scrub = nil
                    }
                }
            )
            .tint(LGDesign.accent)
            HStack {
                Text(AudioUrlResolver.timeText(scrub ?? session.position))
                Spacer()
                Text(session.duration > 0 ? AudioUrlResolver.timeText(session.duration) : "--:--")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var controlRow: some View {
        HStack(spacing: 28) {
            Button { session.skip(by: -15) } label: {
                Image(systemName: "gobackward.15").font(.title2)
            }
            .accessibilityLabel("后退 15 秒")

            Button { session.previous() } label: {
                Image(systemName: "backward.end.fill").font(.title2)
            }
            .accessibilityLabel("上一集")

            Button { session.togglePlayPause() } label: {
                ZStack {
                    Circle().fill(LGDesign.accent).frame(width: 68, height: 68)
                    if session.isLoading {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .accessibilityLabel(session.isPlaying ? "暂停" : "播放")

            Button { session.next() } label: {
                Image(systemName: "forward.end.fill").font(.title2)
            }
            .disabled(session.index + 1 >= episodes.count)
            .accessibilityLabel("下一集")

            Button { session.skip(by: 15) } label: {
                Image(systemName: "goforward.15").font(.title2)
            }
            .accessibilityLabel("前进 15 秒")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private var secondaryRow: some View {
        HStack(spacing: LGDesign.Spacing.md) {
            infoChip(icon: "list.number", text: "\(session.index + 1) / \(max(episodes.count, 1))")
            if let deadline = session.sleepDeadline {
                infoChip(icon: "moon.zzz.fill",
                         text: "\(AudioUrlResolver.timeText(max(0, deadline.timeIntervalSinceNow))) 后停")
            } else if session.sleepAtEpisodeEnd {
                infoChip(icon: "moon.zzz.fill", text: "本集播完停")
            }
            infoChip(icon: "speedometer", text: AudioUrlResolver.rateLabel(session.rate))
        }
    }

    private func infoChip(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.caption2)
            Text(text).font(.caption)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(LGDesign.fill, in: Capsule())
        .foregroundStyle(.secondary)
    }

    private var upNext: some View {
        VStack(alignment: .leading, spacing: LGDesign.Spacing.sm) {
            Text("选集")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(episodes.enumerated().prefix(session.index + 4)), id: \.element.id) { pair in
                let offset = pair.offset
                let episode = pair.element
                if offset > session.index {
                    Button {
                        session.play(index: offset)
                    } label: {
                        HStack {
                            Text(episode.title)
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "play.circle")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(LGDesign.Spacing.md)
        .background(LGDesign.cardBackground, in: RoundedRectangle(cornerRadius: LGDesign.Radius.card, style: .continuous))
    }

    // MARK: - 菜单

    private var speedMenu: some View {
        Menu {
            ForEach(AudioUrlResolver.playbackRates, id: \.self) { value in
                Button {
                    session.setRate(value)
                } label: {
                    if session.rate == value {
                        Label(AudioUrlResolver.rateLabel(value), systemImage: "checkmark")
                    } else {
                        Text(AudioUrlResolver.rateLabel(value))
                    }
                }
            }
        } label: {
            Text(AudioUrlResolver.rateLabel(session.rate)).font(.footnote.weight(.semibold))
        }
        .accessibilityLabel("倍速")
    }

    private var sleepMenu: some View {
        Menu {
            Button("关闭定时") { session.cancelSleep() }
            Button("本集播完停止") { session.setSleepAtEpisodeEnd(true) }
            Divider()
            ForEach(ListeningSleepPolicy.presets, id: \.self) { minutes in
                Button("\(minutes) 分钟后停止") { session.setSleep(minutes: minutes) }
            }
            Button("自定义…") { showCustomSleep = true }
        } label: {
            Image(systemName: session.sleepDeadline != nil || session.sleepAtEpisodeEnd
                  ? "moon.zzz.fill" : "moon.zzz")
        }
        .accessibilityLabel("定时停止")
        .alert("自定义定时停止", isPresented: $showCustomSleep) {
            TextField("分钟，如 45 / 1.5小时", text: $customSleepText)
                .keyboardType(.numbersAndPunctuation)
            Button("开始") {
                if let m = ListeningSleepPolicy.parseCustomMinutes(customSleepText) {
                    session.setSleep(minutes: m)
                }
                customSleepText = ""
            }
            Button("取消", role: .cancel) { customSleepText = "" }
        } message: {
            Text("输入 1–\(ListeningSleepPolicy.maxCustomMinutes) 分钟")
        }
    }

    private var episodeList: some View {
        NavigationStack {
            List {
                ForEach(Array(episodes.enumerated()), id: \.element.id) { pair in
                    let offset = pair.offset
                    let episode = pair.element
                    Button {
                        session.play(index: offset)
                        showEpisodes = false
                    } label: {
                        HStack {
                            Text(episode.title)
                                .lineLimit(1)
                            Spacer()
                            if offset == session.index {
                                Image(systemName: session.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                                    .foregroundStyle(LGDesign.accent)
                            }
                        }
                    }
                    .foregroundStyle(offset == session.index ? LGDesign.accent : .primary)
                }
            }
            .navigationTitle("选集（\(episodes.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showEpisodes = false }
                }
            }
        }
    }

    // MARK: - 目录

    private func loadToc() async {
        isLoading = true
        loadError = nil
        let loader = ChapterLoader(book: book, source: source)
        do {
            let toc = try await loader.loadToc()
            let mapped = toc.map { entry in
                AudioEpisode(id: entry.url ?? "\(entry.title)-\(UUID().uuidString)",
                             title: entry.title,
                             url: entry.url,
                             altUrls: entry.altUrls,
                             isVolume: entry.isVolume)
            }
            episodes = mapped
            isLoading = false
            if mapped.isEmpty {
                loadError = "目录为空：书源可能需要在网页里登录，或目录规则不适用于有声书"
                return
            }
            let saved = AudioProgressStore.index(bookID: book.id)
            session.start(book: book, episodes: mapped,
                          index: min(max(0, saved), mapped.count - 1),
                          loader: loader, source: source)
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }
}
