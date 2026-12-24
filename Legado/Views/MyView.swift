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

    @State private var showImport = false
    @State private var showScan = false
    @State private var showCheck = false
    @State private var showReaderSettings = false
    @State private var showNoSourceAlert = false

    private let columns = [
        GridItem(.flexible(), spacing: LGDesign.Spacing.md),
        GridItem(.flexible(), spacing: LGDesign.Spacing.md),
        GridItem(.flexible(), spacing: LGDesign.Spacing.md)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LGDesign.Spacing.lg) {
                headerCard

                sectionTitle("书源")
                LazyVGrid(columns: columns, spacing: LGDesign.Spacing.md) {
                    NavigationLink {
                        SourceListView()
                    } label: {
                        LGTile(title: "书源管理", systemImage: "server.rack",
                               tint: .blue, subtitle: "\(sourceStore.sources.count) 个")
                    }
                    .buttonStyle(.plain)

                    Button { showImport = true } label: {
                        LGTile(title: "导入书源", systemImage: "square.and.arrow.down",
                               tint: .green, subtitle: "粘贴 / 链接")
                    }
                    .buttonStyle(.plain)

                    Button { showScan = true } label: {
                        LGTile(title: "扫码导入", systemImage: "qrcode.viewfinder",
                               tint: .teal, subtitle: "二维码")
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
                        SubscriptionSourceListView()
                    } label: {
                        LGTile(title: "订阅源", systemImage: "dot.radiowaves.left.and.right",
                               tint: .pink, subtitle: "\(subscriptionStore.sources.count) 个")
                    }
                    .buttonStyle(.plain)
                }

                sectionTitle("阅读")
                LazyVGrid(columns: columns, spacing: LGDesign.Spacing.md) {
                    NavigationLink {
                        ReplaceRuleListView()
                    } label: {
                        LGTile(title: "替换净化", systemImage: "wand.and.stars",
                               tint: .purple,
                               subtitle: replaceStore.isGloballyEnabled ? "\(replaceStore.rules.count) 条 · 已启用" : "已关闭")
                    }
                    .buttonStyle(.plain)

                    Button { showReaderSettings = true } label: {
                        LGTile(title: "阅读设置", systemImage: "textformat.size",
                               tint: .indigo, subtitle: "字体 / 背景")
                    }
                    .buttonStyle(.plain)
                }

                // 统一「设置」与「关于」入口
                VStack(spacing: 0) {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        menuRow(title: "设置", systemImage: "gearshape.fill", tint: .gray)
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
        .sheet(isPresented: $showImport) {
            ImportSourceView()
        }
        .sheet(isPresented: $showScan) {
            QRSourceScanSheet()
        }
        .sheet(isPresented: $showCheck) {
            SourceCheckView(
                sources: sourceStore.sources,
                onApplySelection: { _ in },
                onDelete: { ids in
                    sourceStore.delete(ids: Array(ids))
                },
                showsApplySelection: false
            )
        }
        .sheet(isPresented: $showReaderSettings) {
            ReaderSettingsPanel(settings: readerSettings) {
                showReaderSettings = false
            }
            .presentationDetents([.height(320)])
            .presentationDragIndicator(.hidden)
        }
        .alert("还没有书源", isPresented: $showNoSourceAlert) {
            Button("好", role: .cancel) { }
        } message: {
            Text("请先导入书源，再进行校验。")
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

// MARK: - 设置（统一入口）

struct SettingsView: View {
    @EnvironmentObject private var shelfSettings: BookshelfSettings
    @EnvironmentObject private var readerSettings: ReaderSettings
    @ObservedObject private var replaceStore = ReplaceRuleStore.shared
    @State private var showReaderSettings = false

    var body: some View {
        Form {
            Section("书架") {
                Picker("布局", selection: Binding(
                    get: { shelfSettings.layout },
                    set: { shelfSettings.layout = $0; shelfSettings.save() }
                )) {
                    ForEach(BookshelfSettings.Layout.allCases, id: \.self) { layout in
                        Text(layout.rawValue).tag(layout)
                    }
                }
                if shelfSettings.layout == .grid {
                    Picker("网格列数", selection: Binding(
                        get: { shelfSettings.gridColumns },
                        set: { shelfSettings.gridColumns = $0; shelfSettings.save() }
                    )) {
                        ForEach(BookshelfSettings.gridColumnOptions, id: \.self) { n in
                            Text("\(n) 列").tag(n)
                        }
                    }
                }
            }

            Section("阅读") {
                Button {
                    showReaderSettings = true
                } label: {
                    Label("阅读设置（字体 / 背景 / 翻页）", systemImage: "textformat.size")
                }
                Toggle(isOn: $replaceStore.isGloballyEnabled) {
                    Label("启用替换净化", systemImage: "wand.and.stars")
                }
                NavigationLink {
                    ReplaceRuleListView()
                } label: {
                    Label("管理替换规则", systemImage: "list.bullet.rectangle")
                }
            }

            Section("源管理") {
                NavigationLink {
                    SourceListView()
                } label: {
                    Label("书源管理", systemImage: "server.rack")
                }
                NavigationLink {
                    SubscriptionSourceListView()
                } label: {
                    Label("订阅源管理", systemImage: "dot.radiowaves.left.and.right")
                }
            }

            Section {
                NavigationLink {
                    AboutView()
                } label: {
                    Label("关于", systemImage: "info.circle")
                }
            }
        }
        .navigationTitle("设置")
        .sheet(isPresented: $showReaderSettings) {
            ReaderSettingsPanel(settings: readerSettings) {
                showReaderSettings = false
            }
            .presentationDetents([.height(320)])
            .presentationDragIndicator(.hidden)
        }
    }
}

// MARK: - 关于

struct AboutView: View {
    private let authorName = "小马哥"

    /// 当前已实现的能力（替代旧的「P0 骨架」进度与过时路线图）
    private struct Feature: Identifiable {
        let icon: String
        let text: String
        var id: String { text }
    }

    private let features: [Feature] = [
        Feature(icon: "books.vertical", text: "书架：列表 / 网格、本地导入、URL 添加、批量导出 TXT"),
        Feature(icon: "book", text: "阅读器：分页 / 滚动、多种背景、字体字号、日夜间"),
        Feature(icon: "doc.text", text: "本地书籍：TXT / EPUB（另支持 PDF / DOCX / MOBI / AZW3 导入）"),
        Feature(icon: "magnifyingglass", text: "多书源搜索与发现，兼容 legado 书源（JSON / 正则 / JS / CSS / XPath）"),
        Feature(icon: "dot.radiowaves.left.and.right", text: "RSS 订阅源"),
        Feature(icon: "photo.on.rectangle", text: "漫画 / 图片书源"),
        Feature(icon: "play.rectangle", text: "视频 / VOD 播放与嗅探"),
        Feature(icon: "wand.and.stars", text: "替换净化规则"),
        Feature(icon: "speaker.wave.2", text: "听书（系统朗读，支持后台）"),
        Feature(icon: "checkmark.shield", text: "书源校验：失效 / 重复检测，二维码导入")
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

            Section("已实现功能") {
                ForEach(features) { item in
                    Label(item.text, systemImage: item.icon)
                        .font(.footnote)
                }
            }

            Section("计划中") {
                Text("WebDAV 备份与同步、正文段落高亮朗读、阅读统计、书源编辑与调试")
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
    }
}
