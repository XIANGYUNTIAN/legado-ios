import SwiftUI

// MARK: - 我的
//
// 参考六阅「我的」页：顶部信息卡 + 功能磁贴网格 + 统一「设置」入口；
// 卡片样式统一走 DesignSystem（LGDesign / lgCard / LGTile）。

struct MyView: View {
    @EnvironmentObject private var sourceStore: BookSourceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionSourceStore
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var readerSettings: ReaderSettings
    @ObservedObject private var replaceStore = ReplaceRuleStore.shared
    @ObservedObject private var history = ReadHistoryStore.shared

    @State private var showCheck = false
    @State private var showMaker = false
    @State private var showNoSourceAlert = false

    private let columns = [
        GridItem(.flexible(), spacing: LGDesign.Spacing.md),
        GridItem(.flexible(), spacing: LGDesign.Spacing.md)
    ]

    // 去重原则（六阅）：每个功能在「我的」里只出现一次。
    // - 导入书源 / 扫码导入 / 本地文件 / 导出：在「书源管理」顶部操作行，这里不再单列
    // - 订阅源：底部「订阅」标签页本身就是订阅源管理
    // - 书架布局 / 列数：书架右上 ⋯
    // - 替换净化总开关：替换净化页顶部
    // - 阅读设置：阅读界面菜单里调出，这里不再单列
    // - 制作书源：与书源管理并列成磁贴（原藏在书源管理 + 菜单里）
    // 原「设置」页（SettingsView）全部条目与上述重复，已移除。
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LGDesign.Spacing.lg) {
                headerCard

                sectionTitle("常用")
                LazyVGrid(columns: columns, spacing: LGDesign.Spacing.md) {
                    NavigationLink {
                        SourceListView()
                    } label: {
                        LGTile(title: "书源管理", systemImage: "server.rack",
                               tint: .blue, subtitle: "\(sourceStore.sources.count) 个 · 导入 / 扫码")
                    }
                    .buttonStyle(.plain)

                    Button { showMaker = true } label: {
                        LGTile(title: "制作书源", systemImage: "wand.and.stars",
                               tint: .indigo, subtitle: "输入网址 · 自动生成")
                    }
                    .buttonStyle(.plain)

                    Button {
                        if sourceStore.sources.isEmpty {
                            showNoSourceAlert = true
                        } else {
                            showCheck = true
                        }
                    } label: {
                        LGTile(title: "书源校验", systemImage: "checkmark.shield",
                               tint: .orange, subtitle: "失效 / 重复")
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        ReplaceRuleListView()
                    } label: {
                        LGTile(title: "替换净化", systemImage: "text.badge.checkmark",
                               tint: .purple,
                               subtitle: replaceStore.isGloballyEnabled ? "\(replaceStore.rules.count) 条 · 已启用" : "已关闭")
                    }
                    .buttonStyle(.plain)

                }

                sectionTitle("数据")
                LazyVGrid(columns: columns, spacing: LGDesign.Spacing.md) {
                    NavigationLink {
                        ReadHistoryView()
                    } label: {
                        LGTile(title: "阅读记录", systemImage: "clock.arrow.circlepath",
                               tint: .teal,
                               subtitle: history.entries.isEmpty ? "暂无记录" : "\(history.entries.count) 本 · 近 7 天 \(history.booksRead(inLastDays: 7))")
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        BackupView()
                    } label: {
                        LGTile(title: "备份与恢复", systemImage: "externaldrive.badge.icloud",
                               tint: .green, subtitle: "WebDAV / 本地文件")
                    }
                    .buttonStyle(.plain)
                }

                VStack(spacing: 0) {
                    NavigationLink {
                        CoverSettingsView()
                    } label: {
                        menuRow(title: "封面设置", systemImage: "photo.fill", tint: .pink)
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 52)
                    NavigationLink {
                        CacheSettingsView()
                    } label: {
                        menuRow(title: "缓存管理", systemImage: "internaldrive.fill", tint: .gray)
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 52)
                    NavigationLink {
                        AboutView()
                    } label: {
                        menuRow(title: "关于", systemImage: "info.circle.fill", tint: .blue)
                    }
                    .buttonStyle(.plain)
                }
                .lgCard(padding: 0)
            }
            .padding(LGDesign.Spacing.lg)
        }
        .background(LGDesign.pageBackground)
        .navigationTitle("我的")
        .sheet(isPresented: $showCheck) {
            SourceCheckView(
                sources: sourceStore.sources,
                onApplySelection: { _ in },
                onDelete: { ids in
                    sourceStore.delete(ids: Array(ids))
                },
                onDisable: { ids in sourceStore.setEnabled(ids: ids, false) },
                showsApplySelection: false
            )
        }
        .sheet(isPresented: $showMaker) {
            SourceMakerView()
                .environmentObject(sourceStore)
        }
        .alert("还没有书源", isPresented: $showNoSourceAlert) {
            Button("好", role: .cancel) { }
        } message: {
            Text("请先在「书源管理」顶部点「粘贴/网址」「本地文件」或「扫码」导入书源，再进行校验。")
        }
    }

    // MARK: - 组件

    private var headerCard: some View {
        HStack(spacing: LGDesign.Spacing.md) {
            Image(systemName: "book.closed.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LGDesign.accent.gradient)
                )
            VStack(alignment: .leading, spacing: 4) {
                Text("阅读（果）")
                    .font(.title3.weight(.bold))
                Text(AppInfo.versionText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack(spacing: LGDesign.Spacing.lg) {
                stat("\(bookStore.books.count)", "书架")
                stat("\(sourceStore.sources.count)", "书源")
                stat("\(subscriptionStore.sources.count)", "订阅")
            }
        }
        .lgCard(padding: LGDesign.Spacing.lg)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.headline.monospacedDigit())
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, LGDesign.Spacing.xs)
            .padding(.bottom, -LGDesign.Spacing.sm)
    }

    private func menuRow(title: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: LGDesign.Spacing.md) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(tint.gradient)
                )
            Text(title)
                .font(.body)
                .foregroundStyle(.primary)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, LGDesign.Spacing.md)
        .padding(.vertical, LGDesign.Spacing.md)
        .contentShape(Rectangle())
    }
}

