import SwiftUI

/// 阅读设置浮层（非 sheet）：底部卡片式面板，覆盖在阅读内容上方。
///
/// 关键点：面板与阅读内容同处一个视图层级，阅读页仍渲染在面板之上/之后，
/// 因此改动字号/字距/背景/日夜间等设置时，正文实时联动（live preview），
/// 无需退出阅读界面——对齐 LEGADO 的设置交互。
struct ReaderSettingsPanel: View {
    /// 两张面板（对齐 legado 读菜单的「界面」「设置」）：
    /// 界面 = 高频排版（背景 / 日夜 / 字体 / 字号 / 字距 / 行距 / 翻页模式与动画），正文在上方实时预览；
    /// 设置 = 交互与行为（点击翻页 / 音量键翻页 / 屏幕常亮 / 章节标题 / 两端对齐）。
    enum Kind: String, CaseIterable, Identifiable {
        case appearance = "界面"
        case behaviour = "设置"
        var id: String { rawValue }
    }

    @ObservedObject var settings: ReaderSettings
    /// 当前显示的面板（面板头部分段控件可切换）
    @State var kind: Kind = .appearance
    /// 面板高度上限：阅读器内 300（正文在上方实时联动）；「我的」页 sheet 里放宽（上方是示例预览）
    var maxPanelHeight: CGFloat = 300
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 顶部把手 + 标题 + 完成
            HStack(spacing: 8) {
                Capsule()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 36, height: 4)
                Spacer()
            }
            .padding(.top, 8)

            HStack {
                Picker("面板", selection: $kind) {
                    ForEach(Kind.allCases) { k in
                        Text(k.rawValue).tag(k)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 180)
                Spacer()
                Button("完成") { onClose() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if kind == .appearance {
                        appearanceRows
                    } else {
                        behaviourRows
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .frame(maxWidth: .infinity)
        // 高度上限：面板经 safeAreaInset 底部承载，正文在其上方可见并可实时联动。
        // 若不做上限，内部 ScrollView（贪婪）会撑到近全屏，把正文挤成窄条、遮挡效果。
        .frame(maxHeight: maxPanelHeight, alignment: .top)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.15), radius: 16, y: -4)
    }

    @ViewBuilder
    private var appearanceRows: some View {
        themeRow
        nightRow
        fontRow
        fontSizeRow
        letterSpacingRow
        lineSpacingRow
        pageModeRow
        pageAnimationRow
    }

    @ViewBuilder
    private var behaviourRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("点击翻页")
                Spacer()
                Picker("点击翻页", selection: bind(\.tapTurnMode)) {
                    ForEach(ReaderSettings.TapTurnMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.menu)
            }
            hint("仅左右翻页模式。屏幕中央始终是呼出 / 收起菜单；菜单打开时点任意处先收起菜单。")
        }
        VStack(alignment: .leading, spacing: 4) {
            Toggle("音量键翻页", isOn: bind(\.volumeKeyPaging))
            hint("仅左右翻页模式：音量 − 下一页，音量 + 上一页。朗读时音量键照常调音量。")
        }
        VStack(alignment: .leading, spacing: 4) {
            Toggle("屏幕常亮", isOn: bind(\.keepScreenOn))
            hint("阅读页内不自动锁屏，离开阅读页恢复。")
        }
        Toggle("显示章节标题", isOn: bind(\.showChapterHeader))
        Toggle("两端对齐", isOn: bind(\.justified))
    }

    /// 写入即保存的绑定
    private func bind<T>(_ keyPath: ReferenceWritableKeyPath<ReaderSettings, T>) -> Binding<T> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { value in
                settings[keyPath: keyPath] = value
                settings.save()
            }
        )
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    // MARK: - 背景主题色卡

    private var themeRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            rowLabel("阅读背景")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(ReaderSettings.Theme.allCases, id: \.self) { theme in
                        Button {
                            settings.theme = theme
                            settings.save()
                        } label: {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(theme.background)
                                .frame(width: 44, height: 60)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(settings.theme == theme ? Color.accentColor : Color.clear, lineWidth: 2)
                                )
                                .overlay(
                                    Text(theme.rawValue)
                                        .font(.caption2)
                                        .foregroundStyle(theme.foreground.opacity(0.85))
                                )
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - 夜间模式

    private var nightRow: some View {
        Toggle("夜间模式", isOn: $settings.isNight)
            .onChange(of: settings.isNight) { _, _ in settings.save() }
    }

    // MARK: - 字体

    private var fontRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            rowLabel("正文字体")
            HStack(spacing: 8) {
                ForEach(ReaderSettings.FontFamily.allCases, id: \.self) { font in
                    Button {
                        settings.fontFamily = font
                        settings.save()
                    } label: {
                        Text(font.rawValue)
                            .font(Font(ReaderSettings.uiFont(for: font, size: 17, customName: "")))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(settings.fontFamily == font ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(settings.fontFamily == font ? Color.accentColor : Color.clear, lineWidth: 1)
                            )
                            .foregroundStyle(settings.fontFamily == font ? Color.accentColor : Color.primary)
                    }
                }
            }
            TextField("自定义字体名（留空用上方预设）", text: $settings.customFontName)
                .textFieldStyle(.roundedBorder)
                .font(.subheadline)
                .onChange(of: settings.customFontName) { _, _ in settings.save() }
        }
    }

    // MARK: - 字号 / 字距 / 行距

    private var fontSizeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            rowLabel("字号：\(Int(settings.fontSize))pt")
            Slider(value: $settings.fontSize, in: 12...40, step: 1)
                .tint(.accentColor)
                .onChange(of: settings.fontSize) { _, _ in settings.save() }
        }
    }

    private var letterSpacingRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            rowLabel("字间距：\(String(format: "%.1f", settings.letterSpacing))pt")
            Slider(value: $settings.letterSpacing, in: -1...6, step: 0.5)
                .tint(.accentColor)
                .onChange(of: settings.letterSpacing) { _, _ in settings.save() }
        }
    }

    private var lineSpacingRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            rowLabel("行距：\(Int(settings.lineSpacing))pt")
            Slider(value: $settings.lineSpacing, in: 0...24, step: 1)
                .tint(.accentColor)
                .onChange(of: settings.lineSpacing) { _, _ in settings.save() }
        }
    }

    // MARK: - 翻页模式 / 动画

    private var pageModeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            rowLabel("翻页模式")
            Picker("翻页模式", selection: $settings.pageMode) {
                ForEach(ReaderSettings.PageMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: settings.pageMode) { _, _ in settings.save() }
        }
    }

    private var pageAnimationRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            rowLabel("翻页动画")
            Picker("翻页动画", selection: $settings.pageAnimation) {
                ForEach(ReaderSettings.PageAnimation.allCases, id: \.self) { anim in
                    Text(anim.rawValue).tag(anim)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: settings.pageAnimation) { _, _ in settings.save() }
        }
    }

    // MARK: - 辅助

    private func rowLabel(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
    }
}

