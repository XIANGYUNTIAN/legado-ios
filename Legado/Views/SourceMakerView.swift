import SwiftUI
import UIKit

// MARK: - 制作书源（书源管理 ⋯/+ › 制作书源）
//
// 输入网址 + 样例书名 → 启发式生成书源（SourceMakerPipeline）→ 可选 AI 补全失败阶段 →
// 用真实阅读链路复核（SourceMakerValidator）→ 预览红绿灯 → 编辑 / 重新测试 → 一键导入（分组「自制」）。

@MainActor
final class SourceMakerModel: ObservableObject {
    @Published var siteURL = ""
    @Published var keyword = SMContentKind.text.defaultSampleName
    /// 小说 / 有声 / 视频：决定 bookSourceType 与最后一阶段（正文 / 媒体）
    @Published var kind: SMContentKind = .text {
        didSet {
            // 样例名还是上一类型的默认值（或空）时跟着换
            let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            if k.isEmpty || k == oldValue.defaultSampleName { keyword = kind.defaultSampleName }
        }
    }
    @Published var useAI = false
    @Published var running = false
    @Published var log: [String] = []
    @Published var generated: SMGeneratedSource?
    /// 当前（可编辑）书源草稿
    @Published var draft: BookSource?
    /// 真实链路复核结果
    @Published var verify: SourceMakerValidator.Result?
    @Published var message: String?

    private var task: Task<Void, Never>?

    func start() {
        let url = siteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { message = "请先输入网址"; return }
        task?.cancel()
        running = true
        log = []
        generated = nil
        draft = nil
        verify = nil
        message = nil
        let kind = self.kind
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? kind.defaultSampleName : keyword
        let aiConfig = SourceMakerAIConfig.load()
        let wantAI = useAI && aiConfig.isConfigured
        let model = self
        task = Task {
            let progress: SMProgress = { line in
                Task { @MainActor in model.log.append(line) }
            }
            var pipeline = SourceMakerPipeline(fetcher: SourceMakerAppFetcher(), kind: kind, progress: progress)
            var g = await pipeline.run(siteURL: url, keyword: kw)
            if wantAI && !g.failedStages.isEmpty {
                if let override = await SourceMakerAI.assist(&g, keyword: kw, config: aiConfig, progress: progress) {
                    pipeline.searchOverride = override
                    progress("按 AI 搜索规则重跑后续阶段…")
                    var again = await pipeline.run(siteURL: url, keyword: kw)
                    again.notes.insert(contentsOf: g.notes, at: 0)
                    if !again.failedStages.isEmpty {
                        _ = await SourceMakerAI.assist(&again, keyword: kw, config: aiConfig, progress: progress)
                    }
                    g = again
                }
            }
            if Task.isCancelled { return }
            let source = g.makeBookSource()
            await MainActor.run {
                model.generated = g
                model.draft = source
            }
            if g.stage(.search)?.ok == true {
                let v = await SourceMakerValidator.run(source: source, keyword: kw, progress: progress)
                await MainActor.run {
                    model.verify = v
                    model.applySuggestions(v)
                }
            }
            await MainActor.run { model.running = false }
        }
    }

    func retest() {
        guard let source = draft else { return }
        task?.cancel()
        running = true
        verify = nil
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? kind.defaultSampleName : keyword
        let model = self
        task = Task {
            let v = await SourceMakerValidator.run(source: source, keyword: kw) { line in
                Task { @MainActor in model.log.append(line) }
            }
            await MainActor.run {
                model.verify = v
                model.applySuggestions(v)
                model.running = false
            }
        }
    }

    func cancel() {
        task?.cancel()
        running = false
    }