// MARK: - 版本信息

enum AppInfo {
    static var versionText: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? "版本 \(short)" : "版本 \(short)（\(build)）"
    }
}

// MARK: - 关于

struct AboutView: View {
    private let authorName = "小马哥"
    @ObservedObject private var updater = AppUpdateChecker.shared
    @State private var openFailedMessage: String?
    @State private var copiedSource = false

    /// 当前已实现的能力（替代旧的「P0 骨架」进度与过时路线图）
    private struct Feature: Identifiable {
        let icon: String
        let text: String
        var id: String { text }
    }

    private let features: [Feature] = [
        Feature(icon: "books.vertical", text: "书架：列表 / 网格、阅读进度、书籍详情、本地导入、URL 添加、批量导出 TXT"),
        Feature(icon: "book", text: "阅读器：分页 / 滚动、多种背景、字体字号、日夜间"),
        Feature(icon: "doc.text", text: "本地书籍：TXT / EPUB（另支持 PDF / DOCX / MOBI / AZW3 导入）"),
        Feature(icon: "magnifyingglass", text: "多书源搜索与发现，兼容 legado 书源（JSON / 正则 / JS / CSS / XPath）"),
        Feature(icon: "dot.radiowaves.left.and.right", text: "RSS 订阅源"),
        Feature(icon: "photo.on.rectangle", text: "漫画 / 图片书源"),
        Feature(icon: "play.rectangle", text: "视频 / VOD 播放与嗅探"),
        Feature(icon: "wand.and.stars", text: "替换净化规则"),
        Feature(icon: "speaker.wave.2", text: "听书（系统朗读、跟读翻页、后台听书与迷你听书条）"),
        Feature(icon: "arrow.triangle.2.circlepath", text: "换源与失效书源自动切源，可撤销"),
        Feature(icon: "book.pages", text: "本地 CBZ/ZIP 漫画包导入"),
        Feature(icon: "checkmark.shield", text: "书源校验：失效 / 重复检测，二维码导入"),
        Feature(icon: "folder", text: "书架分组、筛选（在读 / 未读 / 有更新 / 本地）、下拉检查更新"),
        Feature(icon: "link", text: "外部导入：legado:// / yuedu:// 链接，文件 App 打开 TXT / EPUB / 书源 JSON"),
        Feature(icon: "externaldrive.badge.icloud", text: "WebDAV / 本地文件备份恢复，阅读记录"),
        Feature(icon: "arrow.down.app", text: "AltStore / SideStore 源：App 内检查更新、一键更新")
    ]

