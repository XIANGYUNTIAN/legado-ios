import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

// MARK: - 阅读器菜单（Phase 2）
//
// 参照 legado（legado-E `view_read_menu.xml` / readMenuHelp.md）与小浣熊阅读：
// - 默认全屏阅读，点中央呼出 / 收起菜单（不再有「沉浸」开关）；
// - 顶栏：返回｜书名 + 章节名（点 → 书籍详情）｜换源｜⋯；
// - 底栏：`上一章 ━ 章节滑杆 ━ 下一章`、亮度、带文字的 目录 / 朗读 / 界面 / 设置。
// 文本阅读器、书源漫画、本地漫画包共用这里的组件，保证三处菜单长得一样。
// 菜单以 overlay 叠在正文上，不改变正文区域尺寸 → 呼出 / 收起菜单不触发重新分页。

// MARK: 顶栏

struct ReaderTopBar<Trailing: View>: View {
    let title: String
    let subtitle: String?
    var onBack: () -> Void
    /// 点书名 / 章节名（nil = 不可点）
    var onTitleTap: (() -> Void)? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("返回")

            Button {
                onTitleTap?()
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onTitleTap == nil)
            .accessibilityHint(onTitleTap == nil ? "" : "打开书籍详情")

            trailing()
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: .top)
    }
}

/// 顶栏右侧的图标按钮
struct ReaderTopIcon: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.medium))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(label)
    }
}

// MARK: 章节滑杆行

/// `上一章 ━ 滑杆 ━ 下一章`：拖动时显示目标章名，松手才跳转（不在拖动中反复加载）。
struct ReaderChapterSlider: View {
    let index: Int
    let count: Int
    var previousLabel: String = "上一章"
    var nextLabel: String = "下一章"
    var unit: String = "章"
    var titleFor: (Int) -> String
    var onPrevious: () -> Void
    var onNext: () -> Void
    var onCommit: (Int) -> Void

    @State private var dragValue: Double? = nil

    var body: some View {
        VStack(spacing: 2) {
            if let dragValue {
                let target = clamp(Int(dragValue.rounded()))
                let name = titleFor(target)
                Text("第 \(target + 1)/\(count) \(unit)" + (name.isEmpty ? "" : " · \(name)"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .transition(.opacity)
            }
            HStack(spacing: 6) {
                Button(previousLabel, action: onPrevious)
                    .font(.subheadline)
                    .disabled(index <= 0)
                if count > 1 {
                    Slider(
                        value: Binding(
                            get: { dragValue ?? Double(index) },
                            set: { dragValue = $0 }
                        ),
                        in: 0...Double(max(count - 1, 1)),
                        step: 1,
                        onEditingChanged: { editing in
                            commitIfNeeded(editing)
                        }
                    )
                    .accessibilityLabel("章节进度")
                    .accessibilityValue("第 \(index + 1) \(unit)，共 \(count) \(unit)")
                } else {
                    Spacer()
                }
                Button(nextLabel, action: onNext)
                    .font(.subheadline)
                    .disabled(index >= count - 1)
            }
        }
        .animation(.easeOut(duration: 0.15), value: dragValue == nil)
    }

    private func clamp(_ i: Int) -> Int { min(max(i, 0), max(count - 1, 0)) }

    /// 松手才跳转
    private func commitIfNeeded(_ editing: Bool) {
        guard !editing, let v = dragValue else { return }
        let target = clamp(Int(v.rounded()))
        dragValue = nil
        if target != index { onCommit(target) }
    }
}

// MARK: 亮度

/// 亮度行：跟随系统 / 自定义亮度滑杆（退出阅读页恢复系统亮度，见 ReaderSessionEffects）
struct ReaderBrightnessRow: View {
    @ObservedObject var settings: ReaderSettings = .shared

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sun.min")
                .font(.footnote)
            Slider(
                value: Binding(
                    get: { settings.followSystemBrightness ? ScreenBrightness.currentSystemValue : settings.brightness },
                    set: { v in
                        settings.followSystemBrightness = false
                        settings.brightness = min(max(v, 0.02), 1)
                        ScreenBrightness.apply(settings)
                    }
                ),
                in: 0.02...1,
                onEditingChanged: { editing in
                    if !editing { settings.save() }
                }
            )
            .accessibilityLabel("亮度")
            Image(systemName: "sun.max")
                .font(.footnote)
            Button {
                settings.followSystemBrightness.toggle()
                settings.save()
                ScreenBrightness.apply(settings)
            } label: {
                Text("系统")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(settings.followSystemBrightness
                                       ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12))
                    )
            }
            .accessibilityLabel("亮度跟随系统")
            .accessibilityValue(settings.followSystemBrightness ? "开" : "关")
        }
    }
}