// MARK: - 「我的」页入口：示例正文预览 + 设置面板

/// 不在阅读器里调阅读设置时用：上方是按当前设置渲染的示例正文（实时预览），下方是同一块设置面板。
/// 以 `.large` 呈现，修复旧版 320pt 固定高度装不下整块面板的问题。
struct ReaderSettingsPreviewSheet: View {
    @ObservedObject var settings: ReaderSettings
    var onClose: () -> Void

    private static let sample = """
    第一章　示例章节

    　　这是一段示例正文，用来预览当前的字体、字号、字距、行距与阅读背景。调整下方设置时，这里会实时变化。

    　　山不在高，有仙则名。水不在深，有龙则灵。斯是陋室，惟吾德馨。苔痕上阶绿，草色入帘青。谈笑有鸿儒，往来无白丁。
    """

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ScrollView {
                    Text(Self.sample)
                        .font(settings.textFont)
                        .tracking(CGFloat(settings.letterSpacing))
                        .lineSpacing(CGFloat(settings.lineSpacing))
                        .foregroundStyle(settings.effectiveForeground)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                        .id(settings.fontReadyTick)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(settings.effectiveBackground)

                ReaderSettingsPanel(settings: settings,
                                    maxPanelHeight: max(300, geo.size.height * 0.58),
                                    onClose: onClose)
            }
        }
        .ignoresSafeArea(edges: .bottom)
    }
}
