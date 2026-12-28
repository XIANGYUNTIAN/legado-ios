import SwiftUI
import AVFoundation

/// 听书悬浮控制条：显示正在朗读的段落（代替正文高亮），提供播放 / 暂停、上一段 / 下一段、
/// 上一章 / 下一章、语速、音色、定时停止与退出。
struct SpeechPlayerBar: View {
    @ObservedObject var tts: SpeechController
    var foreground: Color = .primary
    /// 嵌入阅读器底栏时不画自己的卡片背景（底栏已有材质背景）
    var embedded: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "headphones")
                Text(tts.chapterTitle(tts.chapterIndex))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let deadline = tts.sleepDeadline {
                    // 倒计时只在这里按秒重绘（控制器只发布一次截止时间，不触发阅读页重算）
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Label(Self.format(deadline.timeIntervalSince(context.date)), systemImage: "moon.zzz")
                            .labelStyle(.titleAndIcon)
                            .monospacedDigit()
                    }
                } else if let remaining = tts.sleepPausedRemaining {
                    // 暂停中：倒计时冻结，显示剩余时间
                    Label(Self.format(remaining), systemImage: "moon.zzz")
                        .labelStyle(.titleAndIcon)
                        .monospacedDigit()
                } else if tts.sleepAtChapterEnd {
                    Label("本章结束停", systemImage: "moon.zzz")
                        .labelStyle(.titleAndIcon)
                }
                if !tts.paragraphs.isEmpty {
                    Text("\(tts.paragraphIndex + 1)/\(tts.paragraphs.count)")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Group {
                if let failure = tts.loadFailure {
                    // 章节加载失败：停在本章，点播放重试（不再一路跳过后续章节）
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                } else if tts.isLoading {
                    HStack(spacing: 6) {
                        ProgressView()
                        Text("正在加载章节…")
                    }
                } else {
                    Text(tts.currentParagraph)
                        .lineLimit(3)
                }
            }
            .font(.callout)
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 0) {
                iconButton("backward.end.fill") { tts.previousChapter() }
                    .disabled(tts.chapterIndex <= 0)
                iconButton("backward.fill") { tts.previousParagraph() }
                    .disabled(tts.paragraphIndex <= 0)
                iconButton(tts.isPlaying ? "pause.circle.fill" : "play.circle.fill", size: 34) {
                    tts.togglePlayPause()
                }
                iconButton("forward.fill") { tts.nextParagraph() }
                iconButton("forward.end.fill") { tts.nextChapter() }
                    .disabled(tts.chapterIndex + 1 >= tts.chapterCount)

                Menu {
                    SpeechOptionsMenuContent(tts: tts)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 44, height: 44)
                }

                iconButton("xmark.circle") { tts.stop() }
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
        }
        .padding(embedded ? 0 : 12)
        .background(embedded ? AnyShapeStyle(Color.clear) : AnyShapeStyle(Material.ultraThinMaterial))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func iconButton(_ name: String, size: CGFloat = 18, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: size))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