// MARK: 底栏四键

struct ReaderBarButton: View {
    let title: String
    let systemImage: String
    var isOn: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 19))
                    .symbolVariant(isOn ? .fill : .none)
                Text(title)
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
    }
}

// MARK: 底栏容器

/// 底栏：可选头部（听书控件）+ 章节滑杆 + 亮度 + 按钮行
struct ReaderBottomBar<Header: View, Buttons: View>: View {
    var showsBrightness: Bool = true
    @ViewBuilder var header: () -> Header
    let slider: ReaderChapterSlider?
    @ViewBuilder var buttons: () -> Buttons

    var body: some View {
        VStack(spacing: 10) {
            header()
            if let slider { slider }
            if showsBrightness { ReaderBrightnessRow() }
            HStack(spacing: 0) { buttons() }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: .bottom)
    }
}

/// 底栏上方的小浮钮（日夜 / 替换净化）
struct ReaderFloatingChip: View {
    let title: String
    let systemImage: String
    var isOn: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(isOn ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1))
        }
    }
}

// MARK: - 亮度 / 常亮 / 会话副作用

@MainActor
enum ScreenBrightness {
    /// 进入自定义亮度前的系统亮度（退出阅读页恢复）
    private static var original: CGFloat? = nil

    private static var screen: UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.screen
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen
    }

    /// 当前屏幕亮度（跟随系统时滑杆显示它）
    static var currentSystemValue: Double {
        Double(original ?? screen?.brightness ?? 0.5)
    }

    static func apply(_ settings: ReaderSettings) {
        guard let screen else { return }
        if settings.followSystemBrightness {
            restore()
        } else {
            if original == nil { original = screen.brightness }
            screen.brightness = CGFloat(settings.brightness)
        }
    }

    static func restore() {
        guard let value = original else { return }
        screen?.brightness = value
        original = nil
    }
}

/// 阅读页通用副作用：屏幕常亮、自定义亮度（进入时应用、离开 / 退到后台时恢复）。
/// 文本阅读器与两个漫画阅读器共用。
struct ReaderSessionEffects: ViewModifier {
    @ObservedObject var settings: ReaderSettings = .shared

    func body(content: Content) -> some View {
        content
            .onAppear { activate() }
            .onDisappear { deactivate() }
            .onChange(of: settings.keepScreenOn) { _, on in
                UIApplication.shared.isIdleTimerDisabled = on
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                activate()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                ScreenBrightness.restore()
            }
    }

    private func activate() {
        UIApplication.shared.isIdleTimerDisabled = settings.keepScreenOn
        ScreenBrightness.apply(settings)
    }

    private func deactivate() {
        UIApplication.shared.isIdleTimerDisabled = false
        ScreenBrightness.restore()
    }
}

extension View {
    func readerSessionEffects() -> some View { modifier(ReaderSessionEffects()) }
}

// MARK: - 音量键翻页（实验）

/// 监听系统音量变化当作翻页键：音量 − = 下一页，音量 + = 上一页（legado 同向）。
/// 原理：激活混音（ambient + mixWithOthers，不打断其他 App 的音乐）音频会话后 KVO outputVolume，
/// 每次变化后用隐藏的 MPVolumeView 把音量拨回基准值（同时压掉系统音量 HUD）。
/// 只在「左右翻页 + 开关打开 + 本书没在朗读」时启用；朗读时音量键照常调音量。
@MainActor
final class VolumeKeyPager {
    var onTurn: ((Bool) -> Void)?   // true = 下一页