    var body: some View {
        Form {
            Section {
                HStack(spacing: LGDesign.Spacing.md) {
                    Image(systemName: "book.closed.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(LGDesign.accent.gradient)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("阅读（果）").font(.headline)
                        Text(AppInfo.versionText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("阅读（果）是 legado-E（阅读Sigma，GPL-3.0）的 iOS 复刻工程。本软件不提供任何内容，需自行导入书源。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(verbatim: "作者：" + authorName)
                    .font(.body)
                    .foregroundStyle(.primary)
            }

            updateSection

            Section("已实现功能") {
                ForEach(features) { item in
                    Label(item.text, systemImage: item.icon)
                        .font(.footnote)
                }
            }

            Section("计划中") {
                Text("WebDAV 自动备份与多端同步、点段落从此朗读、书签与全文搜索、阅读时长统计、书源编辑与调试")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("致谢") {
                Text("界面布局参考了开源项目「小浣熊阅读」（Aminark/legado-ios，GPL-3.0）与「六阅」的设计思路；书源规则兼容 legado / legado-E。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("免责声明") {
                Text("免责声明：本应用为开源阅读工具，不内置、不托管、不分发任何受版权保护的书籍或内容，亦不提供任何书源。所有书籍与书源均由用户自行添加与管理，相关版权及合规责任由使用者自行承担。本应用与任何内容提供方无任何关联，不对用户使用本应用所产生的行为及后果承担责任。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Link("GPL-3.0 许可证", destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
            }
        }
        .navigationTitle("关于")
        .task {
            if case .idle = updater.state { await updater.check() }
        }
        .alert("无法打开", isPresented: Binding(
            get: { openFailedMessage != nil },
            set: { if !$0 { openFailedMessage = nil } }
        )) {
            Button("好", role: .cancel) { }
        } message: {
            Text(openFailedMessage ?? "")
        }
    }

    // MARK: 检查更新 / AltStore·SideStore 源

    @ViewBuilder
    private var updateSection: some View {
        Section {
            HStack {
                Text("当前版本")
                Spacer()
                Text(AppInfo.versionText).foregroundStyle(.secondary)
            }

            Button {
                Task { await updater.check() }
            } label: {
                HStack {
                    Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if updater.state == .checking { ProgressView() }
                }
            }
            .disabled(updater.state == .checking)

            Picker(selection: $updater.downloadLine) {
                ForEach(DownloadLine.allCases) { line in
                    Text(line.title).tag(line)
                }
            } label: {
                Label("下载线路", systemImage: "network")
            }
            .onChange(of: updater.downloadLine) { _, _ in
                copiedSource = false
                Task { await updater.check() }
            }

            switch updater.state {
            case .idle, .checking:
                EmptyView()
            case .upToDate(let info):
                Label(info.map { "已是最新（源里最新 \($0.version)（\($0.build)））" } ?? "已是最新",
                      systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.green)
            case .failed(let msg):
                Label("检查失败：\(msg)", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            case .available(let info):
                VStack(alignment: .leading, spacing: 6) {
                    Label("发现新版本 \(info.version)（\(info.build)）", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LGDesign.accent)
                    let meta = [AppUpdateCore.sizeText(info.size), info.minOSVersion.map { "需 iOS \($0)+" }]
                        .compactMap { $0 }.joined(separator: " · ")
                    if !meta.isEmpty {
                        Text(meta).font(.caption).foregroundStyle(.secondary)
                    }
                    if !info.notes.isEmpty {
                        Text(info.notes)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(12)
                    }
                }
                Button {
                    openInstaller(scheme: "sidestore", fallback: "altstore", info: info)
                } label: {
                    Label("用 SideStore 更新", systemImage: "arrow.down.app")
                }
                Button {
                    openInstaller(scheme: "altstore", fallback: "sidestore", info: info)
                } label: {
                    Label("用 AltStore 更新", systemImage: "arrow.down.app")
                }
                Link(destination: updater.downloadURL(for: info)) {
                    Label("下载 IPA（\(updater.downloadLine.title)）", systemImage: "square.and.arrow.down")
                }
            }
        } header: {
            Text("更新")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("新版本发布到 AltStore / SideStore 源。把源添加到 SideStore 或 AltStore 后，可在其中一键更新（覆盖安装，书架与设置保留）。")
                Text("下载线路：「国内镜像」经 gh-proxy.com 加速 GitHub 下载，适合中国大陆网络；海外选「GitHub」。")
                if let used = updater.usedLine, used != updater.downloadLine {
                    Text("所选线路读取失败，本次检查经「\(used.title)」完成。")
                }
            }
        }

        Section {
            Button {
                openAddSource(primary: "sidestore", fallback: "altstore")
            } label: {
                Label("添加到 SideStore", systemImage: "plus.app")
            }
            Button {
                openAddSource(primary: "altstore", fallback: "sidestore")
            } label: {
                Label("添加到 AltStore", systemImage: "plus.app")
            }
            Button {
                UIPasteboard.general.string = updater.downloadLine.sourceURLString
                copiedSource = true
            } label: {
                Label(copiedSource ? "已复制源地址" : "复制源地址", systemImage: copiedSource ? "checkmark" : "doc.on.doc")
            }
            if let releases = URL(string: AppUpdateConfig.releasesPage) {
                Link(destination: releases) {
                    Label("全部版本（GitHub Releases）", systemImage: "list.bullet.rectangle")
                }
            }
        } header: {
            Text("添加到 AltStore / SideStore（\(updater.downloadLine.title)）")
        } footer: {
            Text(verbatim: updater.downloadLine.sourceURLString)
                .font(.caption2)
                .textSelection(.enabled)
        }
    }

    private func openInstaller(scheme: String, fallback: String, info: AppUpdateInfo) {
        let ipa = updater.downloadURL(for: info)
        AppUpdateChecker.open([
            AppUpdateCore.installURL(scheme: scheme, ipa: ipa),
            AppUpdateCore.installURL(scheme: fallback, ipa: ipa)
        ]) { ok in
            if !ok {
                openFailedMessage = "没有检测到 SideStore 或 AltStore。可以点「下载 IPA」手动安装。"
            }
        }
    }

    private func openAddSource(primary: String, fallback: String) {
        let source = updater.downloadLine.sourceURLString
        AppUpdateChecker.open([
            AppUpdateCore.addSourceURL(scheme: primary, sourceURL: source),
            AppUpdateCore.addSourceURL(scheme: fallback, sourceURL: source)
        ]) { ok in
            if !ok {
                UIPasteboard.general.string = source
                openFailedMessage = "没有检测到 SideStore 或 AltStore。源地址已复制，可在其中「源 › +」手动粘贴添加。"
            }
        }
    }
}