    /// 复核发现播放器要点击才加载：给草稿写 webJs（自动点播放），下次播放 / 导出都带上
    @MainActor
    func applySuggestions(_ v: SourceMakerValidator.Result) {
        guard let js = v.suggestedWebJs, var d = draft else { return }
        var content = d.ruleContent ?? SourceRuleSet()
        guard (content.webJs ?? "").isEmpty else { return }
        content.webJs = js
        d.ruleContent = content
        draft = d
        generated?.ruleContent["webJs"] = js
        generated?.notes.append("复核时播放器要点击才加载媒体：已自动写入 webJs（自动点击播放按钮并静音 play()）。")
        log.append("已为书源写入 webJs：自动点击播放")
    }
}

struct SourceMakerView: View {
    @EnvironmentObject private var store: BookSourceStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = SourceMakerModel()
    @State private var aiConfigured = SourceMakerAIConfig.load().isConfigured
    @State private var showEditor = false
    @State private var shareItems: [Any]?
    @State private var importAlert: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                inputSection
                if model.running || !model.log.isEmpty { progressSection }
                if let g = model.generated { resultSections(g) }
            }
            .navigationTitle("制作书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { model.cancel(); dismiss() }
                }
            }
            .sheet(isPresented: $showEditor) {
                if let draft = model.draft {
                    SourceMakerRuleEditor(source: draft) { edited in
                        model.draft = edited
                        model.retest()
                    }
                }
            }
            .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
                if let items = shareItems { ShareSheet(items: items) }
            }
            .alert("导入书源", isPresented: Binding(get: { importAlert != nil }, set: { if !$0 { importAlert = nil } })) {
                Button("好") {
                    if importAlert?.hasPrefix("已导入") == true { dismiss() }
                    importAlert = nil
                }
            } message: {
                Text(importAlert ?? "")
            }
            .onAppear { aiConfigured = SourceMakerAIConfig.load().isConfigured }
        }
    }

    // MARK: 输入

    private var inputSection: some View {
        Section {
            Picker("类型", selection: $model.kind) {
                ForEach(SMContentKind.allCases, id: \.self) { k in
                    Text(k.title).tag(k)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.running)
            TextField(urlPlaceholder, text: $model.siteURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
            HStack {
                Text(model.kind == .text ? "样例书名" : "样例作品").foregroundStyle(.secondary)
                TextField(model.kind.defaultSampleName, text: $model.keyword)
                    .multilineTextAlignment(.trailing)
                    .focused($focused)
            }
            Toggle("失败阶段用 AI 补全", isOn: $model.useAI)
                .disabled(!aiConfigured)
            NavigationLink {
                SourceMakerAISettingsView { aiConfigured = SourceMakerAIConfig.load().isConfigured }
            } label: {
                LabeledContent("AI 接口（可选）", value: aiConfigured ? "已配置" : "未配置")
            }
            Button {
                focused = false
                model.start()
            } label: {
                HStack {
                    Spacer()
                    if model.running { ProgressView().padding(.trailing, 6) }
                    Text(model.running ? "生成中…" : "开始生成").bold()
                    Spacer()
                }
            }
            .disabled(model.running || model.siteURL.trimmingCharacters(in: .whitespaces).isEmpty)
            if let m = model.message { Text(m).foregroundStyle(.red).font(.footnote) }
        } footer: {
            Text(footerText)
        }
    }

    private var urlPlaceholder: String {
        switch model.kind {
        case .text: return "小说网站网址，如 https://www.example.com"
        case .audio: return "有声书网站网址，如 https://www.example.com"
        case .video: return "影视网站网址，如 https://www.example.com"
        }
    }

    private var footerText: String {
        switch model.kind {
        case .text:
            return "用样例书名在站内搜索，自动推断搜索、详情、目录、正文规则，并用阅读链路实测一遍。样例书名需是该站能搜到的书。不配置 AI 也能用。"
        case .audio, .video:
            return "用样例作品在站内搜索，推断搜索、详情、选集规则，再在首集播放页找\(model.kind == .audio ? "音频" : "视频")直链（<\(model.kind == .audio ? "audio" : "video")> 标签、苹果CMS 播放配置、页面脚本、iframe）；静态找不到时改为播放时嗅探。最后实测首集地址能否访问。"
        }
    }

    private var progressSection: some View {
        Section("进度") {
            ForEach(Array(model.log.suffix(8).enumerated()), id: \.offset) { _, line in
                Text(line).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 结果

    @ViewBuilder
    private func resultSections(_ g: SMGeneratedSource) -> some View {
        Section {
            LabeledContent("书源名称", value: model.draft?.bookSourceName ?? g.siteName)
            LabeledContent("类型", value: "\(g.kind.title)（bookSourceType \(g.kind.legadoType)）")
            LabeledContent("站点", value: g.siteURL)
            LabeledContent("启发式置信度", value: "\(Int(g.confidence * 100))%")
            if let v = model.verify {
                LabeledContent("阅读链路实测", value: v.allOK ? "全部通过" : "\(v.stages.filter { $0.ok }.count)/4 通过")
                    .foregroundStyle(v.allOK ? Color.green : Color.orange)
            } else if model.running {
                LabeledContent("阅读链路实测", value: "进行中…")
            }
        } header: {
            Text("生成结果")
        }

        if !g.notes.isEmpty {
            Section("需要注意") {
                ForEach(Array(g.notes.enumerated()), id: \.offset) { _, n in
                    Label(n, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                }
            }
        }

        ForEach(SMStageKind.allCases, id: \.self) { kind in
            stageSection(kind, contentKind: g.kind, generated: g.stage(kind), verified: model.verify?.stages.first { $0.kind == kind })
        }

        if model.draft != nil {
            Section {
                Button {
                    importDraft()
                } label: {
                    Label("导入（分组「自制」）", systemImage: "square.and.arrow.down").bold()
                }
                .disabled(g.stage(.search)?.ok != true)
                Button { showEditor = true } label: { Label("编辑规则", systemImage: "pencil") }
                Button { model.retest() } label: { Label("重新测试", systemImage: "arrow.clockwise") }
                    .disabled(model.running)
                Button {
                    UIPasteboard.general.string = SourceMakerJSON.export(model.draft!)
                    model.message = nil
                } label: { Label("复制 JSON", systemImage: "doc.on.doc") }
                Button { shareItems = [SourceMakerJSON.export(model.draft!)] } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
            } footer: {
                if store.sources.contains(where: { $0.bookSourceUrl == model.draft?.bookSourceUrl }) {
                    Text("已有同网址书源，导入会覆盖它。")
                }
            }
        }
    }

    private func stageSection(_ kind: SMStageKind, contentKind: SMContentKind, generated: SMStageReport?, verified: SMStageReport?) -> some View {
        Section {
            if let generated {
                statusRow("生成", generated.ok, generated.message)
            }
            if let verified {
                statusRow("实测", verified.ok, verified.message)
            }
            let samples = (verified?.ok == true ? verified?.samples : nil) ?? generated?.samples ?? []
            ForEach(Array(samples.prefix(5).enumerated()), id: \.offset) { _, s in
                Text(s).font(kind == .content && contentKind != .text ? Font.system(.footnote, design: .monospaced) : Font.footnote)
                    .foregroundStyle(.secondary).lineLimit(kind == .content ? 8 : 2)
                    .textSelection(.enabled)
            }
        } header: {
            Text(kind.title(for: contentKind))
        }
    }

    private func statusRow(_ title: String, _ ok: Bool, _ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(ok ? Color.green : Color.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(message).font(.callout)
            }
        }
    }

    private func importDraft() {
        guard let source = model.draft else { return }
        let json = SourceMakerJSON.export(source)
        Task {
            do {
                let n = try await store.importSources(from: json)
                importAlert = "已导入 \(n) 个书源：\(source.bookSourceName)（分组「自制」，已启用）"
            } catch {
                importAlert = "导入失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 规则编辑（生成结果的简易编辑器）

struct SourceMakerRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var source: BookSource
    let onSave: (BookSource) -> Void

    private static let groups: [(String, WritableKeyPath<BookSource, SourceRuleSet?>, [(String, WritableKeyPath<SourceRuleSet, String?>)])] = [
        ("搜索 ruleSearch", \.ruleSearch, [("bookList", \.bookList), ("name", \.name), ("author", \.author), ("bookUrl", \.bookUrl),
                                         ("coverUrl", \.coverUrl), ("intro", \.intro), ("lastChapter", \.lastChapter), ("kind", \.kind)]),
        ("详情 ruleBookInfo", \.ruleBookInfo, [("name", \.name), ("author", \.author), ("intro", \.intro), ("coverUrl", \.coverUrl),
                                             ("kind", \.kind), ("lastChapter", \.lastChapter), ("tocUrl", \.tocUrl)]),
        ("目录 ruleToc", \.ruleToc, [("chapterList", \.chapterList), ("chapterName", \.chapterName), ("chapterUrl", \.chapterUrl),
                                    ("nextTocUrl", \.nextTocUrl)]),
        ("正文 / 媒体 ruleContent", \.ruleContent, [("content", \.content), ("nextContentUrl", \.nextContentUrl), ("replaceRegex", \.replaceRegex),
                                             ("sourceRegex", \.sourceRegex)]),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("基本") {
                    field("bookSourceName", Binding(get: { source.bookSourceName }, set: { source.bookSourceName = $0 }))
                    field("bookSourceUrl", Binding(get: { source.bookSourceUrl }, set: { source.bookSourceUrl = $0 }))
                    field("searchUrl", Binding(get: { source.searchUrl ?? "" }, set: { source.searchUrl = $0.isEmpty ? nil : $0 }))
                }
                ForEach(Array(Self.groups.enumerated()), id: \.offset) { _, group in
                    Section(group.0) {
                        ForEach(Array(group.2.enumerated()), id: \.offset) { _, f in
                            field(f.0, binding(group.1, f.1))
                        }
                    }
                }
            }
            .navigationTitle("编辑规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并测试") { onSave(source); dismiss() }
                }
            }
        }
    }

    private func binding(_ set: WritableKeyPath<BookSource, SourceRuleSet?>, _ key: WritableKeyPath<SourceRuleSet, String?>) -> Binding<String> {
        Binding(
            get: { source[keyPath: set]?[keyPath: key] ?? "" },
            set: { value in
                var rs = source[keyPath: set] ?? SourceRuleSet()
                rs[keyPath: key] = value.isEmpty ? nil : value
                source[keyPath: set] = rs.isEmpty ? nil : rs
            }
        )
    }

    private func field(_ name: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            TextField(name, text: text, axis: .vertical)
                .font(.system(.footnote, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }
}

// MARK: - AI 接口设置

struct SourceMakerAISettingsView: View {
    @State private var config = SourceMakerAIConfig.load()
    @State private var saved = false
    let onChange: () -> Void

    var body: some View {
        Form {
            Section {
                TextField("接口地址", text: $config.baseURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("模型", text: $config.model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API Key", text: $config.apiKey)
            } footer: {
                Text("任意 OpenAI 兼容接口（…/v1）。API Key 只保存在本机钥匙串，不进备份、不写日志。只在规则推断失败、且打开了「失败阶段用 AI 补全」时，把对应页面的精简 HTML 结构发给该接口；AI 给出的规则必须先通过校验才会采用。")
            }
            Section {
                Button("保存") {
                    config.save()
                    saved = true
                    onChange()
                }
                Button("清除 API Key", role: .destructive) {
                    SourceMakerAIConfig.clearKey()
                    config.apiKey = ""
                    onChange()
                }
            }
            if saved {
                Text("已保存").foregroundStyle(.green)
            }
        }
        .navigationTitle("AI 接口")
        .navigationBarTitleDisplayMode(.inline)
    }
}