    private var observation: NSKeyValueObservation?
    private var volumeView: MPVolumeView?
    private var baseline: Float = 0.5
    private var resetting = false

    var isRunning: Bool { observation != nil }

    func start() {
        guard observation == nil else { return }
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            try? session.setCategory(.ambient, options: [.mixWithOthers])
        }
        try? session.setActive(true)

        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 10, height: 10))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        keyWindow?.addSubview(view)
        volumeView = view

        // 音量顶格 / 归零时再按同向键不会产生变化事件：基准值留出余量
        let current = session.outputVolume
        baseline = min(max(current, 0.0625), 0.9375)
        if abs(baseline - current) > 0.001 { setVolume(baseline) }

        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor in self?.handle(value) }
        }
    }

    func stop() {
        observation?.invalidate()
        observation = nil
        volumeView?.removeFromSuperview()
        volumeView = nil
        resetting = false
    }

    private func handle(_ value: Float) {
        if resetting {
            if abs(value - baseline) < 0.01 { resetting = false }
            return
        }
        guard abs(value - baseline) > 0.001 else { return }
        onTurn?(value < baseline)
        setVolume(baseline)
    }

    private func setVolume(_ value: Float) {
        resetting = true
        let slider = volumeView?.subviews.compactMap { $0 as? UISlider }.first
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000)
            slider?.value = value
            // 拨回失败（拿不到滑块）时不要一直吞事件
            try? await Task.sleep(nanoseconds: 400_000_000)
            self?.resetting = false
        }
    }

    private var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }
}

// MARK: - 听书选项菜单（语速 / 音色 / 定时）

/// 播放条 ⋯ 与长按「朗读」共用的菜单内容
struct SpeechOptionsMenuContent: View {
    @ObservedObject var tts: SpeechController

    static let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    static let timers: [Int] = ListeningSleepPolicy.presets

    var body: some View {
        Section("语速") {
            ForEach(Self.rates, id: \.self) { rate in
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
            ForEach(Self.timers, id: \.self) { minutes in
                Button("\(minutes) 分钟") { tts.setSleepTimer(minutes: minutes) }
            }
            Button {
                tts.setSleepAtChapterEnd()
            } label: {
                if tts.sleepAtChapterEnd {
                    Label("本章结束停止", systemImage: "checkmark")
                } else {
                    Text("本章结束停止")
                }
            }
            Button("自定义…") { tts.customSleepPromptShown = true }
            if tts.hasSleepTimer {
                Button("取消定时", role: .destructive) { tts.setSleepTimer(minutes: nil) }
            }
        }
    }

    static func rateText(_ rate: Double) -> String {
        rate == 1.0 ? "1.0×（正常）" : String(format: "%g×", rate)
    }

    static func voiceName(_ voice: AVSpeechSynthesisVoice) -> String {
        let quality: String
        switch voice.quality {
        case .enhanced: quality = "（增强）"
        case .premium: quality = "（高级）"
        default: quality = ""
        }
        return "\(voice.name) \(voice.language)\(quality)"
    }
}

/// 听书「自定义定时」输入框：挂在阅读页根视图上，菜单里点「自定义…」弹出（Menu 里无法直接弹 alert）
struct SpeechCustomSleepAlert: ViewModifier {
    @ObservedObject var tts: SpeechController
    @State private var text = ""

    func body(content: Content) -> some View {
        content.alert("自定义定时停止", isPresented: $tts.customSleepPromptShown) {
            TextField("分钟，如 45 / 1.5小时", text: $text)
                .keyboardType(.numbersAndPunctuation)
            Button("开始") {
                if let m = ListeningSleepPolicy.parseCustomMinutes(text) {
                    tts.setSleepTimer(minutes: m)
                }
                text = ""
            }
            Button("取消", role: .cancel) { text = "" }
        } message: {
            Text("输入 1–\(ListeningSleepPolicy.maxCustomMinutes) 分钟，到点读完当前句后退出听书")
        }
    }
}
