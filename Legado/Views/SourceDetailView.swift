import SwiftUI

struct SourceDetailView: View {
    @EnvironmentObject private var store: BookSourceStore
    let source: BookSource
    /// 从发现页「规则」打开时不再显示「发现」入口（避免 发现→详情→发现 循环）
    var showsExploreLink: Bool = true

    var body: some View {
        List {
            if showsExploreLink, source.hasUsableExploreUrl {
                Section {
                    NavigationLink {
                        SourceExploreView(source: source)
                    } label: {
                        Label("发现（分类书单）", systemImage: "safari")
                    }
                }
            }

            Section("基本信息") {
                LabeledContent("名称", value: source.bookSourceName.isEmpty ? "未命名" : source.bookSourceName)
                LabeledContent("分组", value: source.bookSourceGroup ?? "未分组")
                Picker("类型", selection: Binding(
                    get: { store.sources.first(where: { $0.id == source.id })?.bookSourceType ?? source.bookSourceType },
                    set: { store.setType($0, for: source) }
                )) {
                    Text("文本").tag(BookSourceType.text)
                    Text("音频").tag(BookSourceType.audio)
                    Text("图片").tag(BookSourceType.image)
                    Text("文件").tag(BookSourceType.file)
                    Text("视频").tag(BookSourceType.video)
                }
                LabeledContent("地址", value: source.bookSourceUrl)
                Toggle("启用", isOn: Binding(
                    get: { source.enabled },
                    set: { _ in store.toggle(source) }
                ))
            }

            if !source.siteURLs.isEmpty {
                Section("站点浏览") {
                    ForEach(source.siteURLs, id: \.absoluteString) { url in
                        NavigationLink {
                            SourceBrowserView(title: source.bookSourceName, initialURL: url)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.host ?? url.absoluteString)
                                Text(url.absoluteString)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    Text("进入站点后可点击页面中的视频直接播放；指向 m3u8 / mp4 的链接会交给播放器，右上角「嗅探」可查看抓到的直链。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("规则") {
                ruleRow("搜索", source.ruleSearch)
                ruleRow("发现", source.ruleExplore)
                ruleRow("详情", source.ruleBookInfo)
                ruleRow("目录", source.ruleToc)
                ruleRow("正文", source.ruleContent)
            }

            Section {
                NavigationLink {
                    RuleTestView(presetRule: source.ruleContent?.content ?? "", source: source)
                } label: {
                    Label("规则测试台", systemImage: "wrench.and.screwdriver")
                }
            } footer: {
                Text("P0 引擎支持 JSON / 正则 / JS 规则；HTML 规则（CSS / XPath）将在 P1 开放。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(source.bookSourceName.isEmpty ? "书源" : source.bookSourceName)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func ruleRow(_ title: String, _ ruleSet: SourceRuleSet?) -> some View {
        if let ruleSet = ruleSet, !ruleSet.isEmpty {
            NavigationLink {
                RuleSetDetailView(title: title, ruleSet: ruleSet)
            } label: {
                Text(title)
            }
        }
    }
}

private struct RuleRow: Identifiable {
    let id = UUID()
    let key: String
    let value: String
}

struct RuleSetDetailView: View {
    let title: String
    let ruleSet: SourceRuleSet

    private var rows: [RuleRow] {
        let candidates: [(String, String?)] = [
            ("bookList", ruleSet.bookList),
            ("name", ruleSet.name),
            ("author", ruleSet.author),
            ("intro", ruleSet.intro),
            ("kind", ruleSet.kind),
            ("lastChapter", ruleSet.lastChapter),
            ("bookUrl", ruleSet.bookUrl),
            ("coverUrl", ruleSet.coverUrl),
            ("wordCount", ruleSet.wordCount),
            ("init", ruleSet.initRule),
            ("tocUrl", ruleSet.tocUrl),
            ("downloadUrls", ruleSet.downloadUrls),
            ("chapterList", ruleSet.chapterList),
            ("chapterName", ruleSet.chapterName),
            ("chapterUrl", ruleSet.chapterUrl),
            ("isVolume", ruleSet.isVolume),
            ("nextTocUrl", ruleSet.nextTocUrl),
            ("content", ruleSet.content),
            ("nextContentUrl", ruleSet.nextContentUrl),
            ("subContent", ruleSet.subContent),
            ("title", ruleSet.title)
        ]
        return candidates.compactMap { pair in
            guard let value = pair.1, !value.isEmpty else { return nil }
            return RuleRow(key: pair.0, value: value)
        }
    }

    var body: some View {
        List(rows) { row in
            VStack(alignment: .leading, spacing: 6) {
                Text(row.key)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(row.value)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
