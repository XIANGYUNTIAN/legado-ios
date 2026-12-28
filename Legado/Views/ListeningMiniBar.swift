import SwiftUI

/// 迷你听书条：离开阅读页后继续朗读时，显示在底部标签栏上方。
/// 封面 / 书名 / 当前章，播放暂停、下一章、关闭；点条身重新打开阅读页并定位到朗读处。
/// （形态参考小浣熊阅读 0.1.29 的「后台悬浮听书」，GPL-3.0）
struct ListeningMiniBar: View {
    @ObservedObject var session: ListeningSession
    @ObservedObject var speech: SpeechController

    init(session: ListeningSession = .shared) {
        self.session = session
        self.speech = session.speech
    }

    var body: some View {
        if session.showsMiniBar, let book = session.book {
            HStack(spacing: 10) {
                Button {
                    session.requestReopen()
                } label: {
                    HStack(spacing: 10) {
                        BookCoverView(book: book, size: CGSize(width: 32, height: 44))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(book.displayTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            subtitle
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开正在听的书：\(book.displayTitle)")

                Button {
                    speech.togglePlayPause()
                } label: {
                    Image(systemName: speech.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                }
                .accessibilityLabel(speech.isPlaying ? "暂停" : "播放")

                Button {
                    speech.nextChapter()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.body)
                        .frame(width: 36, height: 40)
                }
                .disabled(speech.chapterIndex + 1 >= speech.chapterCount)
                .accessibilityLabel("下一章")

                Button {
                    session.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 40)
                }
                .accessibilityLabel("停止听书")
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        if let failure = speech.loadFailure {
            Text(failure)
        } else if speech.isLoading {
            Text("正在加载 · \(speech.chapterTitle(speech.chapterIndex))")
        } else if let deadline = speech.sleepDeadline {
            // 定时进行中：章名后附剩余时间（每 30 秒刷新一次即可）
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text("\(speech.chapterTitle(speech.chapterIndex)) · ⏾ \(ListeningSleepPolicy.shortRemaining(deadline.timeIntervalSince(context.date)))")
            }
        } else if speech.sleepAtChapterEnd {
            Text("\(speech.chapterTitle(speech.chapterIndex)) · ⏾ 本章结束停")
        } else {
            Text(speech.chapterTitle(speech.chapterIndex))
        }
    }
}

/// 有声书迷你条：离开播放页后继续播放时显示。
struct AudioMiniBar: View {
    @ObservedObject var session: AudioSession

    init(session: AudioSession = .shared) {
        self.session = session
    }

    var body: some View {
        if session.showsMiniBar, let book = session.book {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    BookCoverView(book: book, size: CGSize(width: 32, height: 44))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(session.errorMessage ?? session.currentEpisode?.title ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())

                Button {
                    session.togglePlayPause()
                } label: {
                    Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                }
                .accessibilityLabel(session.isPlaying ? "暂停" : "播放")

                Button {
                    session.next()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.body)
                        .frame(width: 36, height: 40)
                }
                .disabled(session.index + 1 >= session.episodes.count)
                .accessibilityLabel("下一集")

                Button {
                    session.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 40)
                }
                .accessibilityLabel("停止播放")
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

extension View {
    /// 在标签页内容底部（标签栏上方）挂迷你条（听书 / 有声书）
    func listeningMiniBarInset() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                AudioMiniBar()
                ListeningMiniBar()
            }
        }
    }
}
