import SwiftUI
import AVFoundation

/// 听书悬浮控制条：显示正在朗读的段落（代替正文高亮），提供播放 / 暂停、上一段 / 下一段、
/// 上一章 / 下一章、语速、音色、定时停止与退出。
struct SpeechPlayerBar: View {
    @ObservedObject var tts: SpeechController
    var foreground: Color = .primary

    private let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    private let timers: [Int] = [15, 30, 45, 60, 90]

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
                    Section("语速") {
                        ForEach(rates, id: \.self) { rate in
                            Button {
                                tts.rateMultiplier = rate
                            } label: {
                                if abs(tts.rateMultiplier - rate) < 0.01 {
                                    Label(Self.rateText(rate), systemImage: "checkmark")
                                } else {
                                    Text(Self.rateText(rate))
                                }
                            }
                        }
                    }
                    Section("音色") {
                        Button {
                            tts.voiceIdentifier = nil
                        } label: {
                            if tts.voiceIdentifier == nil {
                                Label("系统默认（中文）", systemImage: "checkmark")
                            } else {
                                Text("系统默认（中文）")
                            }
                        }
                        ForEach(SpeechController.availableVoices, id: \.identifier) { voice in
                            Button {
                                tts.voiceIdentifier = voice.identifier
                            } label: {
                                if tts.voiceIdentifier == voice.identifier {
                                    Label(Self.voiceName(voice), systemImage: "checkmark")
                                } else {
                                    Text(Self.voiceName(voice))
                                }
                            }
                        }
                    }
                    Section("定时停止") {
                        ForEach(timers, id: \.self) { minutes in
                            Button("\(minutes) 分钟") { tts.setSleepTimer(minutes: minutes) }
                        }
                        if tts.hasSleepTimer {
                            Button("取消定时", role: .destructive) { tts.setSleepTimer(minutes: nil) }
                        }
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 44, height: 44)
                }

                iconButton("xmark.circle") { tts.stop() }
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
        }
        .padding(12)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func iconButton(_ name: String, size: CGFloat = 18, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: size))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private static func rateText(_ rate: Double) -> String {
        rate == 1.0 ? "1.0×（正常）" : String(format: "%g×", rate)
    }

    private static func voiceName(_ voice: AVSpeechSynthesisVoice) -> String {
        let quality: String
        switch voice.quality {
        case .enhanced: quality = "（增强）"
        case .premium: quality = "（高级）"
        default: quality = ""
        }
        return "\(voice.name) \(voice.language)\(quality)"
    }

    private static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
